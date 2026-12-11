import AppKit
import Foundation
import ImageIO
import Security
import UniformTypeIdentifiers

private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(name)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

private final class RecordingTransport: TDTransport {
    private var next: Int32 = 0
    var sent: [(Int32, TDObject)] = []
    var receiver: (@MainActor ([TDObject]) -> Void)?

    func create() -> Int32 { next += 1; return next }
    func send(_ request: TDObject, to client: Int32) { sent.append((client, request)) }
    func listen(_ deliver: @escaping @MainActor ([TDObject]) -> Void) { receiver = deliver }
}

private struct TestSecrets: TelegramSecrets {
    func loadAPI(_ interaction: KeychainInteraction) throws -> APISettings? {
        APISettings(id: "12345", hash: "0123456789abcdef0123456789abcdef")
    }

    func saveAPI(_ api: APISettings) throws {}
    func databaseKey(for id: UUID, interaction: KeychainInteraction, allowCreation: Bool) throws -> Data { Data(repeating: 1, count: 32) }
}

private final class ProtectedSecrets: TelegramSecrets {
    var apiReads = 0
    var requests: [(UUID, KeychainInteraction, Bool)] = []

    func loadAPI(_ interaction: KeychainInteraction) throws -> APISettings? {
        apiReads += 1
        return nil
    }

    func saveAPI(_ api: APISettings) throws {}

    func databaseKey(for id: UUID, interaction: KeychainInteraction, allowCreation: Bool) throws -> Data {
        requests.append((id, interaction, allowCreation))
        if interaction == .quiet { throw KeychainAccessProblem(status: errSecInteractionNotAllowed) }
        return Data(repeating: 7, count: 32)
    }
}

@main
struct NativeChecks {
    @MainActor
    static func main() async throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await testAccounts(at: temp)
        testRecentHistory(at: temp)
        testComposerKeys()
        testMentionOffsets()
        testCacheAndClock()
        testMessageAlertQueue()
        testBackgroundAccountAlert()
        testWorkWebUnread()
        testIdleWebRefresh()
        try testBundledAPI(at: temp)
        if CommandLine.arguments.count == 2 {
            try await testTDLib(URL(fileURLWithPath: CommandLine.arguments[1]))
        }
    }

    private static func testIdleWebRefresh() {
        func allowed(_ url: String) -> Bool { WorkWebIdleRefresh.canReload(URL(string: url)!) }
        check(WorkWebIdleRefresh.interval == .seconds(60), "Default idle refresh interval is 60 seconds")
        check(allowed("https://app.zoom.us/wc") && allowed("https://teams.microsoft.com/v2/") &&
              allowed("https://www.larksuite.com/messenger/"), "Normal web pages can refresh when idle")
        check(!allowed("https://accounts.larksuite.com/") && !allowed("https://zoom.us/signin") &&
              !allowed("https://teams.microsoft.com/v2/?code=test"), "A login or callback must not reload")
        check(!allowed("https://app.zoom.us/wc/123/join") &&
              !allowed("https://teams.microsoft.com/v2/#/l/meetup-join/test") &&
              !allowed("https://teams.microsoft.com/v2/?meetingId=test"), "Meeting links must not reload")
        print("PASS idle refresh interval and login, meeting and workspace URL rules")

        var recovery = WorkWebRecovery()
        let stoppedAt = ContinuousClock.now
        recovery.processDidStop(at: stoppedAt)
        for wait: Duration in [.seconds(1), .seconds(5), .seconds(15)] {
            check(recovery.nextDelay == wait, "Recovery backs off after each retry")
            recovery.didRetry()
            recovery.pageDidLoad(at: stoppedAt)
            recovery.processDidStop(at: stoppedAt + .seconds(2))
        }
        check(recovery.nextDelay == nil, "Three quick failures stop automatic retries")
        recovery.pageDidLoad(at: stoppedAt + .seconds(4))
        recovery.pageDidLoad(at: stoppedAt + .seconds(34))
        recovery.processDidStop(at: stoppedAt + .seconds(64))
        check(recovery.nextDelay == .seconds(1), "A healthy minute restores the retry budget")
        print("PASS web process recovery backoff, limit and reset")
    }

    @MainActor
    private static func testRecentHistory(at temp: URL) {
        let transport = RecordingTransport()
        let session = TelegramSession(profile: TelegramProfile(id: UUID(), name: "历史测试"),
                                      client: transport.create(), transport: transport,
                                      api: APISettings(id: "12345", hash: String(repeating: "a", count: 32))!,
                                      directory: temp, databaseKey: Data(repeating: 1, count: 32))
        session.consume([td("updateAuthorizationState", ["authorization_state": td("authorizationStateReady")])])
        let now = Int(Date().timeIntervalSince1970)
        func entry(_ id: Int64, hoursAgo: Int) -> TDObject {
            var result = message(id, chat: 701, text: String(id))
            result["date"] = now - hoursAgo * 3600
            return result
        }
        func respond(_ messages: [TDObject]) {
            let request = transport.sent.last { $0.1.type == "getChatHistory" }!.1
            session.consume([td("messages", ["@extra": request.text("@extra"), "messages": messages])])
        }
        session.open(701)
        respond([entry(800, hoursAgo: 1)])
        check(session.loadingHistory && transport.sent.last?.1.number("from_message_id") == 800,
              "A one-message first page starts another history request")
        respond([entry(800, hoursAgo: 1), entry(700, hoursAgo: 2)])
        check(session.loadingHistory && transport.sent.last?.1.number("from_message_id") == 700,
              "Continue through short pages and overlapping cursors")
        respond([entry(600, hoursAgo: 23), entry(500, hoursAgo: 25)])
        check(!session.loadingHistory && session.messages.map(\.id) == [600, 700, 800],
              "Load all available messages from the last 24 hours and stop at older history")
        session.loadEarlier()
        check(transport.sent.last?.1.number("from_message_id") == 600, "Manual history starts at the oldest visible message")
        respond([entry(500, hoursAgo: 25)])
        check(session.messages.map(\.id) == [500, 600, 700, 800], "Manual history can show previous days")
        print("PASS 24-hour history continues from a one-message page and preserves manual loading")
    }

    private static func testBackgroundAccountAlert() {
        var inbox = NotificationInbox()
        func update(_ id: Int64, _ message: Int64, silent: Bool = false) -> TDObject {
            let notification = td("notification", [
                "id": id, "is_silent": silent,
                "type": td("notificationTypeNewPushMessage", ["message_id": message])
            ])
            return td("updateNotificationGroup", [
                "notification_group_id": 1, "chat_id": 12, "notification_sound_id": "-1",
                "added_notifications": [notification]
            ])
        }
        check(!inbox.observeUnread(list: "main", unmutedCount: 0, allowFallback: true), "Initial unread counts do not ring")
        inbox.observeIncoming(chat: 12, message: 100, now: 10)
        check(inbox.observeUnread(list: "main", unmutedCount: 1, allowFallback: true), "A live background unread can be checked")
        check(inbox.finishFallback(now: 14, allowFallback: true), "A matching arrival can ring without a notification update")
        check(!inbox.shouldPlay(update(1, 100), now: 15), "A delayed official update does not ring twice")
        inbox.observeIncoming(chat: 12, message: 101, now: 20)
        check(inbox.observeUnread(list: "main", unmutedCount: 2, allowFallback: true), "The next unread gets its own check")
        check(!inbox.shouldPlay(update(2, 101, silent: true), now: 21), "Honor silent Telegram updates")
        check(!inbox.finishFallback(now: 24, allowFallback: true), "Silence also prevents the backup sound")
        check(inbox.observeUnread(list: "main", unmutedCount: 3, allowFallback: true), "Counter can increase by itself")
        check(!inbox.finishFallback(now: 35, allowFallback: true), "A counter alone does not trigger a sound")
        inbox.observeIncoming(chat: 12, message: 102, now: 40)
        check(inbox.observeUnread(list: "main", unmutedCount: 4, allowFallback: true), "A live arrival can be read before fallback")
        check(!inbox.observeUnread(list: "main", unmutedCount: 3, allowFallback: true), "A read update does not add a sound")
        check(!inbox.finishFallback(now: 44, allowFallback: true), "A rapid read cancels the fallback")
        print("PASS background account alerts ignore startup counts, silent updates, and delayed duplicates")
    }

    private static func testMessageAlertQueue() {
        var queue = MessageAlertQueue()
        check(queue.request(queueIfBusy: true), "A sound starts immediately when idle")
        check(!queue.request(queueIfBusy: true), "An alert waits for a playing sound")
        check(!queue.request(queueIfBusy: true), "Further arrivals share one pending sound")
        check(queue.finished(), "The pending sound plays when the first finishes")
        check(!queue.finished(), "A single replay drains the pending alerts")
        check(queue.request(queueIfBusy: false), "Preview starts when idle")
        check(!queue.request(queueIfBusy: false) && !queue.finished(), "Repeated previews do not queue")
        check(queue.request(queueIfBusy: true) && !queue.request(queueIfBusy: true), "An active sound has a pending alert")
        queue.discardPending()
        check(!queue.finished(), "Turning off alerts discards a pending sound")
        print("PASS Telegram notification playback queues, coalesces, and clears pending alerts")
    }

    private static func testWorkWebUnread() {
        precondition(WorkWebUnread.pageTitle("(12) Chat | Microsoft Teams", serviceName: "Teams")?.count == 12)
        precondition(WorkWebUnread.pageTitle("（９９＋）Lark", serviceName: "Lark")?.label == "99+")
        precondition(WorkWebUnread.pageTitle("(0) Zoom Workplace", serviceName: "Zoom")?.count == 0)
        precondition(WorkWebUnread.pageTitle("(12) Zoom account setup", serviceName: "Zoom") == nil)
        precondition(WorkWebUnread.pageTitle("Lark", serviceName: "Lark") == nil)
        precondition(WorkWebUnread.total(from: ["Chat, 8 unread messages", "Chat, 8 unread messages"])?.count == 8)
        precondition(WorkWebUnread.total(from: ["消息（１２条未读消息）"])?.count == 12)
        precondition(WorkWebUnread.total(from: ["未读消息：0"])?.count == 0)
        precondition(WorkWebUnread.total(from: ["Chat, 3 unread chats"]) == nil)
        precondition(WorkWebUnread.total(from: ["Chat, 1,230 unread messages"]) == nil)
        precondition(WorkWebUnread.total(from: ["Chat, 3 unread messages", "Messages, 7 unread messages"]) == nil)
        precondition(WorkWebUnread("0+") == nil)
        print("PASS web unread totals, zero clearing, capped counts and ambiguous labels")
    }

    @MainActor
    private static func testAccounts(at temp: URL) async throws {
        let legacy = temp.appending(path: "legacy.json")
        let firstID = UUID()
        let legacyData = Data("""
        {"accounts":[{"id":"\(firstID)","name":"原 Telegram","kind":"telegram"},
                      {"id":"\(UUID())","name":"Zoom","kind":"zoom"}]}
        """.utf8)
        try legacyData.write(to: legacy)
        let store = AccountStore(root: temp.appending(path: "native"), legacyFiles: [legacy])
        let transport = RecordingTransport()
        let workspace = TelegramWorkspace(store: store, secrets: TestSecrets(), transport: transport)
        check(workspace.prefs.profiles.map(\.id) == [firstID], "Migrate only Telegram cards")
        workspace.start()
        workspace.add("第二个账号")
        let secondID = workspace.current!.id
        let ids = [firstID, secondID]

        var databases: Set<String> = []
        for id in ids {
            let session = workspace.sessions[id]!
            transport.receiver?([
                td("updateAuthorizationState", ["@client_id": session.client,
                   "authorization_state": td("authorizationStateWaitTdlibParameters")])
            ])
            let request = transport.sent.last!.1
            check(request.type == "setTdlibParameters" && request.flag("use_message_database"),
                  "Use TDLib persistent message database")
            check(Data(base64Encoded: request.text("database_encryption_key"))?.count == 32,
                  "Provide a database encryption key")
            databases.insert(request.text("database_directory"))
        }
        check(databases.count == 2, "Keep independent account databases")

        let first = workspace.sessions[firstID]!
        let second = workspace.sessions[secondID]!
        check(first.client != second.client, "Create separate TDLib clients")
        transport.receiver?([
            event(first.client, "updateAuthorizationState", ["authorization_state": td("authorizationStateReady")]),
            event(second.client, "updateAuthorizationState", ["authorization_state": td("authorizationStateReady")]),
            event(first.client, "updateNewChat", ["chat": [
                "id": 111, "title": "测试会话", "type": td("chatTypeBasicGroup"), "positions": [["list": td("chatListMain"), "order": "987"]]
            ]]),
            event(first.client, "updateUnreadMessageCount", ["chat_list": td("chatListMain"), "unread_count": 5]),
            event(first.client, "updateUnreadMessageCount", ["chat_list": td("chatListArchive"), "unread_count": 2]),
            event(first.client, "updateUnreadMessageCount",
                  ["chat_list": td("chatListFolder", ["chat_folder_id": 9]), "unread_count": 7]),
            event(second.client, "updateUnreadMessageCount", ["chat_list": td("chatListMain"), "unread_count": 1])
        ])
        check(workspace.badges[firstID] == TelegramUnreadCounts(main: 5, archive: 2)
              && workspace.badges[secondID] == TelegramUnreadCounts(main: 1),
              "Keep main and archived counts separate by account, with no folder double count")
        transport.receiver?([
            event(first.client, "updateUnreadMessageCount", ["chat_list": td("chatListArchive"), "unread_count": 3]),
            event(first.client, "updateUnreadMessageCount", ["chat_list": td("chatListMain"), "unread_count": 4])
        ])
        check(workspace.badges[firstID] == TelegramUnreadCounts(main: 4, archive: 3),
              "Moving unread between lists updates both indicators even with the same total")
        transport.receiver?([
            event(first.client, "updateUnreadMessageCount", ["chat_list": td("chatListArchive"), "unread_count": 0])
        ])
        check(workspace.badges[firstID] == TelegramUnreadCounts(main: 4),
              "Reading archived chats clears only the archive indicator")
        check(first.rows.map(\.id) == [111] && second.rows.isEmpty, "Isolate account chat lists")
        var firstAccountAlerts = 0
        first.onSound = { firstAccountAlerts += 1 }
        var incoming = message(109, chat: 112, text: "后台来信")
        incoming["date"] = Int(Date().timeIntervalSince1970)
        transport.receiver?([
            event(first.client, "updateConnectionState", ["state": td("connectionStateReady")]),
            event(first.client, "updateChatNotificationSettings", ["chat_id": 112,
                "notification_settings": td("chatNotificationSettings", ["mute_for": 0, "sound_id": "-1"])]),
            event(first.client, "updateUnreadMessageCount", ["chat_list": td("chatListMain"),
                "unread_count": 5, "unread_unmuted_count": 0]),
            event(first.client, "updateNewMessage", ["message": incoming]),
            event(first.client, "updateUnreadMessageCount", ["chat_list": td("chatListMain"),
                "unread_count": 6, "unread_unmuted_count": 1])
        ])
        for _ in 0..<50 {
            if firstAccountAlerts > 0 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        check(workspace.current?.id == secondID && workspace.badges[firstID] == TelegramUnreadCounts(main: 6)
              && firstAccountAlerts == 1,
              "First background card can ring while the second is selected")
        print("PASS first background account gets a sound while another card is selected")
        workspace.select(workspace.prefs.profiles.first!)
        first.open(111)
        let history = transport.sent.last!.1
        check(history.type == "getChatHistory", "Opening a chat requests TDLib history")
        transport.receiver?([
            event(first.client, "messages", [
                "@extra": history.text("@extra"), "messages": [message(321, chat: 111, text: "收到")]
            ])
        ])
        check(first.messages.map(\.body.text) == ["收到"], "Display returned messages")
        first.draft("回复")
        first.sendText(first.draft, reply: 321)
        let send = transport.sent.last!.1
        check(send.type == "sendMessage" && send.number("chat_id") == 111
              && send.object("reply_to").number("message_id") == 321, "Send a native TDLib reply")

        var suggestions: [MentionCandidate] = []
        first.searchMentions(in: 111, matching: "用") { suggestions = $0 }
        let lookup = transport.sent.last!.1
        check(lookup.type == "searchChatMembers"
              && lookup.object("filter").type == "chatMembersFilterMention",
              "Search members eligible for mentions in the selected group")
        transport.receiver?([
            event(first.client, "updateUser", ["user": ["id": 776, "first_name": "用户"]]),
            event(first.client, "chatMembers", ["@extra": lookup.text("@extra"),
                "members": [["member_id": td("messageSenderUser", ["user_id": 776])]]])
        ])
        check(suggestions.map(\.name) == ["用户"], "Resolve the group member from the same account")
        var withMention = MentionDraft(text: "😀 @用")
        let mentionAt = (withMention.text as NSString).length
        _ = withMention.replace(withMention.query(at: mentionAt)!, with: suggestions[0])
        first.setDraft(withMention)
        first.sendText(first.draft)
        let mention = transport.sent.last!.1.object("input_message_content").object("text").objects("entities").first
        check(mention?.number("offset") == 3 && mention?.object("type").number("user_id") == 776,
              "Send an actual Telegram mention with UTF-16 offset")
        check(first.draftState.mentions.isEmpty, "Clear mentions with a sent draft")

        let existing = first.messages[0]
        first.forward(existing, to: 222)
        check(transport.sent.last!.1.type == "forwardMessages"
              && transport.sent.last!.1.number("from_chat_id") == 111,
              "Send a TDLib forward from the original chat")
        first.react("👍", to: existing)
        check(transport.sent.last!.1.type == "addMessageReaction", "Send a TDLib reaction")
        check(DeletionOptions(message: existing, properties: [:]) == nil,
              "Do not offer deletion without Telegram permissions")
        check(DeletionOptions(message: existing, properties: ["can_be_deleted_for_all_users": true])?.onlyForSelf == false,
              "Never label deletion for all users as local removal")

        let sentMessage = message(340, chat: 111, text: "发给对方").merging(["is_outgoing": true]) { $1 }
        let sent = ChatMessage(sentMessage)!
        check(OutgoingReceipt.forMessage(sent, lastRead: first.selectedRow!.lastReadOutbox) == .sent,
              "Display a single check before the peer reads")
        transport.receiver?([event(first.client, "updateChatReadOutbox",
                                  ["chat_id": 111, "last_read_outbox_message_id": 340])])
        check(OutgoingReceipt.forMessage(sent, lastRead: first.selectedRow!.lastReadOutbox) == .read,
              "Show a read receipt on the TDLib outbox update")

        var choices: DeletionOptions?
        first.deletionOptions(for: existing) { choices = $0 }
        let query = transport.sent.last!.1
        transport.receiver?([event(first.client, "messageProperties", [
            "@extra": query.text("@extra"), "can_be_deleted_only_for_self": true
        ])])
        check(choices?.onlyForSelf == true && choices?.forEveryone == false,
              "Expose only the deletion choices allowed by Telegram")
        first.delete(existing, forEveryone: false)
        let deletion = transport.sent.last!.1
        check(deletion.type == "deleteMessages" && !deletion.flag("revoke"),
              "Local deletion does not revoke for other users")
        transport.receiver?([
            event(first.client, "ok", ["@extra": deletion.text("@extra")]),
            event(first.client, "updateNewMessage", ["message": message(321, chat: 111, text: "旧消息")])
        ])
        check(first.messages.isEmpty, "Deleted messages stay gone when an old update arrives")

        let png = makeValidPNG()
        check(first.stagePastedPhotos([png]) && first.pastedPhotos.count == 1,
              "Stage encoded image bytes from the clipboard")
        first.sendPastedPhotos(caption: "图片说明", reply: 340)
        let photoRequest = transport.sent.last!.1
        let content = photoRequest.object("input_message_content")
        check(content.type == "inputMessagePhoto" && content.object("caption").text("text") == "图片说明",
              "Send pasted images as Telegram photos with a caption")
        check(FileManager.default.fileExists(atPath: content.object("photo").object("photo").text("path")),
              "The uploaded photo remains available to TDLib")
        check(first.pastedPhotos.isEmpty, "Clear the pasted-photo preview after sending")

        let preview = PhotoPreview.thumbnail(from: [
            ["width": 160, "height": 120, "photo": ["id": 12]],
            ["width": 480, "height": 360, "photo": ["id": 34]],
            ["width": 1640, "height": 1420, "photo": ["id": 56]]
        ])!
        check(preview.fileID == 34, "Choose a thumbnail before downloading the original image")
        let photoPath = temp.appending(path: "test-inline.png")
        try png.write(to: photoPath)
        let downloading = Task { await first.inlinePhotoURL(preview) }
        for _ in 0..<25 {
            if transport.sent.last?.1.type == "downloadFile" { break }
            try await Task.sleep(for: .milliseconds(4))
        }
        let download = transport.sent.last!.1
        check(download.type == "downloadFile" && download.number("file_id") == 34,
              "Automatically request the thumbnail from TDLib")
        transport.receiver?([event(first.client, "file", [
            "@extra": download.text("@extra"),
            "local": ["path": photoPath.path, "is_downloading_completed": true]
        ])])
        let downloaded = await downloading.value
        check(downloaded == photoPath, "Present the auto-downloaded photo")
        print("PASS photo paste and upload, inline thumbnail, read receipts and deletion")

        check(workspace.appearance == .system, "Older preferences default to following macOS appearance")
        workspace.setAppearance(.dark)
        let dark = try store.read()
        check(dark.appearance == .dark, "Persist dark mode")
        workspace.setAppearance(.light)
        let light = try store.read()
        check(light.appearance == .light, "Persist light mode")

        let saved = try store.read()
        let original = try Data(contentsOf: legacy)
        check(saved.selected == firstID && saved.profiles.count == 2, "Persist account names and active selection")
        check(original == legacyData, "Preserve previous configuration file")
        print("PASS Telegram-only migration, account isolation, unread routing, history and text replies")
    }

    private static func testMentionOffsets() {
        let person = MentionCandidate(id: 456, name: "陈同学", username: "")
        let username = MentionCandidate(id: 789, name: "Jess", username: "jesstest")
        check(MentionQuery.atCaret(in: "name@example", caret: 12) == nil, "Ignore email addresses")
        var draft = MentionDraft(text: "  😀 ＠陈")
        var cursor = draft.replace(draft.query(at: draft.text.utf16.count)!, with: person)!
        check(draft.query(at: cursor) == nil, "Do not reopen autocomplete after selecting a name")
        draft.setText(draft.text + "@je")
        cursor = draft.replace(draft.query(at: draft.text.utf16.count)!, with: username)!
        check(cursor == draft.text.utf16.count, "Move caret past the inserted mention")
        let entities = draft.formatted(trimmingWhitespace: true).objects("entities")
        check(entities.count == 2 && entities[0].number("offset") == 3
              && entities[1].object("type").type == "textEntityTypeMention",
              "Preserve offsets after trimming and support usernames")
        draft.setText("先看 " + draft.text)
        check(draft.mentions.count == 2 && draft.mentions[0].range.location == 8,
              "Rebase both mentions when editing earlier text")
        draft.setText(draft.text.replacingOccurrences(of: "陈同学", with: "某人"))
        check(draft.mentions.count == 1, "Remove stale tagging when the name is edited")
        print("PASS group mention candidates, username and ID entities, UTF-16 offsets and edit behavior")
    }

    private static func makeValidPNG() -> Data {
        let canvas = CGContext(data: nil, width: 4, height: 3, bitsPerComponent: 8,
                               bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        canvas.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 1, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 4, height: 3))
        let bytes = NSMutableData()
        let encoder = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(encoder, canvas.makeImage()!, nil)
        check(CGImageDestinationFinalize(encoder), "Generate working PNG bytes")
        return bytes as Data
    }

    private static func testComposerKeys() {
        check(ComposerReturn.resolve(keyCode: 36, modifiers: [], markedText: false) == .send,
              "Return sends")
        check(ComposerReturn.resolve(keyCode: 76, modifiers: [.numericPad], markedText: false) == .send,
              "Keypad Enter sends")
        check(ComposerReturn.resolve(keyCode: 36, modifiers: .shift, markedText: false) == .newline,
              "Shift+Return adds a line")
        check(ComposerReturn.resolve(keyCode: 36, modifiers: [], markedText: true) == .system,
              "Return confirms input method candidates")
        print("PASS composer key behavior and IME preservation")
    }

    @MainActor
    private static func testBundledAPI(at temp: URL) throws {
        let root = temp.appending(path: "bundled")
        let store = AccountStore(root: root, legacyFiles: [])
        let one = TelegramProfile(id: UUID(), name: "原有账号")
        let two = TelegramProfile(id: UUID(), name: "备用账号")
        try store.write(TelegramPreferences(profiles: [one, two], selected: one.id))
        let directory = try store.directory(for: one.id)
        try Data().write(to: directory.appending(path: "td.binlog"))
        let config = root.appending(path: "TelegramAPI.json")
        let settings = APISettings(id: "12345", hash: String(repeating: "a", count: 32))!
        try JSONEncoder().encode(settings).write(to: config)
        let secrets = ProtectedSecrets()
        let workspace = TelegramWorkspace(store: store, secrets: secrets,
                                          transport: RecordingTransport(), bundledAPI: config)
        workspace.start()
        check(workspace.api == settings && secrets.apiReads == 0, "Use the packaged API without reading Keychain")
        check(secrets.requests.count == 2 && secrets.requests.allSatisfy { $0.1 == .quiet },
              "Every startup lookup is noninteractive")
        check(secrets.requests.first { $0.0 == one.id }?.2 == false,
              "Never generate a replacement key for an existing database")
        check(workspace.protectedAccounts == [one.id, two.id] && workspace.sessions.isEmpty,
              "Show protected cards without forcing a popup")
        workspace.authorizeCurrent()
        check(secrets.requests.filter { $0.1 == .userInitiated }.map { $0.0 } == [one.id],
              "Only authorize the account explicitly selected by the user")
        check(workspace.sessions[one.id] != nil && workspace.protectedAccounts == [two.id],
              "Resume that account without unlocking other accounts")
        print("PASS bundled credentials, silent startup, explicit per-account access and database key preservation")
    }

    private static func testCacheAndClock() {
        var cache = MessageCache()
        cache.visit(1)
        cache.merge([ChatMessage(message(101, chat: 1, text: "保留"))!], for: 1)
        cache.visit(2)
        cache.merge([ChatMessage(message(102, chat: 2, text: "清理"))!], for: 2)
        check(cache.reclaim(keeping: 1) == 1 && cache[1].count == 1 && cache[2].isEmpty,
              "Release inactive history while preserving visible messages")

        var schedule = MemorySchedule(now: 100)
        check(!schedule.shouldRun(now: 3699), "No sweep before one hour")
        check(schedule.shouldRun(now: 3700), "Sweep at 3600 seconds")
        check(!schedule.shouldRun(now: 3701), "Do not repeat sweep early")
        check(schedule.shouldRun(now: 7300), "Repeat after another hour")
        var inbox = NotificationInbox()
        let incoming = td("notification", ["id": 4, "type": td("notificationTypeNewMessage")])
        let update = td("updateNotificationGroup", [
            "notification_group_id": 1, "notification_sound_id": "-1", "added_notifications": [incoming]
        ])
        check(inbox.shouldPlay(update) && !inbox.shouldPlay(update), "Sound once for a new message")
        let silent = td("updateNotificationGroup", ["notification_group_id": 2, "notification_sound_id": "0",
                                                     "added_notifications": [incoming]])
        check(!inbox.shouldPlay(silent), "Honor Telegram mute settings")
        print("PASS hourly schedule, active-history retention and notification deduplication")
    }

    @MainActor
    private static func testTDLib(_ path: URL) async throws {
        let lib = try TDLibrary(url: path)
        check(lib.version == "1.8.71", "Load the bundled signed TDLib dylib")
        let ids = Set([lib.create(), lib.create()])
        check(ids.count == 2, "Create two real TDLib clients")
        var waiting: Set<Int32> = []
        var closed: Set<Int32> = []
        lib.listen { events in
            for event in events where event.type == "updateAuthorizationState" {
                let id = Int32(clamping: event.number("@client_id"))
                let state = event.object("authorization_state").type
                if state == "authorizationStateWaitTdlibParameters", waiting.insert(id).inserted {
                    lib.send(td("close"), to: id)
                }
                if state == "authorizationStateClosed" { closed.insert(id) }
            }
        }
        for id in ids { lib.send(td("getAuthorizationState"), to: id) }
        for _ in 0..<50 {
            if waiting == ids && closed == ids {
                print("PASS TDLib \(lib.version) callbacks and clean close for two native clients")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        check(false, "Receive and close both native clients")
    }

    private static func event(_ client: Int32, _ type: String, _ fields: TDObject) -> TDObject {
        td(type, fields.merging(["@client_id": client]) { old, _ in old })
    }

    private static func message(_ id: Int64, chat: Int64, text: String) -> TDObject {
        td("message", ["id": id, "chat_id": chat, "date": 100,
                       "content": td("messageText", ["text": td("formattedText", ["text": text])])])
    }
}

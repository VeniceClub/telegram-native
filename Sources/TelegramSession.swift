import AppKit
import Foundation
import ImageIO

@MainActor
final class TelegramSession: ObservableObject {
    let id: UUID
    let client: Int32
    let profileName: String
    let transport: TDTransport

    private(set) var authorization = "starting"
    private(set) var qrLink = ""
    private(set) var connection = "正在连接"
    private(set) var accountName = ""
    private(set) var selected: Int64?
    private(set) var list: ChatList = .main
    private(set) var folders: [ChatList] = []
    private(set) var search = ""
    private(set) var searchResults: [Int64] = []
    private(set) var loadingChats = false
    private(set) var loadingHistory = false
    private(set) var error: String?
    private(set) var sponsored: SponsoredCard?
    private(set) var closed = false
    private(set) var unread = TelegramUnreadCounts()
    private(set) var attachmentBusy = false
    private(set) var imageURL: URL?

    var onUnread: ((TelegramUnreadCounts) -> Void)?
    var onSound: (() -> Void)?
    var isForegroundChat: ((Int64) -> Bool)?
    var isBackgroundAccount: (() -> Bool)?
    private var chats: [Int64: ChatRow] = [:]
    private var users: [Int64: MentionCandidate] = [:]
    private var cache = MessageCache()
    private var finishedHistory: Set<Int64> = []
    private var loadedRecentHistory: Set<Int64> = []
    private var fullLists: Set<String> = []
    private var inbox = NotificationInbox()
    private var fallbackAlert: Task<Void, Never>?
    private var connectionReady = false
    private var alertSettings: [Int64: TDObject] = [:]
    private var alertScopes: [String: TDObject] = [:]
    private var alertScopeByChat: [Int64: String] = [:]
    private var responses: [String: (TDObject) -> Void] = [:]
    private var lastViewed: [Int64: Int64] = [:]
    private var parameters: TDObject
    private var activeHistory: [Int64: UUID] = [:]
    private var drafts: [Int64: MentionDraft] = [:]
    private var lastLoadGeneration: UUID?
    private var sentReplacement: [Int64: Int64] = [:]
    private var currentUserID: Int64 = 0
    private let uploadDirectory: URL
    private var photoDrafts: [Int64: [PastedPhoto]] = [:]
    private var pendingPhotos: [Int64: [Int64: PastedPhoto]] = [:]
    private var inlinePaths: [Int64: URL] = [:]
    private var inlineRequests: [Int64: [CheckedContinuation<URL?, Never>]] = [:]
    private var deletedMessages: [Int64: Set<Int64>] = [:]

    init(profile: TelegramProfile, client: Int32, transport: TDTransport, api: APISettings,
         directory: URL, databaseKey: Data) {
        id = profile.id
        profileName = profile.name
        self.client = client
        self.transport = transport
        uploadDirectory = directory.appending(path: "Pasted Photos")
        parameters = td("setTdlibParameters", [
            "use_test_dc": false,
            "database_directory": directory.path,
            "files_directory": directory.appending(path: "Media").path,
            "database_encryption_key": databaseKey.base64EncodedString(),
            "use_file_database": true,
            "use_chat_info_database": true,
            "use_message_database": true,
            "use_secret_chats": false,
            "api_id": api.id, "api_hash": api.hash,
            "system_language_code": "zh-Hans",
            "device_model": "Telegram Native for Mac",
            "system_version": ProcessInfo.processInfo.operatingSystemVersionString,
            "application_version": "1.3"
        ])
    }

    var ready: Bool { authorization == "authorizationStateReady" }
    var selectedRow: ChatRow? { selected.flatMap { chats[$0] } }
    var messages: [ChatMessage] { selected.map { cache[$0] } ?? [] }
    var canLoadEarlier: Bool { selected.map { !finishedHistory.contains($0) } ?? false }
    var canLoadMoreChats: Bool { !fullLists.contains(list.id) && search.isEmpty }
    var draftState: MentionDraft { selected.flatMap { drafts[$0] } ?? MentionDraft() }
    var draft: String { draftState.text }
    var pastedPhotos: [PastedPhoto] { selected.flatMap { photoDrafts[$0] } ?? [] }

    func pastePhotos(from pasteboard: NSPasteboard) -> Bool {
        stagePastedPhotos(PastedPhoto.clipboardImages(pasteboard))
    }

    func stagePastedPhotos(_ rawImages: [Data]) -> Bool {
        guard let selected, ready, !rawImages.isEmpty else { return false }
        do {
            let photos = try PastedPhoto.prepare(rawImages, into: uploadDirectory)
            guard !photos.isEmpty else { return false }
            objectWillChange.send()
            photoDrafts[selected, default: []].append(contentsOf: photos)
            return true
        } catch {
            objectWillChange.send()
            self.error = "无法暂存剪贴板的图片。\(error.localizedDescription)"
            return true
        }
    }

    func removePastedPhoto(_ photo: PastedPhoto) {
        guard let selected else { return }
        objectWillChange.send()
        photoDrafts[selected]?.removeAll { $0.id == photo.id }
        try? FileManager.default.removeItem(at: photo.url)
    }

    func sendPastedPhotos(caption: String, reply: Int64?) {
        guard let selected, let photos = photoDrafts[selected], !photos.isEmpty else { return }
        objectWillChange.send()
        photoDrafts.removeValue(forKey: selected)
        let captionDraft = draft == caption ? draftState : MentionDraft(text: caption)
        draft("")
        for (index, photo) in photos.enumerated() {
            let image = td("inputPhoto", ["photo": td("inputFileLocal", ["path": photo.url.path]),
                                            "width": photo.width, "height": photo.height])
            var fields: TDObject = ["photo": image]
            if index == 0, !caption.isEmpty {
                fields["caption"] = captionDraft.formatted(trimmingWhitespace: false)
            }
            send(td("inputMessagePhoto", fields), to: selected, reply: index == 0 ? reply : nil, staged: photo)
        }
    }

    var rows: [ChatRow] {
        let local = chats.values.filter { row in
            if !search.isEmpty { return row.title.localizedCaseInsensitiveContains(search) }
            return row.order[list.id] != nil
        }.sorted {
            let left = $0.order[list.id] ?? 0
            let right = $1.order[list.id] ?? 0
            return (left, $0.id) > (right, $1.id)
        }
        let found = Set(local.map(\.id))
        return local + searchResults.filter { !found.contains($0) }.compactMap { chats[$0] }
    }

    func draft(_ text: String) {
        var next = draftState
        next.setText(text)
        setDraft(next)
    }

    func setDraft(_ next: MentionDraft) {
        guard let selected, next != draftState else { return }
        objectWillChange.send()
        drafts[selected] = next.text.isEmpty ? nil : next
    }

    func searchMentions(in chat: Int64, matching query: String,
                        completion: @escaping @MainActor ([MentionCandidate]) -> Void) {
        guard let row = chats[chat], row.supportsMentions else { completion([]); return }
        request(td("searchChatMembers", [
            "chat_id": chat, "query": query, "limit": 12, "filter": td("chatMembersFilterMention")
        ])) { [weak self] reply in
            guard let self, self.selected == chat else { completion([]); return }
            var used: Set<Int64> = []
            let candidates: [MentionCandidate] = reply.objects("members").compactMap { item in
                let sender = item.object("member_id")
                let id = sender.number("user_id")
                guard sender.type == "messageSenderUser", id > 0, id != self.currentUserID,
                      used.insert(id).inserted else { return nil }
                return self.users[id]
            }
            completion(candidates)
        }
    }

    func start() {
        request(td("setOption", ["name": "notification_group_count_max",
                                  "value": td("optionValueInteger", ["value": "25"])]))
    }

    func request(_ request: TDObject, onReply: ((TDObject) -> Void)? = nil) {
        guard !closed else { return }
        var request = request
        if let onReply {
            let tag = UUID().uuidString
            responses[tag] = onReply
            request["@extra"] = tag
        }
        transport.send(request, to: client)
    }

    private static let UIUpdates: Set<String> = [
        "updateAuthorizationState", "updateConnectionState", "updateNewChat", "updateChatTitle",
        "updateChatLastMessage", "updateChatPosition", "updateChatDraftMessage", "updateChatReadInbox",
        "updateChatReadOutbox", "updateChatNotificationSettings", "updateScopeNotificationSettings",
        "updateChatIsMarkedAsUnread", "updateChatFolders", "updateUser", "updateUnreadMessageCount",
        "updateActiveNotifications", "updateNotificationGroup", "updateNewMessage",
        "updateMessageSendSucceeded", "updateMessageSendFailed", "updateMessageContent",
        "updateMessageInteractionInfo", "updateDeleteMessages"
    ]

    func consume(_ batch: [TDObject]) {
        let relevant = batch.filter { item in
            if let token = item["@extra"] as? String, responses[token] != nil { return true }
            return Self.UIUpdates.contains(item.type)
        }
        guard !relevant.isEmpty else { return }
        objectWillChange.send()
        for item in relevant {
            if let token = item["@extra"] as? String, let callback = responses.removeValue(forKey: token) {
                callback(item)
                continue
            }
            handle(item)
        }
    }

    private func handle(_ item: TDObject) {
        let chatID = item.number("chat_id")
        switch item.type {
        case "updateAuthorizationState":
            handleAuthorization(item.object("authorization_state"))
        case "updateConnectionState":
            let state = item.object("state").type
            connectionReady = state == "connectionStateReady"
            if !connectionReady { cancelFallbackAlert() }
            switch state {
            case "connectionStateReady": connection = "已连接"
            case "connectionStateWaitingForNetwork": connection = "等待网络"
            case "connectionStateUpdating": connection = "同步中"
            default: connection = "正在连接"
            }
        case "updateNewChat":
            let chat = item.object("chat")
            if let row = ChatRow(chat) {
                chats[row.id] = row
                alertSettings[row.id] = chat.object("notification_settings")
                let type = chat.object("type")
                switch type.type {
                case "chatTypePrivate", "chatTypeSecret":
                    alertScopeByChat[row.id] = "notificationSettingsScopePrivateChats"
                case "chatTypeBasicGroup", "chatTypeSupergroup":
                    alertScopeByChat[row.id] = type.flag("is_channel")
                        ? "notificationSettingsScopeChannelChats" : "notificationSettingsScopeGroupChats"
                default: break
                }
            }
        case "updateChatNotificationSettings":
            alertSettings[chatID] = item.object("notification_settings")
        case "updateScopeNotificationSettings":
            alertScopes[item.object("scope").type] = item.object("notification_settings")
        case "updateChatTitle": chats[chatID]?.title = item.text("title")
        case "updateChatLastMessage":
            chats[chatID]?.updatePreview(item.object("last_message"))
            chats[chatID]?.setPositions(item.objects("positions"))
        case "updateChatPosition": chats[chatID]?.setPosition(item.object("position"))
        case "updateChatDraftMessage": chats[chatID]?.setPositions(item.objects("positions"))
        case "updateChatReadInbox": chats[chatID]?.unread = Int(item.number("unread_count"))
        case "updateChatReadOutbox":
            if let row = chats[chatID] {
                chats[chatID]?.lastReadOutbox = max(row.lastReadOutbox, item.number("last_read_outbox_message_id"))
            }
        case "updateChatIsMarkedAsUnread": chats[chatID]?.manualUnread = item.flag("is_marked_as_unread")
        case "updateChatFolders":
            folders = item.objects("chat_folders").map { folder in
                let title = folder.object("name").object("text").text("text")
                return .folder(folder.number("id"), title.isEmpty ? "聊天分组" : title)
            }
            if case .folder = list, !folders.contains(where: { $0.id == list.id }) { selectList(.main) }
        case "updateUser": recordUser(item.object("user"))
        case "updateUnreadMessageCount": handleUnread(item)
        case "updateActiveNotifications": inbox.seed(item.objects("groups"))
        case "updateNotificationGroup":
            if inbox.shouldPlay(item), ready { onSound?() }
        case "updateNewMessage":
            if let message = ChatMessage(item.object("message")) {
                merge(message)
                if !message.outgoing {
                    recordFallbackCandidate(message)
                    markRead(message)
                }
            }
        case "updateMessageSendSucceeded", "updateMessageSendFailed":
            if let message = ChatMessage(item.object("message")) {
                let old = item.number("old_message_id")
                if sentReplacement.count > 300 { sentReplacement.removeAll(keepingCapacity: true) }
                sentReplacement[old] = message.id
                cache.remove([old], from: message.chatID)
                merge(message)
                let staged = pendingPhotos[message.chatID]?.removeValue(forKey: old)
                    ?? pendingPhotos[message.chatID]?.removeValue(forKey: message.id)
                if message.failed {
                    if let staged { photoDrafts[message.chatID, default: []].append(staged) }
                    error = "消息发送失败。请检查网络或该会话的发言权限。"
                }
            }
        case "updateMessageContent":
            cache.edit(item.number("message_id"), chatID: chatID, body: MessageBody(item.object("new_content")))
        case "updateMessageInteractionInfo":
            cache.updateReactions(item.number("message_id"), chatID: chatID,
                                  reactions: EmojiReaction.from(item.object("interaction_info")))
        case "updateDeleteMessages":
            let ids = (item["message_ids"] as? [NSNumber] ?? []).map(\.int64Value)
            guard !item.flag("from_cache") else { break }
            recordDeletion(Set(ids), from: chatID)
        default: break
        }
    }

    private func recordUser(_ user: TDObject) {
        let id = user.number("id")
        guard id != 0 else { return }
        let name = [user.text("first_name"), user.text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
        let username = (user.object("usernames")["active_usernames"] as? [String])?.first ?? user.text("username")
        let label = name.isEmpty ? username : name
        if !label.isEmpty, user.object("type").type != "userTypeDeleted" {
            users[id] = MentionCandidate(id: id, name: label, username: username)
        } else {
            users.removeValue(forKey: id)
        }
        if id == currentUserID { accountName = name }
    }

    private func handleUnread(_ item: TDObject) {
        guard let list = ChatList.key(of: item.object("chat_list")), ["main", "archive"].contains(list) else { return }
        if item["unread_unmuted_count"] != nil,
           inbox.observeUnread(list: list, unmutedCount: max(0, Int(item.number("unread_unmuted_count"))),
                               allowFallback: allowBackgroundAlert) {
            fallbackAlert = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                guard let self else { return }
                self.fallbackAlert = nil
                if self.inbox.finishFallback(now: ProcessInfo.processInfo.systemUptime,
                                             allowFallback: self.allowBackgroundAlert) {
                    self.onSound?()
                }
            }
        }
        let count = max(0, Int(item.number("unread_count")))
        var next = unread
        if list == "main" { next.main = count }
        else { next.archive = count }
        guard next != unread else { return }
        unread = next
        onUnread?(next)
    }

    private var allowBackgroundAlert: Bool { ready && connectionReady && isBackgroundAccount?() == true }

    private func recordFallbackCandidate(_ message: ChatMessage) {
        guard allowBackgroundAlert, abs(message.date.timeIntervalSinceNow) < 20,
              let settings = alertSettings[message.chatID],
              settings.type == "chatNotificationSettings"
        else { return }
        let inherited = alertScopeByChat[message.chatID].flatMap { alertScopes[$0] }
        let sound = settings.flag("use_default_sound") ? inherited : settings
        let mute = settings.flag("use_default_mute_for") ? inherited : settings
        guard let sound, sound.number("sound_id") != 0, let mute, mute.number("mute_for") == 0 else { return }
        inbox.observeIncoming(chat: message.chatID, message: message.id, now: ProcessInfo.processInfo.systemUptime)
    }

    private func cancelFallbackAlert() {
        fallbackAlert?.cancel()
        fallbackAlert = nil
        inbox.clearFallback()
    }

    private func handleAuthorization(_ state: TDObject) {
        let prior = authorization
        authorization = state.type
        qrLink = state.text("link")
        error = nil
        switch authorization {
        case "authorizationStateWaitTdlibParameters":
            request(parameters) { [weak self] in self?.showError($0) }
        case "authorizationStateReady":
            if prior != authorization {
                for scope in ["notificationSettingsScopePrivateChats", "notificationSettingsScopeGroupChats",
                              "notificationSettingsScopeChannelChats"] {
                    request(td("getScopeNotificationSettings", ["scope": td(scope)])) { [weak self] reply in
                        guard reply.type == "scopeNotificationSettings" else { return }
                        self?.alertScopes[scope] = reply
                    }
                }
                request(td("getMe")) { [weak self] user in
                    guard let self, user.type == "user" else { return }
                    self.currentUserID = user.number("id")
                    self.recordUser(user)
                }
                loadChats()
            }
        case "authorizationStateClosed":
            clearSession()
            closed = true
            parameters = [:]
            responses.removeAll()
        case "authorizationStateLoggingOut":
            clearSession()
        default: break
        }
    }

    private func clearSession() {
        cancelFallbackAlert()
        alertSettings.removeAll()
        alertScopeByChat.removeAll()
        alertScopes.removeAll()
        chats.removeAll()
        users.removeAll()
        drafts.removeAll()
        photoDrafts.removeAll()
        pendingPhotos.removeAll()
        deletedMessages.removeAll()
        inlinePaths.removeAll()
        let waiting = inlineRequests.values.flatMap { $0 }
        inlineRequests.removeAll()
        for continuation in waiting { continuation.resume(returning: nil) }
        finishedHistory.removeAll()
        loadedRecentHistory.removeAll()
        activeHistory.removeAll()
        fullLists.removeAll()
        sentReplacement.removeAll()
        lastViewed.removeAll()
        folders = []
        search = ""
        searchResults = []
        list = .main
        selected = nil
        sponsored = nil
        inbox = NotificationInbox()
        accountName = ""
        currentUserID = 0
        cache.reclaim(keeping: nil)
        unread = TelegramUnreadCounts()
        onUnread?(unread)
    }

    func authenticateQR() {
        authenticate(td("requestQrCodeAuthentication", ["other_user_ids": []]))
    }

    func authenticate(_ request: TDObject) {
        objectWillChange.send()
        error = nil
        self.request(request) { [weak self] in self?.showError($0) }
    }

    func selectedChatName(_ message: ChatMessage) -> String {
        if message.outgoing { return "我" }
        if message.senderIsChat { return chats[message.senderID]?.title ?? selectedRow?.title ?? "" }
        return users[message.senderID]?.name ?? selectedRow?.title ?? ""
    }

    func selectList(_ list: ChatList) {
        guard self.list != list else { return }
        objectWillChange.send()
        self.list = list
        search = ""
        searchResults = []
        loadingChats = false
        loadChats()
    }

    func updateSearch(_ value: String) {
        guard search != value else { return }
        objectWillChange.send()
        search = value
        searchResults = []
    }

    func searchServer() {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        request(td("searchPublicChats", ["query": query])) { [weak self] response in
            guard let self, self.search.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
            if response.type == "chats" {
                self.searchResults = (response["chat_ids"] as? [NSNumber] ?? []).map(\.int64Value)
            } else { self.showError(response) }
        }
    }

    func loadChats() {
        guard ready, !loadingChats, !fullLists.contains(list.id) else { return }
        objectWillChange.send()
        loadingChats = true
        let requestedList = list
        let generation = UUID()
        lastLoadGeneration = generation
        request(td("loadChats", ["chat_list": requestedList.request, "limit": 80])) { [weak self] reply in
            guard let self else { return }
            if reply.type == "error", reply.number("code") == 404 { self.fullLists.insert(requestedList.id) }
            if self.lastLoadGeneration == generation { self.loadingChats = false }
        }
    }

    func open(_ id: Int64) {
        guard ready, !closed else { return }
        objectWillChange.send()
        if let selected, selected != id { request(td("closeChat", ["chat_id": selected])) }
        if selected != id {
            sponsored = nil
            request(td("openChat", ["chat_id": id]))
            if chats[id]?.isChannel == true {
                request(td("getChatSponsoredMessages", ["chat_id": id])) { [weak self] result in
                    guard let self, self.selected == id else { return }
                    self.sponsored = result.objects("messages").first.flatMap(SponsoredCard.init)
                }
            }
        }
        selected = id
        visitChatHistory(id)
        loadRecentHistory(chat: id)
        markVisibleRead()
    }

    func detachChat() {
        guard let selected else { return }
        request(td("closeChat", ["chat_id": selected]))
    }

    func resumeChat() {
        guard let selected else { return }
        request(td("openChat", ["chat_id": selected]))
        markVisibleRead()
    }

    func loadEarlier() {
        guard let selected, !finishedHistory.contains(selected) else { return }
        if loadedRecentHistory.contains(selected) {
            loadHistory(chat: selected, from: cache[selected].first?.id ?? 0, since: nil)
        } else {
            loadRecentHistory(chat: selected)
        }
    }

    private func visitChatHistory(_ chat: Int64) {
        cache.visit(chat)
        pruneHistoryState()
        loadingHistory = activeHistory[chat] != nil
    }

    private func pruneHistoryState() {
        let retained = cache.contents.keys
        finishedHistory.formIntersection(retained)
        loadedRecentHistory.formIntersection(retained)
        activeHistory = activeHistory.filter { cache.contents[$0.key] != nil }
    }

    private func loadRecentHistory(chat: Int64) {
        guard !loadedRecentHistory.contains(chat) else { return }
        loadHistory(chat: chat, from: 0, since: Date().addingTimeInterval(-86_400))
    }

    private func loadHistory(chat: Int64, from: Int64, since: Date?) {
        guard activeHistory[chat] == nil else { return }
        let requestID = UUID()
        activeHistory[chat] = requestID
        objectWillChange.send()
        if chat == selected { loadingHistory = true }
        request(td("getChatHistory", ["chat_id": chat, "from_message_id": from,
                                      "offset": 0, "limit": 100, "only_local": false])) { [weak self] reply in
            guard let self, self.activeHistory[chat] == requestID else { return }
            self.activeHistory.removeValue(forKey: chat)
            if reply.type != "messages" {
                if chat == self.selected { self.loadingHistory = false; self.showError(reply) }
                return
            }
            let page = reply.objects("messages").compactMap(ChatMessage.init).filter {
                $0.chatID == chat && (from == 0 || $0.id < from)
            }
            if page.isEmpty { self.finishedHistory.insert(chat) }
            let deleted = self.deletedMessages[chat] ?? []
            let visible = page.filter { !deleted.contains($0.id) }
            if let since {
                let recent = visible.filter { $0.date >= since }
                if from == 0, recent.isEmpty, self.cache[chat].isEmpty, let latest = visible.first {
                    // Keep the latest message as context for a chat with no messages today.
                    self.cache.merge([latest], for: chat)
                } else {
                    self.cache.merge(recent, for: chat)
                }
                if let oldest = page.last, oldest.date >= since {
                    if chat == self.selected {
                        self.loadHistory(chat: chat, from: oldest.id, since: since)
                        self.markVisibleRead()
                    }
                    return
                }
                self.loadedRecentHistory.insert(chat)
            } else {
                self.cache.merge(visible, for: chat)
            }
            if chat == self.selected { self.loadingHistory = false }
            if chat == self.selected { self.markVisibleRead() }
        }
    }

    private func merge(_ message: ChatMessage) {
        if sentReplacement[message.id] == nil, deletedMessages[message.chatID]?.contains(message.id) != true {
            cache.merge([message], for: message.chatID)
        }
    }

    private func recordDeletion(_ ids: Set<Int64>, from chat: Int64) {
        if deletedMessages.count > 128 { deletedMessages.removeAll(keepingCapacity: true) }
        if (deletedMessages[chat]?.count ?? 0) > 2_048 { deletedMessages[chat] = [] }
        deletedMessages[chat, default: []].formUnion(ids)
        cache.remove(ids, from: chat)
    }

    func markVisibleRead() {
        if let message = messages.last(where: { !$0.outgoing }) { markRead(message) }
    }

    private func markRead(_ message: ChatMessage) {
        guard isForegroundChat?(message.chatID) == true,
              message.id > (lastViewed[message.chatID] ?? 0) else { return }
        lastViewed[message.chatID] = message.id
        request(td("viewMessages", [
            "chat_id": message.chatID, "message_ids": [message.id],
            "source": td("messageSourceChatHistory"), "force_read": true
        ]))
    }

    func sendText(_ input: String, reply: Int64? = nil, edit: Int64? = nil,
                  editedDraft: MentionDraft? = nil) {
        let composition = editedDraft ?? (input == draft ? draftState : MentionDraft(text: input))
        let formatted = composition.formatted(trimmingWhitespace: true)
        guard let selected, !formatted.text("text").isEmpty else { return }
        let content = td("inputMessageText", ["text": formatted, "clear_draft": true])
        if let edit {
            request(td("editMessageText", ["chat_id": selected, "message_id": edit,
                                           "input_message_content": content])) { [weak self] response in
                guard let self else { return }
                if let message = ChatMessage(response) { self.merge(message) }
                else { self.showError(response) }
            }
        } else {
            send(content, to: selected, reply: reply)
            draft("")
        }
    }

    func sendFile(_ url: URL, reply: Int64? = nil) {
        guard let selected else { return }
        let document = td("inputMessageDocument", ["document": td("inputFileLocal", ["path": url.path])])
        send(document, to: selected, reply: reply)
    }

    func sendPhoto(_ url: URL, reply: Int64? = nil) {
        guard let selected else { return }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            sendFile(url, reply: reply)
            return
        }
        let photo = td("inputPhoto", ["photo": td("inputFileLocal", ["path": url.path]),
                                      "width": width, "height": height])
        send(td("inputMessagePhoto", ["photo": photo]), to: selected, reply: reply)
    }

    func sponsoredShown(_ card: SponsoredCard) {
        guard let selected, sponsored == card, isForegroundChat?(selected) == true else { return }
        request(td("viewMessages", ["chat_id": selected, "message_ids": [card.id],
                                    "source": td("messageSourceChatHistory"), "force_read": false]))
    }

    func openSponsor(_ card: SponsoredCard) {
        guard let selected, sponsored == card, let url = card.url else { return }
        request(td("clickChatSponsoredMessage", ["chat_id": selected, "message_id": card.id,
                                                  "is_media_click": false, "from_fullscreen": false]))
        NSWorkspace.shared.open(url)
    }

    private func send(_ content: TDObject, to chat: Int64, reply: Int64?, staged: PastedPhoto? = nil) {
        var fields: TDObject = ["chat_id": chat, "input_message_content": content]
        if let reply { fields["reply_to"] = td("inputMessageReplyToMessage", ["message_id": reply]) }
        request(td("sendMessage", fields)) { [weak self] response in
            guard let self else { return }
            if let message = ChatMessage(response) {
                self.merge(message)
                if let staged, message.pending, self.sentReplacement[message.id] == nil {
                    self.pendingPhotos[chat, default: [:]][message.id] = staged
                } else if let staged, message.failed {
                    self.photoDrafts[chat, default: []].append(staged)
                }
            } else {
                self.showError(response)
                if let staged {
                    self.photoDrafts[chat, default: []].append(staged)
                    if self.drafts[chat] == nil {
                        self.drafts[chat] = MentionDraft(formatted: content.object("caption"))
                    }
                } else if content.type == "inputMessageText", self.drafts[chat] == nil {
                    self.drafts[chat] = MentionDraft(formatted: content.object("text"))
                }
            }
        }
    }

    var forwardTargets: [ChatRow] {
        chats.values.filter(\.canSend).sorted {
            ($0.order["main"] ?? 0, $0.id) > ($1.order["main"] ?? 0, $1.id)
        }
    }

    func forward(_ message: ChatMessage, to chat: Int64) {
        request(td("forwardMessages", ["chat_id": chat, "from_chat_id": message.chatID,
                                       "message_ids": [message.id]])) { [weak self] result in
            if result.type == "messages" { self?.open(chat) }
            else { self?.showError(result) }
        }
    }

    func deletionOptions(for message: ChatMessage, completion: @escaping (DeletionOptions) -> Void) {
        request(td("getMessageProperties", ["chat_id": message.chatID, "message_id": message.id])) { [weak self] result in
            if let options = DeletionOptions(message: message, properties: result) {
                completion(options)
            } else {
                self?.showError(result, fallback: "这个会话中的这条消息无法删除。")
            }
        }
    }

    func delete(_ message: ChatMessage, forEveryone: Bool) {
        request(td("deleteMessages", ["chat_id": message.chatID, "message_ids": [message.id],
                                      "revoke": forEveryone])) { [weak self] result in
            if result.type == "ok" { self?.recordDeletion([message.id], from: message.chatID) }
            else { self?.showError(result) }
        }
    }

    func react(_ emoji: String, to message: ChatMessage) {
        let remove = message.reactions.contains { $0.id == emoji && $0.chosen }
        request(td(remove ? "removeMessageReaction" : "addMessageReaction", [
            "chat_id": message.chatID, "message_id": message.id,
            "reaction_type": td("reactionTypeEmoji", ["emoji": emoji])
        ])) { [weak self] result in self?.showError(result) }
    }

    func inlinePhotoURL(_ photo: PhotoPreview) async -> URL? {
        let files = FileManager.default
        if let path = photo.localPath, files.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        if let url = inlinePaths[photo.fileID], files.fileExists(atPath: url.path) { return url }
        guard ready, !closed, !Task.isCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            if inlineRequests[photo.fileID] != nil {
                inlineRequests[photo.fileID, default: []].append(continuation)
                return
            }
            inlineRequests[photo.fileID] = [continuation]
            request(td("downloadFile", ["file_id": photo.fileID, "priority": 4, "offset": 0,
                                        "limit": 0, "synchronous": true])) { [weak self] result in
                guard let self else { return }
                let local = result.object("local")
                let path = local.text("path")
                let url = local.flag("is_downloading_completed") && !path.isEmpty
                    ? URL(fileURLWithPath: path) : nil
                if self.inlinePaths.count > 400 { self.inlinePaths.removeAll(keepingCapacity: true) }
                self.inlinePaths[photo.fileID] = url
                let waiting = self.inlineRequests.removeValue(forKey: photo.fileID) ?? []
                for continuation in waiting { continuation.resume(returning: url) }
            }
        }
    }

    func openAttachment(_ attachment: Attachment) {
        guard !attachmentBusy else { return }
        objectWillChange.send()
        attachmentBusy = true
        request(td("downloadFile", ["file_id": attachment.id, "priority": 16, "offset": 0,
                                    "limit": 0, "synchronous": true])) { [weak self] result in
            guard let self else { return }
            self.attachmentBusy = false
            let path = result.object("local").text("path")
            guard !path.isEmpty else { self.showError(result, fallback: "暂时无法下载此附件。"); return }
            let url = URL(fileURLWithPath: path)
            if attachment.isImage {
                self.imageURL = url
            } else {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func closeImage() {
        objectWillChange.send()
        imageURL = nil
    }

    func clearError() {
        objectWillChange.send()
        error = nil
    }

    func logOut() {
        request(td("logOut")) { [weak self] in self?.showError($0) }
    }

    @discardableResult
    func reclaim(keepVisible: Bool) -> Int {
        objectWillChange.send()
        let kept = keepVisible ? selected : nil
        inlinePaths.removeAll(keepingCapacity: false)
        let released = cache.reclaim(keeping: kept)
        pruneHistoryState()
        if kept == nil { loadingHistory = false }
        return released
    }

    func restoreAfterReclaim() {
        guard let selected, !loadedRecentHistory.contains(selected) else { return }
        visitChatHistory(selected)
        loadRecentHistory(chat: selected)
    }

    private func showError(_ response: TDObject, fallback: String? = nil) {
        guard response.type == "error" || fallback != nil else { return }
        let message = response.text("message")
        error = message.isEmpty ? fallback : message
    }
}

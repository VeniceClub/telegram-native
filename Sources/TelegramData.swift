import Foundation

enum ChatList: Hashable, Identifiable {
    case main, archive, folder(Int64, String)

    var id: String {
        switch self {
        case .main: "main"
        case .archive: "archive"
        case .folder(let id, _): "folder-\(id)"
        }
    }

    var label: String {
        switch self {
        case .main: "全部"
        case .archive: "归档"
        case .folder(_, let title): title
        }
    }

    var request: TDObject {
        switch self {
        case .main: td("chatListMain")
        case .archive: td("chatListArchive")
        case .folder(let id, _): td("chatListFolder", ["chat_folder_id": id])
        }
    }

    static func key(of object: TDObject) -> String? {
        switch object.type {
        case "chatListMain": "main"
        case "chatListArchive": "archive"
        case "chatListFolder": "folder-\(object.number("chat_folder_id"))"
        default: nil
        }
    }
}

struct TelegramUnreadCounts: Equatable {
    var main = 0
    var archive = 0

    subscript(list: ChatList) -> Int {
        switch list {
        case .main: main
        case .archive: archive
        case .folder: 0
        }
    }
}

struct ChatRow: Identifiable, Equatable {
    let id: Int64
    var title: String
    var kind: String
    var isChannel: Bool
    var unread: Int
    var manualUnread: Bool
    var lastReadOutbox: Int64
    var canSend: Bool
    var preview: String
    var date: Date?
    var order: [String: Int64] = [:]
    var pinned: Set<String> = []

    var supportsMentions: Bool {
        kind == "chatTypeBasicGroup" || (kind == "chatTypeSupergroup" && !isChannel)
    }

    init?(_ chat: TDObject) {
        id = chat.number("id")
        guard id != 0 else { return nil }
        title = chat.text("title")
        kind = chat.object("type").type
        isChannel = chat.object("type").flag("is_channel")
        unread = Int(chat.number("unread_count"))
        manualUnread = chat.flag("is_marked_as_unread")
        lastReadOutbox = chat.number("last_read_outbox_message_id")
        let permissions = chat.object("permissions")
        canSend = permissions.isEmpty || permissions.flag("can_send_basic_messages")
            || isChannel
        preview = ""
        updatePreview(chat.object("last_message"))
        setPositions(chat.objects("positions"))
    }

    mutating func updatePreview(_ message: TDObject) {
        let content = message.object("content")
        preview = content.isEmpty ? "" : MessageBody(content).text
        let unix = message.number("date")
        date = unix > 0 ? Date(timeIntervalSince1970: Double(unix)) : nil
    }

    mutating func setPositions(_ positions: [TDObject]) {
        order.removeAll(keepingCapacity: true)
        pinned.removeAll(keepingCapacity: true)
        for position in positions { setPosition(position) }
    }

    mutating func setPosition(_ position: TDObject) {
        guard let list = ChatList.key(of: position.object("list")) else { return }
        let positionValue = position.number("order")
        if positionValue == 0 {
            order.removeValue(forKey: list)
            pinned.remove(list)
        } else {
            order[list] = positionValue
            if position.flag("is_pinned") { pinned.insert(list) } else { pinned.remove(list) }
        }
    }
}

struct Attachment: Equatable {
    let id: Int64
    let name: String
    let isImage: Bool

    init?(_ file: TDObject, name: String, isImage: Bool = false) {
        id = file.number("id")
        guard id > 0 else { return nil }
        self.name = name
        self.isImage = isImage
    }
}

struct PhotoPreview: Hashable {
    let fileID: Int64
    let width: Int
    let height: Int
    let localPath: String?

    init?(_ file: TDObject, width: Int64, height: Int64) {
        fileID = file.number("id")
        guard fileID > 0 else { return nil }
        self.width = Int(max(width, 1))
        self.height = Int(max(height, 1))
        let local = file.object("local")
        let path = local.text("path")
        localPath = local.flag("is_downloading_completed") && !path.isEmpty ? path : nil
    }

    static func thumbnail(from sizes: [TDObject]) -> Self? {
        let candidates = sizes.compactMap {
            Self($0.object("photo"), width: $0.number("width"), height: $0.number("height"))
        }
        return candidates.min {
            abs(max($0.width, $0.height) - 480) < abs(max($1.width, $1.height) - 480)
        }
    }
}

enum OutgoingReceipt: Equatable {
    case pending, failed, sent, read

    static func forMessage(_ message: ChatMessage, lastRead: Int64) -> Self? {
        guard message.outgoing else { return nil }
        if message.failed { return .failed }
        if message.pending { return .pending }
        return message.id > 0 && message.id <= lastRead ? .read : .sent
    }
}

struct MessageBody: Equatable {
    let text: String
    let attachment: Attachment?
    let photo: PhotoPreview?
    let isUncaptionedPhoto: Bool
    let mentions: [MentionSpan]
    let plainText: Bool

    init(_ content: TDObject) {
        let formatted = content.type == "messageText" ? content.object("text") : content.object("caption")
        let caption = content.object("caption").text("text")
        mentions = formatted.objects("entities").compactMap(MentionSpan.init)
        plainText = content.type == "messageText"
        var label = ""
        var file: Attachment?
        var preview: PhotoPreview?
        switch content.type {
        case "messageText":
            label = content.object("text").text("text")
        case "messagePhoto":
            label = "照片"
            let sizes = content.object("photo").objects("sizes")
            let largest = sizes.max {
                max($0.number("width"), $0.number("height")) < max($1.number("width"), $1.number("height"))
            }
            file = largest.flatMap { Attachment($0.object("photo"), name: "照片", isImage: true) }
            preview = PhotoPreview.thumbnail(from: sizes)
        case "messageDocument":
            let document = content.object("document")
            label = document.text("file_name")
            if label.isEmpty { label = "文件" }
            let image = document.text("mime_type").hasPrefix("image/")
            let original = document.object("document")
            file = Attachment(original, name: label, isImage: image)
            if image {
                let thumb = document.object("thumbnail")
                preview = PhotoPreview(thumb.object("file"), width: thumb.number("width"), height: thumb.number("height"))
                if preview == nil, (1...4_194_304).contains(original.number("size")) {
                    preview = PhotoPreview(original, width: 480, height: 360)
                }
            }
        case "messageVideo", "messageAnimation", "messageAudio", "messageVoiceNote", "messageVideoNote":
            let kinds = ["messageVideo": ("video", "视频"), "messageAnimation": ("animation", "动画"),
                         "messageAudio": ("audio", "音频"), "messageVoiceNote": ("voice_note", "语音消息"),
                         "messageVideoNote": ("video_note", "视频消息")]
            if let (key, name) = kinds[content.type] {
                label = name
                file = Attachment(content.object(key).object(key), name: name)
            }
        case "messageSticker":
            let sticker = content.object("sticker")
            label = "贴纸 " + sticker.text("emoji")
            file = Attachment(sticker.object("sticker"), name: "贴纸")
        case "messagePoll": label = "投票 · " + content.object("poll").object("question").text("text")
        case "messageLocation", "messageVenue": label = "位置"
        case "messageContact": label = "联系人"
        case "messageCall": label = "通话记录"
        default: label = "Telegram 消息"
        }
        text = caption.isEmpty ? label : caption
        attachment = file
        photo = preview
        isUncaptionedPhoto = content.type == "messagePhoto" && caption.isEmpty
    }
}

struct EmojiReaction: Identifiable, Equatable {
    let id: String
    let count: Int64
    let chosen: Bool

    init?(_ value: TDObject) {
        let reaction = value.object("type")
        guard reaction.type == "reactionTypeEmoji" else { return nil }
        id = reaction.text("emoji")
        count = value.number("total_count")
        chosen = value.flag("is_chosen")
        guard !id.isEmpty, count > 0 else { return nil }
    }

    static func from(_ info: TDObject) -> [Self] {
        info.object("reactions").objects("reactions").compactMap(Self.init)
    }
}

struct ChatMessage: Identifiable, Equatable {
    let id: Int64
    let chatID: Int64
    let senderID: Int64
    let senderIsChat: Bool
    let outgoing: Bool
    let date: Date
    let replyTo: Int64?
    let pending: Bool
    let failed: Bool
    var body: MessageBody
    var reactions: [EmojiReaction]

    init?(_ message: TDObject) {
        id = message.number("id")
        chatID = message.number("chat_id")
        guard id != 0, chatID != 0 else { return nil }
        let sender = message.object("sender_id")
        senderIsChat = sender.type == "messageSenderChat"
        senderID = sender.number(senderIsChat ? "chat_id" : "user_id")
        outgoing = message.flag("is_outgoing")
        date = Date(timeIntervalSince1970: Double(message.number("date")))
        let reply = message.object("reply_to")
        replyTo = reply.type == "messageReplyToMessage" ? reply.number("message_id") : nil
        pending = message.object("sending_state").type == "messageSendingStatePending"
        failed = message.object("sending_state").type == "messageSendingStateFailed"
        body = MessageBody(message.object("content"))
        reactions = EmojiReaction.from(message.object("interaction_info"))
    }
}

struct DeletionOptions: Identifiable {
    let message: ChatMessage
    let forEveryone: Bool
    let onlyForSelf: Bool
    var id: Int64 { message.id }

    init?(message: ChatMessage, properties: TDObject) {
        self.message = message
        forEveryone = properties.flag("can_be_deleted_for_all_users")
        onlyForSelf = properties.flag("can_be_deleted_only_for_self")
        guard forEveryone || onlyForSelf else { return nil }
    }
}

struct SponsoredCard: Equatable {
    let id: Int64
    let title: String
    let text: String
    let url: URL?
    let button: String

    init?(_ item: TDObject) {
        id = item.number("message_id")
        guard id > 0 else { return nil }
        title = item.text("title")
        text = MessageBody(item.object("content")).text
        let raw = URL(string: item.object("sponsor").text("url"))
        url = raw.flatMap { candidate in
            ["https", "http", "tg"].contains(candidate.scheme?.lowercased() ?? "") ? candidate : nil
        }
        button = item.text("button_text")
    }
}

struct MessageCache {
    private(set) var contents: [Int64: [ChatMessage]] = [:]
    private var used: [Int64] = []
    private let retainedChats = 4

    subscript(chatID: Int64) -> [ChatMessage] { contents[chatID] ?? [] }

    mutating func visit(_ id: Int64) {
        used.removeAll { $0 == id }
        used.insert(id, at: 0)
        for expired in used.dropFirst(retainedChats) { contents.removeValue(forKey: expired) }
        used = Array(used.prefix(retainedChats))
        if contents[id] == nil { contents[id] = [] }
    }

    mutating func merge(_ messages: [ChatMessage], for id: Int64) {
        guard let existing = contents[id] else { return }
        var combined = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for message in messages where message.chatID == id { combined[message.id] = message }
        contents[id] = combined.values.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }

    mutating func remove(_ ids: Set<Int64>, from chatID: Int64) {
        contents[chatID]?.removeAll { ids.contains($0.id) }
    }

    mutating func edit(_ id: Int64, chatID: Int64, body: MessageBody) {
        if let index = contents[chatID]?.firstIndex(where: { $0.id == id }) {
            contents[chatID]?[index].body = body
        }
    }

    mutating func updateReactions(_ id: Int64, chatID: Int64, reactions: [EmojiReaction]) {
        if let index = contents[chatID]?.firstIndex(where: { $0.id == id }) {
            contents[chatID]?[index].reactions = reactions
        }
    }

    @discardableResult
    mutating func reclaim(keeping chatID: Int64?) -> Int {
        let oldCount = contents.values.reduce(0) { $0 + $1.count }
        let retained = chatID.flatMap { contents[$0] }
        contents = [:]
        used = []
        if let chatID, let retained {
            used = [chatID]
            contents[chatID] = retained
        }
        return oldCount - (retained?.count ?? 0)
    }
}

struct NotificationInbox {
    private struct MessageKey: Hashable {
        let chat: Int64
        let id: Int64
    }

    private var maximumByGroup: [Int64: Int64] = [:]
    private var recentIncoming: [MessageKey: TimeInterval] = [:]
    private var handled: [MessageKey: TimeInterval] = [:]
    private var unmutedByList: [String: Int] = [:]
    private var fallbackBaseline: Int?

    mutating func observeIncoming(chat: Int64, message: Int64, now: TimeInterval) {
        recentIncoming = recentIncoming.filter { now - $0.value <= 12 }
        handled = handled.filter { now - $0.value <= 180 }
        recentIncoming[MessageKey(chat: chat, id: message)] = now
    }

    mutating func observeUnread(list: String, unmutedCount: Int, allowFallback: Bool) -> Bool {
        let totalBefore = unmutedByList.values.reduce(0, +)
        let previous = unmutedByList.updateValue(unmutedCount, forKey: list)
        guard allowFallback, let previous, unmutedCount > previous, fallbackBaseline == nil else { return false }
        fallbackBaseline = totalBefore
        return true
    }

    mutating func finishFallback(now: TimeInterval, allowFallback: Bool) -> Bool {
        let baseline = fallbackBaseline
        fallbackBaseline = nil
        guard allowFallback, let baseline, unmutedByList.values.reduce(0, +) > baseline else { return false }
        let candidates = recentIncoming.filter { now - $0.value <= 8 && handled[$0.key] == nil }
        for key in candidates.keys { handled[key] = now }
        return !candidates.isEmpty
    }

    mutating func clearFallback() {
        fallbackBaseline = nil
        recentIncoming.removeAll(keepingCapacity: true)
        unmutedByList.removeAll(keepingCapacity: true)
    }

    mutating func seed(_ groups: [TDObject]) {
        for group in groups {
            let id = group.number("id")
            let highest = group.objects("notifications").map { $0.number("id") }.max() ?? 0
            maximumByGroup[id] = max(highest, maximumByGroup[id] ?? 0)
        }
    }

    mutating func shouldPlay(_ update: TDObject, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let id = update.number("notification_group_id")
        let maximum = maximumByGroup[id] ?? 0
        let added = update.objects("added_notifications")
        let highest = added.map { $0.number("id") }.max() ?? 0
        maximumByGroup[id] = max(maximum, highest)
        handled = handled.filter { now - $0.value <= 180 }
        let soundEnabled = update.number("notification_sound_id") != 0
        var play = false
        for notification in added {
            guard notification.number("id") > maximum else { continue }
            let type = notification.object("type")
            let message = type.object("message")
            let id: Int64
            switch type.type {
            case "notificationTypeNewMessage":
                guard !message.flag("is_outgoing") else { continue }
                id = message.number("id")
            case "notificationTypeNewPushMessage":
                guard !type.flag("is_outgoing") else { continue }
                id = type.number("message_id")
            default:
                continue
            }
            let key = MessageKey(chat: update.number("chat_id"), id: id)
            let alreadyHandled = id != 0 && handled.updateValue(now, forKey: key) != nil
            if soundEnabled, !alreadyHandled, !notification.flag("is_silent") { play = true }
        }
        return play
    }
}

struct MemorySchedule {
    static let interval: TimeInterval = 3_600
    private var last: TimeInterval

    init(now: TimeInterval) { last = now }

    mutating func shouldRun(now: TimeInterval, forced: Bool = false) -> Bool {
        guard forced || now - last >= Self.interval else { return false }
        last = now
        return true
    }
}

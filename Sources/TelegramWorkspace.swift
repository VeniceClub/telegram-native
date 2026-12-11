import AppKit
import Darwin
import ImageIO

@MainActor
final class TelegramWorkspace: ObservableObject {
    @Published private(set) var prefs = TelegramPreferences()
    @Published private(set) var sessions: [UUID: TelegramSession] = [:]
    @Published private(set) var badges: [UUID: TelegramUnreadCounts] = [:]
    @Published private(set) var api: APISettings?
    @Published private(set) var apiNeedsAuthorization = false
    @Published private(set) var protectedAccounts: Set<UUID> = []
    @Published private(set) var accountProblems: [UUID: String] = [:]
    let usesBundledAPI: Bool
    var telegramPaneVisible = true
    @Published private(set) var libraryVersion: String?
    @Published private(set) var loadProblem: String?
    @Published private(set) var cleanup: Date?
    @Published private(set) var freedMessages = 0
    @Published var error: String?

    private let store: AccountStore
    private let bundledAPI: URL?
    private let secrets: TelegramSecrets
    private var transport: TDTransport?
    private var routed: [Int32: TelegramSession] = [:]
    private var removals: Set<UUID> = []
    private var schedule = MemorySchedule(now: Date.timeIntervalSinceReferenceDate)
    private var cleanTimer: DispatchSourceTimer?
    private var wakeObserver: NSObjectProtocol?
    private var termination: (() -> Void)?
    private var closing = false
    private var readable = true
    private let alertSound = TelegramAlertSound()
    private var started = false

    init(store: AccountStore = AccountStore(), secrets: TelegramSecrets = KeychainSecrets(),
         transport: TDTransport? = nil,
         bundledAPI: URL? = Bundle.main.url(forResource: APISettings.resourceName, withExtension: "json")) {
        self.store = store
        self.secrets = secrets
        self.transport = transport
        self.bundledAPI = bundledAPI
        usesBundledAPI = bundledAPI != nil
        do { prefs = try store.read() }
        catch {
            self.error = "无法读取账号卡片。\(error.localizedDescription)"
            readable = false
        }
    }

    var current: TelegramProfile? {
        prefs.profiles.first { $0.id == prefs.selected } ?? prefs.profiles.first
    }

    func start() {
        guard !started else { return }
        started = true
        if transport != nil { attach() } else { loadLibrary() }
        loadAPI(interaction: .quiet)
        startReadyProfiles()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + MemorySchedule.interval,
                       repeating: .seconds(Int(MemorySchedule.interval)), leeway: .seconds(5))
        timer.setEventHandler { [weak self] in self?.reclaim() }
        timer.resume()
        cleanTimer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reclaim() }
        }
    }

    func loadLibrary() {
        guard transport == nil else { return }
        do {
            let lib = try TDLibrary()
            transport = lib
            libraryVersion = lib.version
            loadProblem = nil
            attach()
            startReadyProfiles()
        } catch {
            loadProblem = error.localizedDescription
        }
    }

    private func attach() {
        transport?.listen { [weak self] events in self?.receive(events) }
    }

    private func loadAPI(interaction: KeychainInteraction) {
        do {
            if let preset = try APISettings.bundled(at: bundledAPI) {
                api = preset
            } else {
                api = try secrets.loadAPI(interaction)
            }
            apiNeedsAuthorization = false
        } catch let issue as KeychainAccessProblem where issue.canRetryInteractively {
            apiNeedsAuthorization = true
        } catch {
            self.error = usesBundledAPI ? "安装包里的 Telegram API 配置无法读取。"
                : error.localizedDescription
        }
    }

    func authorizeCurrent() {
        if apiNeedsAuthorization { loadAPI(interaction: .userInitiated) }
        guard let current else { return }
        start(current, interaction: .userInitiated)
        startReadyProfiles()
    }

    func configure(_ value: APISettings) -> Bool {
        guard !usesBundledAPI else { return false }
        do {
            try secrets.saveAPI(value)
            let previous = api
            api = value
            if previous != nil, previous != value {
                for session in sessions.values {
                    session.request(td("close"))
                }
            }
            startReadyProfiles()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func startReadyProfiles() {
        for profile in prefs.profiles { start(profile) }
    }

    func start(_ profile: TelegramProfile, interaction: KeychainInteraction = .quiet) {
        guard let transport, let api, sessions[profile.id] == nil, !closing else { return }
        do {
            let directory = try store.directory(for: profile.id)
            let databaseNames = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            let hasDatabase = databaseNames.contains { name in
                name == "td.binlog" || name.hasPrefix("db.sqlite")
            }
            let key = try secrets.databaseKey(for: profile.id, interaction: interaction,
                                              allowCreation: !hasDatabase)
            protectedAccounts.remove(profile.id)
            accountProblems.removeValue(forKey: profile.id)
            let client = transport.create()
            let session = TelegramSession(profile: profile, client: client, transport: transport,
                                          api: api, directory: directory, databaseKey: key)
            session.onUnread = { [weak self] count in self?.badges[profile.id] = count }
            session.isBackgroundAccount = { [weak self] in
                guard let self else { return false }
                return !self.telegramPaneVisible || self.current?.id != profile.id
            }
            session.isForegroundChat = { [weak self, weak session] chatID in
                self?.telegramPaneVisible == true
                    && self?.current?.id == profile.id && session?.selected == chatID
                    && NSApp?.isActive == true && NSApp?.keyWindow != nil
            }
            session.onSound = { [weak self] in
                guard let self, self.prefs.sound, !self.closing else { return }
                self.alertSound.notify()
            }
            sessions[profile.id] = session
            routed[client] = session
            session.start()
        } catch let issue as KeychainAccessProblem where issue.canRetryInteractively {
            protectedAccounts.insert(profile.id)
        } catch {
            accountProblems[profile.id] = error.localizedDescription
        }
    }

    private func receive(_ events: [TDObject]) {
        var groups: [Int32: [TDObject]] = [:]
        var order: [Int32] = []
        for event in events {
            let client = Int32(clamping: event.number("@client_id"))
            guard routed[client] != nil else { continue }
            if groups[client] == nil { order.append(client) }
            groups[client, default: []].append(event)
        }
        for client in order {
            guard let session = routed[client], let events = groups[client] else { continue }
            session.consume(events)
            guard session.closed else { continue }
            finishClosed(session)
        }
    }

    private func finishClosed(_ session: TelegramSession) {
        routed.removeValue(forKey: session.client)
        sessions.removeValue(forKey: session.id)
        badges.removeValue(forKey: session.id)
        if removals.remove(session.id) != nil {
            let directory = store.root.appending(path: "Accounts/\(session.id.uuidString)")
            eraseDatabase(at: directory)
        } else if let profile = prefs.profiles.first(where: { $0.id == session.id }), !closing {
            start(profile)
        }
        if routed.isEmpty, let termination {
            self.termination = nil
            termination()
        }
    }

    func add(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let profile = TelegramProfile(id: UUID(), name: name)
        let previous = current?.id
        if change({
            $0.profiles.append(profile)
            $0.selected = profile.id
        }) {
            if let previous { sessions[previous]?.detachChat() }
            start(profile)
        }
    }

    func rename(_ profile: TelegramProfile, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = prefs.profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        change { $0.profiles[index].name = name }
    }

    func select(_ profile: TelegramProfile) {
        guard current?.id != profile.id, prefs.profiles.contains(where: { $0.id == profile.id }) else { return }
        let previous = current?.id
        if change({ $0.selected = profile.id }) {
            if sessions[profile.id] == nil { start(profile) }
            if let previous { sessions[previous]?.detachChat() }
            sessions[profile.id]?.resumeChat()
            sessions[profile.id]?.restoreAfterReclaim()
        }
    }

    func remove(_ profile: TelegramProfile) {
        guard let index = prefs.profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        guard change({
            $0.profiles.remove(at: index)
            if $0.selected == profile.id { $0.selected = $0.profiles.first?.id }
        }) else { return }
        protectedAccounts.remove(profile.id)
        accountProblems.removeValue(forKey: profile.id)
        if let session = sessions[profile.id] {
            removals.insert(profile.id)
            session.request(td("close"))
        } else {
            eraseDatabase(at: store.root.appending(path: "Accounts/\(profile.id.uuidString)"))
        }
        if let current {
            sessions[current.id]?.resumeChat()
            sessions[current.id]?.restoreAfterReclaim()
        }
    }

    private func eraseDatabase(at url: URL) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do { try FileManager.default.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
            catch {
                DispatchQueue.main.async { self?.error = "无法清理此账号的本机数据库。\(error.localizedDescription)" }
            }
        }
    }

    var appearance: TelegramAppearance { prefs.appearance ?? .system }

    func setAppearance(_ mode: TelegramAppearance) {
        if appearance != mode { change { $0.appearance = mode } }
    }

    func toggleSound() {
        if change({ $0.sound.toggle() }), !prefs.sound {
            alertSound.discardPending()
        }
    }

    func previewSound() {
        alertSound.preview()
    }

    func reclaim(force: Bool = false) {
        guard schedule.shouldRun(now: Date.timeIntervalSinceReferenceDate, forced: force) else { return }
        let hasVisibleWindow = NSApp?.windows.contains { $0.isVisible && !$0.isMiniaturized } == true
        let visible = hasVisibleWindow ? current?.id : nil
        freedMessages = sessions.values.reduce(0) { count, session in
            count + session.reclaim(keepVisible: session.id == visible)
        }
        ThumbnailCache.shared.clear()
        cleanup = Date()
        cleanTimer?.schedule(wallDeadline: .now() + MemorySchedule.interval,
                             repeating: .seconds(Int(MemorySchedule.interval)), leeway: .seconds(5))
        DispatchQueue.global(qos: .utility).async {
            _ = malloc_zone_pressure_relief(nil, 0)
        }
    }

    func markVisibleRead() {
        guard telegramPaneVisible else { return }
        if let current {
            sessions[current.id]?.restoreAfterReclaim()
            sessions[current.id]?.markVisibleRead()
        }
    }

    func closeAll(completion: @escaping () -> Void) -> Bool {
        guard !routed.isEmpty else { return false }
        if closing { return true }
        closing = true
        alertSound.discardPending()
        termination = completion
        for session in routed.values { session.request(td("close")) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, let termination = self.termination else { return }
            self.termination = nil
            termination()
        }
        return true
    }

    @discardableResult
    private func change(_ action: (inout TelegramPreferences) -> Void) -> Bool {
        guard readable else {
            error = "当前账号文件无法读取，未保存更改。"
            return false
        }
        var next = prefs
        action(&next)
        do {
            try store.write(next)
            prefs = next
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

@MainActor
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private let images = NSCache<NSURL, NSImage>()
    private let inlineImages = NSCache<NSURL, NSImage>()

    private init() {
        images.totalCostLimit = 18 * 1024 * 1024
        inlineImages.totalCostLimit = 18 * 1024 * 1024
    }

    func image(for url: URL) -> NSImage? {
        if let image = images.object(forKey: url as NSURL) { return image }
        guard let graphics = Self.decode(url, maxSize: 1400) else { return nil }
        let image = NSImage(cgImage: graphics, size: .zero)
        images.setObject(image, forKey: url as NSURL, cost: graphics.bytesPerRow * graphics.height)
        return image
    }

    func inlineImage(for url: URL) async -> NSImage? {
        if let cached = inlineImages.object(forKey: url as NSURL) { return cached }
        let graphics = await Task.detached(priority: .utility) { Self.decode(url, maxSize: 620) }.value
        guard !Task.isCancelled, let graphics else { return nil }
        let image = NSImage(cgImage: graphics, size: .zero)
        inlineImages.setObject(image, forKey: url as NSURL, cost: graphics.bytesPerRow * graphics.height)
        return image
    }

    private nonisolated static func decode(_ url: URL, maxSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize
        ] as CFDictionary)
    }

    func clear() {
        images.removeAllObjects()
        inlineImages.removeAllObjects()
    }
}

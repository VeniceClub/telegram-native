import AppKit
import OSLog
import SwiftUI
import WebKit

enum WorkWebService: String, CaseIterable, Identifiable {
    case zoom = "Zoom"
    case teams = "Teams"
    case lark = "Lark"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .zoom: "video.fill"
        case .teams: "person.2.fill"
        case .lark: "bubble.left.and.bubble.right.fill"
        }
    }

    var home: URL {
        switch self {
        case .zoom: URL(string: "https://app.zoom.us/wc")!
        case .teams: URL(string: "https://teams.microsoft.com/")!
        case .lark: URL(string: "https://www.larksuite.com/messenger/")!
        }
    }

    // These IDs are stable across releases so the three WebKit profiles reopen their own sessions.
    var profileID: UUID {
        switch self {
        case .zoom: UUID(uuidString: "2F8B0793-A62D-48A2-8F9A-FAF45C7EE918")!
        case .teams: UUID(uuidString: "C99ECBDE-86F8-4A27-B658-BEE9C77AD41F")!
        case .lark: UUID(uuidString: "95A7B270-F84A-448B-82AD-93BB07B7B2C0")!
        }
    }

    private var siteDomains: [String] {
        switch self {
        case .zoom: ["zoom.us", "zoom.com", "zoomgov.com"]
        case .teams: ["teams.microsoft.com", "teams.cloud.microsoft", "teams.live.com"]
        case .lark: ["larksuite.com", "larkoffice.com", "larkenterprise.com"]
        }
    }

    func isServicePage(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return siteDomains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    func isKnownSignInPage(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return ["login.microsoftonline.com", "login.microsoft.com", "login.live.com",
                "account.live.com", "accounts.google.com", "appleid.apple.com", "account.apple.com"].contains(host)
    }
}

@MainActor
final class WorkWebSessions: ObservableObject {
    private var sessions: [WorkWebService: WorkWebSession] = [:]
    @Published private(set) var unread: [WorkWebService: WorkWebUnread] = [:]

    func prepare(_ service: WorkWebService) {
        guard sessions[service] == nil else { return }
        let session = WorkWebSession(service: service)
        session.onUnreadChange = { [weak self] value in self?.unread[service] = value }
        sessions[service] = session
    }

    subscript(_ service: WorkWebService) -> WorkWebSession? { sessions[service] }
}

@MainActor
final class WorkWebSession: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    private static let logger = Logger(subsystem: "com.telegramdeck.native", category: "WorkWeb")

    let service: WorkWebService
    let webView: WKWebView
    @Published private(set) var popup: WKWebView?
    @Published private(set) var loading = true
    @Published private(set) var error: String?
    @Published private(set) var downloadError: String?
    @Published private(set) var host: String
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    var onUnreadChange: ((WorkWebUnread?) -> Void)?

    private var statusObservations: [NSKeyValueObservation] = []
    private var popupObservations: [NSKeyValueObservation] = []
    private var downloads: [ObjectIdentifier: WKDownload] = [:]
    private var unreadProbe: Task<Void, Never>?
    private var idleRefresh: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var recovery = WorkWebRecovery()
    private var recoveryNavigation: WKNavigation?
    private var lastIdleRefresh: ContinuousClock.Instant?
    private var mainProcessStopped = false
    private var mayReloadMainRequest = true
    private var unreadGeneration = 0
    private var navigationUnread: WorkWebUnread?
    private var publishedUnread: WorkWebUnread?

    var visibleWebView: WKWebView { popup ?? webView }

    init(service: WorkWebService) {
        self.service = service
        host = service.home.host ?? service.rawValue
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: service.profileID)
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.userContentController.addUserScript(WKUserScript(
            source: WorkWebIdleRefresh.recordInteraction, injectionTime: .atDocumentStart,
            forMainFrameOnly: true, in: .defaultClient))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.customUserAgent = Self.safariWebKitAgent
        attachDelegates(to: webView)
        statusObservations = observe(webView)
        statusObservations.append(webView.observe(\.title, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshUnread() }
        })
        unreadProbe = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(8)) }
                catch { return }
                await self?.probeNavigationUnread()
            }
        }
        idleRefresh = Task { [weak self] in
            var delay = WorkWebIdleRefresh.interval
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) }
                catch { return }
                guard let reloaded = await self?.reloadIfIdle() else { return }
                delay = reloaded ? WorkWebIdleRefresh.interval : WorkWebIdleRefresh.blockedRetry
            }
        }
        goHome()
    }

    deinit {
        unreadProbe?.cancel()
        idleRefresh?.cancel()
        recoveryTask?.cancel()
    }

    // Advertise the installed Safari version for web apps that look for its Version token.
    private static let safariWebKitAgent: String? = {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari"),
              let version = Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        else { return nil }
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version) Safari/605.1.15"
    }()

    private func attachDelegates(to view: WKWebView) {
        view.navigationDelegate = self
        view.uiDelegate = self
    }

    private func observe(_ view: WKWebView) -> [NSKeyValueObservation] {
        [
            view.observe(\.url, options: [.new]) { [weak self] _, _ in self?.scheduleStatusRefresh() },
            view.observe(\.isLoading, options: [.new]) { [weak self] _, _ in self?.scheduleStatusRefresh() },
            view.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in self?.scheduleStatusRefresh() },
            view.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in self?.scheduleStatusRefresh() }
        ]
    }

    private nonisolated func scheduleStatusRefresh() {
        DispatchQueue.main.async { [weak self] in self?.refreshStatus() }
    }

    private func refreshStatus() {
        let view = visibleWebView
        host = view.url?.host ?? service.home.host ?? service.rawValue
        loading = view.isLoading
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
    }

    private func refreshUnread() {
        guard !mainProcessStopped else { return }
        guard let url = webView.url, service.isServicePage(url), !webView.isLoading else {
            publishUnread(nil)
            return
        }
        let fromTitle = webView.title.flatMap { WorkWebUnread.pageTitle($0, serviceName: service.rawValue) }
        publishUnread(navigationUnread ?? fromTitle)
    }

    private func publishUnread(_ value: WorkWebUnread?) {
        let visible = value.flatMap { $0.count > 0 ? $0 : nil }
        guard publishedUnread != visible else { return }
        publishedUnread = visible
        onUnreadChange?(visible)
    }

    private func probeNavigationUnread() async {
        guard !mainProcessStopped, let url = webView.url, service.isServicePage(url), !webView.isLoading else { return }
        let generation = unreadGeneration
        let result = try? await webView.callAsyncJavaScript(WorkWebUnread.navigationLabels,
                                                           arguments: [:], in: nil, contentWorld: .defaultClient)
        guard !Task.isCancelled, generation == unreadGeneration, webView.url == url, !webView.isLoading else { return }
        navigationUnread = WorkWebUnread.total(from: result as? [String] ?? [])
        refreshUnread()
    }

    private func clearUnread() {
        unreadGeneration += 1
        navigationUnread = nil
        publishUnread(nil)
    }

    private func reloadIfIdle() async -> Bool {
        guard let url = webView.url, service.isServicePage(url), !service.isKnownSignInPage(url),
              WorkWebIdleRefresh.canReload(url), canCheckIdlePage
        else { return false }
        let generation = unreadGeneration
        let playback = await webView.requestMediaPlaybackState()
        guard playback != .playing else { return false }
        let idle = try? await webView.callAsyncJavaScript(WorkWebIdleRefresh.canReloadDocument,
                                                         arguments: [:], in: nil, contentWorld: .defaultClient)
        guard !Task.isCancelled, idle as? Bool == true, url == webView.url,
              generation == unreadGeneration, canCheckIdlePage
        else { return false }
        guard webView.reload() != nil else { return false }
        lastIdleRefresh = .now
        Self.logger.notice("idle_refresh service=\(self.service.rawValue, privacy: .public)")
        return true
    }

    private var canCheckIdlePage: Bool {
        !mainProcessStopped && popup == nil && downloads.isEmpty && mayReloadMainRequest && !webView.isLoading
            && webView.cameraCaptureState == .none && webView.microphoneCaptureState == .none
    }

    func goHome() {
        closePopup()
        cancelProcessRecovery()
        recovery = WorkWebRecovery()
        error = nil
        webView.load(URLRequest(url: service.home))
    }

    func reload() {
        let view = visibleWebView
        error = nil
        if view === webView {
            recovery = WorkWebRecovery()
            if mainProcessStopped {
                restartMainPage()
                return
            }
            if view.url == nil {
                goHome()
                return
            }
        }
        view.reload()
    }

    func goBack() { visibleWebView.goBack() }
    func goForward() { visibleWebView.goForward() }

    func openInBrowser() {
        let current = visibleWebView.url
        let url = current.flatMap { service.isServicePage($0) ? $0 : nil } ?? service.home
        NSWorkspace.shared.open(url)
    }

    func closePopup() {
        guard let child = popup else { return }
        popupObservations = []
        child.navigationDelegate = nil
        child.uiDelegate = nil
        child.stopLoading()
        popup = nil
        error = nil
        refreshStatus()
        scheduleProcessRecovery()
    }

    func clearDownloadError() { downloadError = nil }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        let scheme = url.scheme?.lowercased()
        let topLevel = action.targetFrame?.isMainFrame ?? true
        let userLink = action.navigationType == .linkActivated
        if action.shouldPerformDownload && (scheme == "https" || scheme == "blob") {
            decisionHandler(.download)
        } else if !topLevel && ["https", "about", "blob", "data"].contains(scheme ?? "") {
            decisionHandler(.allow)
        } else if scheme == "about" && url.absoluteString == "about:blank" {
            decisionHandler(.allow)
        } else if scheme == "https" && (service.isServicePage(url) || service.isKnownSignInPage(url)
                                        || !userLink || url.host == action.sourceFrame.request.url?.host) {
            if webView === self.webView && action.targetFrame?.isMainFrame == true {
                mayReloadMainRequest = action.request.httpMethod == "GET"
            }
            // An organization may redirect to its own identity provider after a form submission.
            decisionHandler(.allow)
        } else {
            if userLink { openExternalLink(url) }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = action.request.url, action.targetFrame == nil else { return nil }
        let trustedOrigin = action.sourceFrame.request.url.map {
            service.isServicePage($0) || service.isKnownSignInPage($0)
        } ?? false
        let sitePopup = service.isServicePage(url) || service.isKnownSignInPage(url)
        let loginPopup = trustedOrigin && (url.absoluteString == "about:blank"
                                          || (url.scheme == "https" && action.navigationType != .linkActivated))
        guard sitePopup || loginPopup else {
            if action.navigationType == .linkActivated { openExternalLink(url) }
            return nil
        }
        guard popup == nil else {
            if sitePopup { webView.load(action.request) }
            return nil
        }
        // Use WebKit's supplied configuration so the login page can communicate with its opener.
        let child = WKWebView(frame: .zero, configuration: configuration)
        child.customUserAgent = webView.customUserAgent
        attachDelegates(to: child)
        popupObservations = observe(child)
        popup = child
        error = nil
        refreshStatus()
        return child
    }

    private func openExternalLink(_ url: URL) {
        if ["https", "http", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        }
    }

    func webViewDidClose(_ window: WKWebView) {
        if window === popup { closePopup() }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        guard webView === visibleWebView, webView.window?.isKeyWindow == true,
              origin.protocol == "https", let url = frame.request.url, service.isServicePage(url)
        else { decisionHandler(.deny); return }
        decisionHandler(.prompt)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === visibleWebView { error = nil }
        if webView === self.webView {
            cancelProcessRecovery()
            clearUnread()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === self.webView {
            recovery.pageDidLoad(at: .now)
            if let navigation, navigation === recoveryNavigation {
                recoveryNavigation = nil
                Self.logger.notice("recovery_finished service=\(self.service.rawValue, privacy: .public)")
            }
            refreshUnread()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error, for: webView, navigation: navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error, for: webView, navigation: navigation)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else {
            if webView === popup { error = "弹出的网页进程已停止。请重试。" }
            return
        }
        guard !mainProcessStopped else { return }
        mainProcessStopped = true
        let now = ContinuousClock.now
        recovery.processDidStop(at: now)
        recoveryNavigation = nil
        let elapsed = lastIdleRefresh.map { String((now - $0).components.seconds) } ?? "none"
        Self.logger.notice("process_stopped service=\(self.service.rawValue, privacy: .public) seconds_since_idle_refresh=\(elapsed, privacy: .public)")
        clearUnread()
        scheduleProcessRecovery()
    }

    private func scheduleProcessRecovery() {
        guard mainProcessStopped, popup == nil, recoveryTask == nil else { return }
        guard let delay = recovery.nextDelay else {
            Self.logger.notice("recovery_exhausted service=\(self.service.rawValue, privacy: .public)")
            error = "网页未能自动恢复。请重试，或在浏览器中打开。"
            return
        }
        error = "网页进程已停止，正在自动恢复。"
        recoveryTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            guard let self else { return }
            recoveryTask = nil
            guard mainProcessStopped, popup == nil else { return }
            recovery.didRetry()
            restartMainPage()
        }
    }

    private func cancelProcessRecovery() {
        recoveryTask?.cancel()
        recoveryTask = nil
        mainProcessStopped = false
    }

    private func restartMainPage() {
        cancelProcessRecovery()
        error = nil
        // Start a GET so recovery cannot replay a form or resume a sign-in callback.
        let current = webView.url ?? webView.backForwardList.currentItem?.url
        let target = current.flatMap { url in
            mayReloadMainRequest && service.isServicePage(url) && WorkWebIdleRefresh.canReload(url) ? url : nil
        } ?? service.home
        Self.logger.notice("recovery_started service=\(self.service.rawValue, privacy: .public)")
        recoveryNavigation = webView.load(URLRequest(url: target))
        if recoveryNavigation == nil {
            webViewWebContentProcessDidTerminate(webView)
        }
    }

    private func report(_ failure: Error, for view: WKWebView, navigation: WKNavigation?) {
        let nsError = failure as NSError
        if nsError.domain == WKError.errorDomain && nsError.code == WKError.Code.webContentProcessTerminated.rawValue {
            webViewWebContentProcessDidTerminate(view)
            return
        }
        let interrupted = (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
            || (nsError.domain == "WebKitErrorDomain" && nsError.code == 102)
        if let navigation, navigation === recoveryNavigation {
            recoveryNavigation = nil
            if !interrupted {
                Self.logger.notice("recovery_failed service=\(self.service.rawValue, privacy: .public)")
                mainProcessStopped = true
                scheduleProcessRecovery()
            }
            return
        }
        guard !interrupted, view === visibleWebView, view !== webView || !mainProcessStopped else { return }
        error = "网页载入失败。请重试，或在浏览器中打开。"
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        track(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        track(download)
    }

    private func track(_ download: WKDownload) {
        downloads[ObjectIdentifier(download)] = download
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] result in
            if result != .OK { self?.downloads.removeValue(forKey: ObjectIdentifier(download)) }
            completionHandler(result == .OK ? panel.url : nil)
        }
        if let window = visibleWebView.window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        downloads.removeValue(forKey: ObjectIdentifier(download))
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard downloads.removeValue(forKey: ObjectIdentifier(download)) != nil,
              (error as NSError).code != NSURLErrorCancelled else { return }
        downloadError = "下载失败。请在网页中重试。"
    }
}

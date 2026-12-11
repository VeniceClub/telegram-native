import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers

private typealias ViewState<Value> = SwiftUI.State<Value>

@MainActor
final class TelegramAppDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: TelegramWorkspace?

    func applicationDidBecomeActive(_ notification: Notification) {
        workspace?.markVisibleRead()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard workspace?.closeAll(completion: { sender.reply(toApplicationShouldTerminate: true) }) == true
        else { return .terminateNow }
        return .terminateLater
    }
}

@main
struct TelegramNativeApp: App {
    @StateObject private var workspace = TelegramWorkspace()
    @ViewState private var service: WorkWebService?
    @NSApplicationDelegateAdaptor(TelegramAppDelegate.self) private var delegate

    var body: some Scene {
        Window("Telegram Native", id: "main") {
            NativeWindow(workspace: workspace, service: $service)
                .frame(minWidth: 900, minHeight: 560)
                .task {
                    delegate.workspace = workspace
                    workspace.start()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                    workspace.markVisibleRead()
                }
        }
        .defaultSize(width: 1210, height: 750)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandMenu("账号") {
                ForEach(Array(workspace.prefs.profiles.prefix(9).enumerated()), id: \.element.id) { index, profile in
                    Button(profile.name) {
                        service = nil
                        workspace.telegramPaneVisible = true
                        workspace.select(profile)
                        workspace.markVisibleRead()
                    }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                }
                Divider()
                Button("立即回收内存") { workspace.reclaim(force: true) }
            }
        }
    }
}

private func palette(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                       green: CGFloat((hex >> 8) & 255) / 255,
                       blue: CGFloat(hex & 255) / 255, alpha: 1)
    })
}

private let navy = palette(0x172E40, 0xE7EEF6)
private let sidePanel = palette(0xF2F7FA, 0x172330)
private let surface = palette(0xFFFFFF, 0x202D3C)
private let emptyCanvas = palette(0xFAFCFF, 0x141F2A)
private let chatCanvas = palette(0xF5FAFC, 0x101923)
private let subtle = palette(0x566B7B, 0xAABBCD)
private let borderColor = palette(0xD9E5EB, 0x34495E)
private let brand = palette(0x1C5EAD, 0x84BAFF)
private let primaryFill = palette(0x1C5EAD, 0x3477CA)
private let logoFill = palette(0x6944C8, 0x7C57D8)
private let selectedFill = palette(0xE0EFFC, 0x253D57)
private let unreadColor = palette(0xB82B40, 0xF18695)
private let unreadFill = palette(0xB82B40, 0xB4485B)

private struct NativeWindow: View {
    @ObservedObject var workspace: TelegramWorkspace
    @Binding var service: WorkWebService?
    @StateObject private var webSessions = WorkWebSessions()
    @ViewState private var sheet: Panel?
    @ViewState private var deleting: TelegramProfile?

    private enum Panel: Identifiable {
        case add, api, rename(TelegramProfile)

        var id: String {
            switch self {
            case .add: "add"
            case .api: "api"
            case .rename(let profile): profile.id.uuidString
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 239)
                .background(sidePanel)
            Rectangle().fill(borderColor).frame(width: 1)
            ZStack {
                detail
                    .opacity(service == nil ? 1 : 0)
                    .accessibilityHidden(service != nil)
                    .allowsHitTesting(service == nil)
                    .disabled(service != nil)
                if let service, let session = webSessions[service] {
                    WorkWebPane(session: session)
                        .id(service)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(navy)
        .background(surface)
        .preferredColorScheme(workspace.appearance == .system ? nil :
                              (workspace.appearance == .dark ? .dark : .light))
        .ignoresSafeArea(.container, edges: .top)
        .sheet(item: $sheet) { panel in
            switch panel {
            case .add:
                NameEditor(title: "添加 Telegram 账号", name: "账号 \(workspace.prefs.profiles.count + 1)") {
                    workspace.add($0)
                }
            case .rename(let profile):
                NameEditor(title: "重命名卡片", name: profile.name) { workspace.rename(profile, to: $0) }
            case .api:
                APIEditor(workspace: workspace)
            }
        }
        .alert("移除卡片与本机数据？", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { profile in
            Button("移除", role: .destructive) {
                workspace.remove(profile)
                deleting = nil
            }
            Button("取消", role: .cancel) {}
        } message: { profile in
            Text("将删除「\(profile.name)」的本机聊天缓存与登录数据。Telegram 云端消息仍保留。")
        }
        .alert("Telegram Native", isPresented: Binding(
            get: { workspace.error != nil },
            set: { if !$0 { workspace.error = nil } }
        )) {
            Button("好", role: .cancel) { workspace.error = nil }
        } message: {
            Text(workspace.error ?? "")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "paperplane.fill")
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(logoFill, in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                Text("Telegram Native")
                    .font(.system(size: 17, weight: .bold))
            }
            .padding(.horizontal, 17)
            .padding(.top, 43)
            .padding(.bottom, 27)

            HStack {
                Text("Telegram 账号").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(workspace.prefs.profiles.count.formatted()).monospacedDigit()
            }
            .foregroundStyle(subtle)
            .font(.system(size: 12))
            .padding(.horizontal, 17)
            .padding(.bottom, 10)

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(workspace.prefs.profiles) { profile in accountCard(profile) }
                    Text("网页服务")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(subtle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 3)
                        .padding(.top, 9)
                    ForEach([WorkWebService.lark, .teams, .zoom]) { item in workServiceCard(item) }
                }
                .padding(.horizontal, 14)
            }

            Button { sheet = .add } label: {
                Label("添加账号", systemImage: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 37)
                    .contentShape(Rectangle())
                    .foregroundStyle(.white)
                    .background(primaryFill, in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("n", modifiers: .command)
            .padding(.horizontal, 14)
            .padding(.top, 12)

            HStack {
                Menu {
                    if workspace.usesBundledAPI {
                        Text("已预置 Telegram API")
                    } else {
                        Button("Telegram API 设置…") { sheet = .api }
                    }
                    Menu("外观") {
                        ForEach(TelegramAppearance.allCases) { appearance in
                            Button { workspace.setAppearance(appearance) } label: {
                                if workspace.appearance == appearance {
                                    Label(appearance.title, systemImage: "checkmark")
                                } else { Text(appearance.title) }
                            }
                        }
                    }
                    Button(workspace.prefs.sound ? "关闭提示音" : "打开提示音") { workspace.toggleSound() }
                    Button("试听提示音") { workspace.previewSound() }
                    Divider()
                    Button("立即回收内存") { workspace.reclaim(force: true) }
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer()
                if let cleanup = workspace.cleanup {
                    Text("已清理 \(cleanup.formatted(date: .omitted, time: .shortened))")
                        .help("最近一次回收了 \(workspace.freedMessages) 条内存缓存")
                } else {
                    Text("每小时回收")
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(subtle)
            .padding(.horizontal, 15)
            .padding(.vertical, 13)
        }
    }

    private func workServiceCard(_ item: WorkWebService) -> some View {
        let selected = service == item
        let unread = webSessions.unread[item]
        return Button {
            if selected {
                service = nil
                workspace.telegramPaneVisible = true
                workspace.markVisibleRead()
            } else {
                webSessions.prepare(item)
                service = item
                workspace.telegramPaneVisible = false
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: item.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 29, height: 29)
                    .background(primaryFill, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.rawValue).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    if selected { Text("当前服务").font(.system(size: 10)).foregroundStyle(brand) }
                }
                Spacer(minLength: 0)
                if let unread {
                    sidebarUnreadBadge(unread.label)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, minHeight: 51)
            .background(selected ? selectedFill : surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? brand.opacity(0.48) : borderColor)
                .allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.rawValue)
        .accessibilityValue(unread?.accessibilityLabel ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sidebarUnreadBadge(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 9, weight: .bold).monospacedDigit())
            .padding(.horizontal, 5)
            .frame(minWidth: 17, minHeight: 17)
            .foregroundStyle(.white)
            .background(unreadFill, in: Capsule())
    }

    private func accountCard(_ profile: TelegramProfile) -> some View {
        let selected = service == nil && workspace.current?.id == profile.id
        let unread = workspace.badges[profile.id, default: TelegramUnreadCounts()]
        return HStack(spacing: 3) {
            Button {
                service = nil
                workspace.telegramPaneVisible = true
                workspace.select(profile)
                workspace.markVisibleRead()
            } label: {
                HStack(spacing: 8) {
                    Text(profile.name.prefix(1).uppercased())
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 29, height: 29)
                        .background(primaryFill, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(profile.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        if selected { Text("当前账号").font(.system(size: 10)).foregroundStyle(brand) }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 8)
                .frame(height: 51)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if unread.main > 0 || unread.archive > 0 {
                VStack(alignment: .trailing, spacing: 3) {
                    ForEach([ChatList.main, .archive]) { list in
                        let count = unread[list]
                        if count > 0 {
                            let label = count > 999 ? "999+" : count.formatted()
                            sidebarUnreadBadge("\(list.label) \(label)")
                                .accessibilityLabel("\(list.label) \(count) 条未读消息")
                        }
                    }
                }
                .fixedSize()
            }
            Menu {
                Button("重命名…") { sheet = .rename(profile) }
                if workspace.sessions[profile.id]?.ready == true {
                    Button("退出 Telegram 登录", role: .destructive) {
                        workspace.sessions[profile.id]?.logOut()
                    }
                }
                Button("移除卡片…", role: .destructive) { deleting = profile }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 22, height: 31)
                    .foregroundStyle(subtle)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("账号菜单")
            .padding(.trailing, 5)
        }
        .background(selected ? selectedFill : surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? brand.opacity(0.48) : borderColor)
            .allowsHitTesting(false))
    }

    @ViewBuilder
    private var detail: some View {
        if let problem = workspace.loadProblem {
            center("无法加载 TDLib", subtitle: problem, symbol: "exclamationmark.triangle",
                   action: "重新检测") { workspace.loadLibrary() }
        } else if workspace.current == nil {
            center("添加 Telegram 账号", subtitle: "每张卡片对应独立登录。点击左侧卡片即可切换聊天。",
                   symbol: "rectangle.stack", action: "添加第一个账号") { sheet = .add }
        } else if workspace.apiNeedsAuthorization {
            center("需要读取 Telegram 设置", subtitle: "点下方按钮后，由 macOS 请求访问原来保存的设置。",
                   symbol: "lock", action: "授权读取") { workspace.authorizeCurrent() }
        } else if workspace.api == nil && workspace.usesBundledAPI {
            center("Telegram API 配置无法读取", subtitle: "请重新解压这份专用安装包。",
                   symbol: "exclamationmark.triangle", action: "关闭应用") { NSApp.terminate(nil) }
        } else if workspace.api == nil {
            center("连接 Telegram", subtitle: "首次使用需要设置自己的 Telegram API ID 和 API Hash。",
                   symbol: "key", action: "设置 Telegram API") { sheet = .api }
        } else if let profile = workspace.current, let session = workspace.sessions[profile.id] {
            TelegramPane(session: session, profileName: profile.name).id(profile.id)
        } else if let profile = workspace.current, workspace.protectedAccounts.contains(profile.id) {
            center("需要授权读取「\(profile.name)」", subtitle: "此账号的数据库密钥保存在 macOS 钥匙串。点击后可在系统弹窗中授权。",
                   symbol: "lock", action: "授权读取本机数据") { workspace.authorizeCurrent() }
        } else if let profile = workspace.current, let issue = workspace.accountProblems[profile.id] {
            center("账号暂时无法打开", subtitle: issue,
                   symbol: "exclamationmark.triangle", action: "重试") { workspace.start(profile) }
        } else {
            ProgressView().accessibilityLabel("正在启动账号")
        }
    }

    private func center(_ title: String, subtitle: String, symbol: String, action: String,
                        perform: @escaping () -> Void) -> some View {
        VStack(spacing: 15) {
            Image(systemName: symbol)
                .font(.system(size: 29, weight: .medium))
                .foregroundStyle(brand)
                .frame(width: 70, height: 70)
                .background(selectedFill, in: RoundedRectangle(cornerRadius: 18))
                .accessibilityHidden(true)
            Text(title).font(.system(size: 27, weight: .semibold))
            Text(subtitle).font(.system(size: 13)).foregroundStyle(subtle)
                .multilineTextAlignment(.center)
            Button(action, action: perform)
                .buttonStyle(.borderedProminent)
                .tint(primaryFill)
        }
        .padding(25)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(emptyCanvas)
    }
}

private struct NameEditor: View {
    let title: String
    @ViewState var name: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    init(title: String, name: String, save: @escaping (String) -> Void) {
        self.title = title
        _name = ViewState(initialValue: name)
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(title).font(.system(size: 19, weight: .semibold))
            TextField("卡片名称", text: $name).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save(name); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 350)
    }
}

private struct APIEditor: View {
    @ObservedObject var workspace: TelegramWorkspace
    @Environment(\.dismiss) private var dismiss
    @ViewState private var id = ""
    @ViewState private var hash = ""

    private var api: APISettings? { APISettings(id: id, hash: hash) }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Telegram API 设置").font(.system(size: 19, weight: .semibold))
            Text("在 Telegram 官方开发者页面的 API development tools 中创建或查看自己的 API 凭据。应用将它们保存在 macOS 钥匙串。")
                .foregroundStyle(subtle)
                .fixedSize(horizontal: false, vertical: true)
            Link("打开 Telegram 开发者页面", destination: URL(string: "https://my.telegram.org/apps")!)
            TextField("API ID", text: $id).textFieldStyle(.roundedBorder)
            SecureField("API Hash", text: $hash).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并连接") {
                    if let api, workspace.configure(api) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(api == nil)
            }
        }
        .padding(23)
        .frame(width: 418)
        .onAppear { if let api = workspace.api { id = String(api.id); hash = api.hash } }
    }
}

private struct TelegramPane: View {
    @ObservedObject var session: TelegramSession
    let profileName: String

    var body: some View {
        if session.ready {
            ReadyPane(session: session, profileName: profileName)
        } else {
            LoginPane(session: session, profileName: profileName)
        }
    }
}

private struct LoginPane: View {
    @ObservedObject var session: TelegramSession
    let profileName: String
    @ViewState private var input = ""

    private var fieldName: String {
        switch session.authorization {
        case "authorizationStateWaitPhoneNumber": "国际格式手机号"
        case "authorizationStateWaitCode": "Telegram 验证码"
        case "authorizationStateWaitPassword": "两步验证密码"
        case "authorizationStateWaitEmailAddress": "电子邮箱"
        case "authorizationStateWaitEmailCode": "邮箱验证码"
        default: ""
        }
    }

    private var submit: TDObject? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        switch session.authorization {
        case "authorizationStateWaitPhoneNumber": return td("setAuthenticationPhoneNumber", ["phone_number": value])
        case "authorizationStateWaitCode": return td("checkAuthenticationCode", ["code": value])
        case "authorizationStateWaitPassword": return td("checkAuthenticationPassword", ["password": input])
        case "authorizationStateWaitEmailAddress": return td("setAuthenticationEmailAddress", ["email_address": value])
        case "authorizationStateWaitEmailCode":
            return td("checkAuthenticationEmailCode", ["code": td("emailAddressAuthenticationCode", ["code": value])])
        default: return nil
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "paperplane.circle.fill")
                .font(.system(size: 59))
                .foregroundStyle(brand)
                .accessibilityHidden(true)
            Text("登录 \(profileName)")
                .font(.system(size: 26, weight: .semibold))
            if let error = session.error {
                Text(error).foregroundStyle(unreadColor).multilineTextAlignment(.center)
                    .frame(maxWidth: 390)
            }
            if !session.qrLink.isEmpty, let qr = makeQR(session.qrLink) {
                Image(nsImage: qr).interpolation(.none).resizable().frame(width: 170, height: 170)
                    .padding(9).background(.white, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(borderColor))
                    .accessibilityLabel("Telegram 登录二维码")
                Text("在手机 Telegram 中打开 设置 → 设备 → 添加设备，扫描此二维码。")
                    .font(.system(size: 12)).foregroundStyle(subtle)
                    .multilineTextAlignment(.center)
            } else if !fieldName.isEmpty {
                if session.authorization == "authorizationStateWaitPassword" {
                    SecureField(fieldName, text: $input).textFieldStyle(.roundedBorder).frame(width: 265)
                } else {
                    TextField(fieldName, text: $input).textFieldStyle(.roundedBorder).frame(width: 265)
                }
                Button("继续") {
                    if let submit {
                        session.authenticate(submit)
                        if session.authorization != "authorizationStateWaitPhoneNumber" { input = "" }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(submit == nil)
                if session.authorization == "authorizationStateWaitPhoneNumber" {
                    Button("使用手机扫码登录") { session.authenticateQR() }
                        .buttonStyle(.link)
                }
            } else if ["authorizationStateWaitRegistration", "authorizationStateWaitPremiumPurchase"].contains(session.authorization) {
                Text("请先在官方 Telegram 应用完成账号开通，然后使用扫码登录。")
                    .font(.system(size: 13)).foregroundStyle(subtle)
                Button("改用扫码登录") { session.authenticateQR() }
            } else if session.error == nil {
                ProgressView()
                Text(session.connection).font(.system(size: 12)).foregroundStyle(subtle)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(emptyCanvas)
        .onChange(of: session.authorization) { _, _ in input = "" }
    }

    private func makeQR(_ link: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
}

private struct ReadyPane: View {
    @ObservedObject var session: TelegramSession
    let profileName: String

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "paperplane.fill").foregroundStyle(brand)
                Text(profileName).font(.system(size: 15, weight: .semibold))
                if !session.accountName.isEmpty {
                    Text(session.accountName).font(.system(size: 12)).foregroundStyle(subtle)
                }
                Spacer()
                Text(session.connection).font(.system(size: 11)).foregroundStyle(subtle)
            }
            .padding(.horizontal, 18)
            .padding(.top, 24)
            .frame(height: 68)
            .background(sidePanel)
            Rectangle().fill(borderColor).frame(height: 1)

            HStack(spacing: 0) {
                chatList.frame(width: 269)
                Rectangle().fill(borderColor).frame(width: 1)
                if let chat = session.selectedRow {
                    Conversation(session: session, chat: chat).id(chat.id)
                } else {
                    VStack(spacing: 11) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: 33, weight: .medium))
                            .foregroundStyle(brand)
                            .accessibilityHidden(true)
                        Text("选一个会话开始聊天")
                            .font(.system(size: 19, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(emptyCanvas)
                }
            }
        }
        .alert("Telegram", isPresented: Binding(
            get: { session.error != nil },
            set: { if !$0 { session.clearError() } }
        )) {
            Button("好", role: .cancel) { session.clearError() }
        } message: {
            Text(session.error ?? "")
        }
        .sheet(isPresented: Binding(
            get: { session.imageURL != nil },
            set: { if !$0 { session.closeImage() } }
        )) {
            VStack(alignment: .trailing, spacing: 10) {
                Button("关闭") { session.closeImage() }.keyboardShortcut(.cancelAction)
                if let url = session.imageURL, let image = ThumbnailCache.shared.image(for: url) {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(maxWidth: 710, maxHeight: 540)
                } else {
                    Text("无法预览照片。")
                }
            }
            .padding(19)
        }
    }

    private var chatList: some View {
        VStack(spacing: 0) {
            TextField("搜索会话", text: Binding(get: { session.search }, set: session.updateSearch))
                .textFieldStyle(.roundedBorder)
                .onSubmit { session.searchServer() }
                .padding(.horizontal, 11)
                .padding(.top, 12)

            HStack {
                if session.search.isEmpty {
                    Menu {
                        ForEach([ChatList.main, .archive] + session.folders) { list in
                            let count = session.unread[list]
                            Button(count > 0 ? "\(list.label)（\(count.formatted())）" : list.label) {
                                session.selectList(list)
                            }
                        }
                    } label: {
                        Label(session.list.label, systemImage: "tray")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                } else {
                    Button("搜索 Telegram") { session.searchServer() }
                        .buttonStyle(.link)
                }
                Spacer()
                if session.loadingChats { ProgressView().controlSize(.small) }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(session.rows) { row in rowButton(row) }
                    if session.canLoadMoreChats {
                        Button("加载更多会话") { session.loadChats() }
                            .buttonStyle(.link)
                            .disabled(session.loadingChats)
                            .padding(.vertical, 9)
                    }
                    if session.rows.isEmpty && !session.loadingChats {
                        Text(session.search.isEmpty ? "暂无会话" : "暂无匹配的会话")
                            .font(.system(size: 12)).foregroundStyle(subtle)
                            .padding(14)
                    }
                }
                .padding(.horizontal, 6)
            }
        }
        .background(surface)
    }

    private func rowButton(_ row: ChatRow) -> some View {
        let selected = row.id == session.selected
        return Button { session.open(row.id) } label: {
            HStack(spacing: 8) {
                Text(row.title.prefix(1).uppercased())
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(selectedFill, in: Circle())
                    .foregroundStyle(brand)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title.isEmpty ? "Telegram 会话" : row.title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Text(row.preview.isEmpty ? " " : row.preview)
                        .font(.system(size: 11)).foregroundStyle(subtle).lineLimit(1)
                }
                Spacer(minLength: 1)
                VStack(alignment: .trailing, spacing: 5) {
                    if let date = row.date {
                        Text(date.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 9)).foregroundStyle(subtle)
                    }
                    if row.unread > 0 || row.manualUnread {
                        Text(row.unread > 0 ? String(min(row.unread, 999)) : "•")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(primaryFill, in: Capsule())
                    } else if row.pinned.contains(session.list.id) {
                        Image(systemName: "pin.fill").font(.system(size: 8)).foregroundStyle(subtle)
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 54)
            .contentShape(Rectangle())
            .background(selected ? selectedFill : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct Conversation: View {
    @ObservedObject var session: TelegramSession
    let chat: ChatRow
    @ViewState private var reply: ChatMessage?
    @ViewState private var edit: ChatMessage?
    @ViewState private var editDraft = MentionDraft()
    @ViewState private var selection: NSRange?
    @ViewState private var desiredCaret: ComposerCaret?
    @ViewState private var dismissedMention: MentionQuery?
    @ViewState private var matchesQuery: MentionQuery?
    @ViewState private var mentionCandidates: [MentionCandidate] = []
    @ViewState private var selectedCandidate = 0
    @ViewState private var showingFiles = false
    @ViewState private var asPhoto = false
    @ViewState private var messagePanel: MessagePanel?

    private enum MessagePanel: Identifiable {
        case forward(ChatMessage), delete(DeletionOptions)

        var id: String {
            switch self {
            case .forward(let message): "forward-\(message.id)"
            case .delete(let options): "delete-\(options.id)"
            }
        }
    }

    private let end = "latest-message"

    private var composition: MentionDraft { edit == nil ? session.draftState : editDraft }

    private var draft: Binding<String> {
        Binding(get: { composition.text }, set: { value in
            var next = composition
            next.setText(value)
            setComposition(next)
        })
    }

    private var rawMention: MentionQuery? {
        guard chat.supportsMentions, let selection, selection.length == 0 else { return nil }
        return composition.query(at: selection.location)
    }

    private var mentionQuery: MentionQuery? {
        guard let current = rawMention, current != dismissedMention else { return nil }
        return current
    }

    private var suggestions: [MentionCandidate] {
        matchesQuery == mentionQuery && mentionQuery != nil ? mentionCandidates : []
    }

    private func setComposition(_ value: MentionDraft) {
        if edit == nil { session.setDraft(value) }
        else { editDraft = value }
    }

    private func chooseMention(_ candidate: MentionCandidate) {
        guard let query = mentionQuery, suggestions.contains(candidate) else { return }
        var next = composition
        guard let caret = next.replace(query, with: candidate) else { return }
        setComposition(next)
        selection = NSRange(location: caret, length: 0)
        desiredCaret = ComposerCaret(location: caret)
        mentionCandidates = []
        matchesQuery = nil
    }

    private func handleMentionKey(_ key: UInt16) -> Bool {
        guard let query = mentionQuery else { return false }
        if key == 53 {
            dismissedMention = query
            return true
        }
        guard !suggestions.isEmpty else { return false }
        switch key {
        case 125: selectedCandidate = (selectedCandidate + 1) % suggestions.count
        case 126: selectedCandidate = (selectedCandidate + suggestions.count - 1) % suggestions.count
        case 36, 76: chooseMention(suggestions[min(selectedCandidate, suggestions.count - 1)])
        default: return false
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(chat.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Spacer()
                if session.attachmentBusy {
                    ProgressView().controlSize(.small).accessibilityLabel("正在下载附件")
                }
            }
            .padding(.horizontal, 17)
            .frame(height: 47)
            Rectangle().fill(borderColor).frame(height: 1)

            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if session.canLoadEarlier {
                            Button("加载更早的聊天记录") { session.loadEarlier() }
                                .buttonStyle(.link)
                                .disabled(session.loadingHistory)
                                .padding(.vertical, 6)
                        }
                        ForEach(session.messages) { message in bubble(message) }
                        if session.messages.isEmpty && !session.loadingHistory {
                            Text("暂时没有消息").font(.system(size: 13)).foregroundStyle(subtle)
                        }
                        if let sponsor = session.sponsored {
                            sponsored(sponsor)
                        }
                        Color.clear.frame(height: 1).id(end)
                    }
                    .padding(13)
                }
                .onChange(of: session.messages.last?.id, initial: true) { _, _ in
                    scroll.scrollTo(end, anchor: .bottom)
                }
                .defaultScrollAnchor(.bottom)
            }
            .background(chatCanvas)

            Rectangle().fill(borderColor).frame(height: 1)
            if chat.canSend {
                composer
            } else {
                Text("此会话为只读").font(.system(size: 12)).foregroundStyle(subtle)
                    .padding(14)
            }
        }
        .sheet(item: $messagePanel) { panel in
            switch panel {
            case .forward(let message):
                forwardingSheet(message)
            case .delete(let options):
                deletionSheet(options)
            }
        }
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: asPhoto ? [.image] : [.item]) { result in
            guard case .success(let url) = result else { return }
            if asPhoto { session.sendPhoto(url, reply: reply?.id) }
            else { session.sendFile(url, reply: reply?.id) }
        }
    }

    private func forwardingSheet(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("转发到").font(.title2.weight(.semibold))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(session.forwardTargets) { target in
                        Button {
                            session.forward(message, to: target.id)
                            messagePanel = nil
                        } label: {
                            Text(target.title)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(9)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
            }
            Button("取消", role: .cancel) { messagePanel = nil }.keyboardShortcut(.cancelAction)
        }
        .padding(20)
        .frame(width: 350, height: 378)
    }

    private func deletionSheet(_ options: DeletionOptions) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Label("删除这条消息？", systemImage: "trash").font(.system(size: 18, weight: .semibold))
            Text(options.message.body.text)
                .lineLimit(3)
                .foregroundStyle(subtle)
            if options.forEveryone && !options.onlyForSelf {
                Text("这条消息只能为所有人删除。")
                    .foregroundStyle(subtle)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { messagePanel = nil }.keyboardShortcut(.cancelAction)
                if options.onlyForSelf {
                    Button("仅为我删除", role: .destructive) { delete(options, forEveryone: false) }
                }
                if options.forEveryone {
                    Button("为所有人删除", role: .destructive) { delete(options, forEveryone: true) }
                }
            }
        }
        .padding(23)
        .frame(width: 405)
    }

    private func delete(_ options: DeletionOptions, forEveryone: Bool) {
        messagePanel = nil
        session.delete(options.message, forEveryone: forEveryone)
    }

    private var canSubmit: Bool {
        !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (edit == nil && !session.pastedPhotos.isEmpty)
    }

    private func submit() {
        guard canSubmit else { return }
        if let edit {
            session.sendText(editDraft.text, edit: edit.id, editedDraft: editDraft)
            self.edit = nil
            editDraft = MentionDraft()
        } else if !session.pastedPhotos.isEmpty {
            session.sendPastedPhotos(caption: session.draft, reply: reply?.id)
            reply = nil
        } else {
            session.sendText(session.draft, reply: reply?.id)
            reply = nil
        }
    }

    private var photosToSend: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 9) {
                ForEach(session.pastedPhotos) { photo in
                    ZStack(alignment: .topTrailing) {
                        if let image = ThumbnailCache.shared.image(for: photo.url) {
                            Image(nsImage: image)
                                .resizable().scaledToFill()
                                .frame(width: 61, height: 54)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .accessibilityLabel("准备发送的图片")
                        }
                        Button { session.removePastedPhoto(photo) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white, .black.opacity(0.68))
                                .accessibilityLabel("移除待发送图片")
                        }
                        .buttonStyle(.plain)
                        .padding(2)
                    }
                }
            }
        }
        .frame(height: 56)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let target = edit ?? reply {
                HStack {
                    Text((edit == nil ? "回复 · " : "编辑 · ") + target.body.text).lineLimit(1)
                    Spacer()
                    Button { edit = nil; reply = nil; editDraft = MentionDraft() } label: {
                        Image(systemName: "xmark").accessibilityLabel("取消回复或编辑")
                    }
                    .buttonStyle(.plain)
                }
                .font(.system(size: 11)).foregroundStyle(brand)
            }
            if edit == nil && !session.pastedPhotos.isEmpty { photosToSend }
            if !suggestions.isEmpty { mentionsMenu }
            HStack(alignment: .center, spacing: 9) {
                Menu {
                    Button("发送照片…") { asPhoto = true; showingFiles = true }
                    Button("发送文件…") { asPhoto = false; showingFiles = true }
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 17))
                        .frame(width: 26, height: 27)
                }
                .fixedSize()
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel("发送附件")
                ZStack(alignment: .leading) {
                    if draft.wrappedValue.isEmpty {
                        Text("输入消息").font(.system(size: 13)).foregroundStyle(subtle)
                            .padding(.leading, 10).allowsHitTesting(false)
                    }
                    ChatComposer(text: draft, onSubmit: submit, onImagePaste: { pasteboard in
                        edit == nil && session.pastePhotos(from: pasteboard)
                    }, caret: desiredCaret, onSelection: { selection = $0 },
                                 onSuggestionKey: handleMentionKey)
                }
                .frame(height: draft.wrappedValue.contains("\n") ? 68 : 36)
                .background(surface, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(borderColor)
                    .allowsHitTesting(false))
                Button(edit == nil ? "发送" : "保存", action: submit)
                    .buttonStyle(.borderedProminent)
                    .tint(primaryFill)
                    .disabled(!canSubmit)
                    .help("Return 发送，Shift + Return 换行")
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
        .onChange(of: rawMention) { _, _ in dismissedMention = nil }
        .task(id: mentionQuery) {
            guard let query = mentionQuery else { return }
            do { try await Task.sleep(for: .milliseconds(170)) } catch { return }
            guard !Task.isCancelled, mentionQuery == query else { return }
            session.searchMentions(in: chat.id, matching: query.text) { matches in
                guard mentionQuery == query else { return }
                matchesQuery = query
                mentionCandidates = matches
                selectedCandidate = 0
            }
        }
    }

    private var mentionsMenu: some View {
        ScrollViewReader { scroller in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, candidate in
                        Button { chooseMention(candidate) } label: {
                            HStack(spacing: 9) {
                                Text(candidate.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                if !candidate.username.isEmpty {
                                    Text("@\(candidate.username)").font(.system(size: 11))
                                        .foregroundStyle(subtle).lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 9)
                            .frame(height: 30)
                            .contentShape(Rectangle())
                            .background(index == selectedCandidate ? selectedFill : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(index == selectedCandidate ? .isSelected : [])
                        .id(index)
                    }
                }
                .padding(4)
            }
            .frame(height: CGFloat(min(suggestions.count, 5)) * 32 + 9)
            .onChange(of: selectedCandidate) { _, index in scroller.scrollTo(index) }
        }
        .background(surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(borderColor).allowsHitTesting(false))
        .accessibilityLabel("可提及的群成员")
    }

    private func sponsored(_ card: SponsoredCard) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("赞助消息", systemImage: "megaphone")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(subtle)
            Text(card.title).font(.system(size: 12, weight: .semibold))
            Text(card.text).font(.system(size: 12))
            if card.url != nil {
                Button(card.button.isEmpty ? "打开链接" : card.button) { session.openSponsor(card) }
                    .buttonStyle(.link)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surface, in: RoundedRectangle(cornerRadius: 10))
        .onAppear { session.sponsoredShown(card) }
    }

    private func linkedText(_ text: String, mentions: [MentionSpan]) -> AttributedString {
        var output = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return output }
        let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches {
            guard let url = match.url, let textRange = Range(match.range, in: text),
                  let range = Range(textRange, in: output) else { continue }
            output[range].link = url
        }
        for item in mentions {
            guard let textRange = Range(item.range, in: text),
                  let range = Range(textRange, in: output) else { continue }
            output[range].foregroundColor = brand
        }
        return output
    }

    private func bubble(_ message: ChatMessage) -> some View {
        HStack {
            if message.outgoing { Spacer(minLength: 30) }
            VStack(alignment: .leading, spacing: 6) {
                if !message.outgoing {
                    Text(session.selectedChatName(message)).font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(brand)
                }
                if let replyID = message.replyTo, replyID > 0 {
                    let original = session.messages.first { $0.id == replyID }?.body.text
                    Text(original ?? "回复了一条消息").font(.system(size: 11)).foregroundStyle(brand)
                        .lineLimit(1)
                }
                if let photo = message.body.photo {
                    InlinePhoto(session: session, photo: photo, attachment: message.body.attachment)
                }
                if !message.body.isUncaptionedPhoto || message.body.photo == nil {
                    Text(linkedText(message.body.text, mentions: message.body.mentions))
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                }
                if let attachment = message.body.attachment, message.body.photo == nil {
                    Button { session.openAttachment(attachment) } label: {
                        Label(attachment.isImage ? "查看照片" : "打开附件", systemImage: "arrow.down.circle")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.link)
                    .disabled(session.attachmentBusy)
                }
                if !message.reactions.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(message.reactions.prefix(6)) { reaction in
                            Button { session.react(reaction.id, to: message) } label: {
                                Text("\(reaction.id) \(reaction.count)")
                                    .font(.system(size: 10))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(reaction.chosen ? selectedFill : sidePanel, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                HStack(spacing: 5) {
                    Text(message.date.formatted(date: .omitted, time: .shortened))
                    if let receipt = OutgoingReceipt.forMessage(message, lastRead: chat.lastReadOutbox) {
                        receiptView(receipt)
                    }
                    Menu {
                        messageActions(message)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 23, height: 18)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("消息操作")
                }
                .font(.system(size: 9)).foregroundStyle(subtle)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(message.outgoing ? selectedFill : surface, in: RoundedRectangle(cornerRadius: 10))
            .contextMenu { messageActions(message) }
            if !message.outgoing { Spacer(minLength: 30) }
        }
    }

    @ViewBuilder
    private func messageActions(_ message: ChatMessage) -> some View {
        if chat.canSend {
            Button("回复") { reply = message; edit = nil; editDraft = MentionDraft() }
        }
        if message.outgoing && message.body.plainText && !message.pending && !message.failed {
            Button("编辑消息") { edit = message; reply = nil; editDraft = MentionDraft(text: message.body.text, mentions: message.body.mentions) }
        }
        if !message.pending && !message.failed {
            Button("转发…") { messagePanel = .forward(message) }
            Menu("回应") {
                ForEach(["👍", "❤️", "🔥", "👏"], id: \.self) { emoji in
                    Button(emoji) { session.react(emoji, to: message) }
                }
            }
            Button("删除消息…", role: .destructive) {
                session.deletionOptions(for: message) { messagePanel = .delete($0) }
            }
        }
        Button("复制文字") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message.body.text, forType: .string)
        }
    }

    @ViewBuilder
    private func receiptView(_ receipt: OutgoingReceipt) -> some View {
        switch receipt {
        case .pending:
            Image(systemName: "clock").accessibilityLabel("正在发送")
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(unreadColor).accessibilityLabel("发送失败")
        case .sent:
            Image(systemName: "checkmark").accessibilityLabel("已发送").help("已发送")
        case .read:
            HStack(spacing: -3) {
                Image(systemName: "checkmark")
                Image(systemName: "checkmark")
            }
            .foregroundStyle(brand)
            .accessibilityLabel("已读")
            .help(chat.kind == "chatTypePrivate" ? "对方已读" : "Telegram 已读状态")
        }
    }

}


private struct InlinePhoto: View {
    let session: TelegramSession
    let photo: PhotoPreview
    let attachment: Attachment?
    @ViewState private var image: NSImage?
    @ViewState private var finished = false

    private var width: CGFloat { min(270, max(120, CGFloat(photo.width))) }
    private var height: CGFloat { min(270, max(82, width * CGFloat(photo.height) / CGFloat(photo.width))) }

    var body: some View {
        Button {
            if let attachment { session.openAttachment(attachment) }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(sidePanel)
                if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else if finished {
                    VStack(spacing: 4) {
                        Image(systemName: "photo")
                        Text("查看照片").font(.system(size: 11))
                    }
                    .foregroundStyle(subtle)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(attachment == nil)
        .accessibilityLabel("打开照片")
        .task(id: photo) {
            finished = false
            image = nil
            if let url = await session.inlinePhotoURL(photo) {
                let thumbnail = await ThumbnailCache.shared.inlineImage(for: url)
                if !Task.isCancelled { image = thumbnail }
            }
            if !Task.isCancelled { finished = true }
        }
        .onDisappear { image = nil }
    }
}

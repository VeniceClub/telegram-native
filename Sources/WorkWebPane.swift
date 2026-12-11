import SwiftUI
import WebKit

struct WorkWebPane: View {
    @ObservedObject var session: WorkWebSession

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .padding(.horizontal, 14)
                .padding(.top, 34)
                .padding(.bottom, 9)
            Divider()
            if let error = session.error {
                HStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.circle")
                    Spacer()
                    Button("重试", action: session.reload)
                }
                .font(.callout)
                .padding(10)
                Divider()
            }
            if let error = session.downloadError {
                HStack(spacing: 10) {
                    Label(error, systemImage: "arrow.down.circle")
                    Spacer()
                    Button("关闭", action: session.clearDownloadError)
                }
                .font(.callout)
                .padding(10)
                Divider()
            }
            WorkWebSurface(view: session.visibleWebView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Label(session.service.rawValue, systemImage: session.service.symbol)
                .font(.system(size: 13, weight: .semibold))
            Text(session.host)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .textSelection(.enabled)
            if session.loading { ProgressView().controlSize(.small) }
            Spacer(minLength: 8)
            if session.popup != nil {
                iconButton("关闭弹出页面", icon: "xmark", action: session.closePopup)
            }
            iconButton("后退", icon: "chevron.left", action: session.goBack)
                .disabled(!session.canGoBack)
            iconButton("前进", icon: "chevron.right", action: session.goForward)
                .disabled(!session.canGoForward)
            iconButton("重新载入", icon: "arrow.clockwise", action: session.reload)
            iconButton("返回首页", icon: "house", action: session.goHome)
            iconButton("在浏览器中打开", icon: "arrow.up.right.square", action: session.openInBrowser)
        }
    }

    private func iconButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .frame(width: 23, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct WorkWebSurface: NSViewRepresentable {
    let view: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        mount(in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        mount(in: container)
    }

    private func mount(in container: NSView) {
        guard view.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        view.removeFromSuperview()
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
    }
}

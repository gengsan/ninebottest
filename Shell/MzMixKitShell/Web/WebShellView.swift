import SwiftUI
import WebKit

/// WKWebView 容器：加载 Documents/web/index.html，注入 nbBridge。
struct WebShellView: UIViewRepresentable {
    let updater: HotUpdater
    let onReady: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(updater: updater, onReady: onReady) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // 允许 file:// 页面 fetch 同目录固件（fw/*.bin）
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

        let contentController = WKUserContentController()
        contentController.add(context.coordinator, name: "nbBridge")
        config.userContentController = contentController

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = UIColor(hex: 0x0b0f19)
        webView.isOpaque = false
        context.coordinator.webView = webView
        // 必须在加载页面前创建 bridge——polyfill 脚本执行时会立即 postMessage。
        context.coordinator.bridge = NBBridge(webView: webView)
        // 延迟一帧加载，确保 coordinator 已完全初始化。
        DispatchQueue.main.async { context.coordinator.load() }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let updater: HotUpdater
        let onReady: () -> Void
        weak var webView: WKWebView?
        var bridge: NBBridge?
        private var didLoad = false

        init(updater: HotUpdater, onReady: @escaping () -> Void) {
            self.updater = updater
            self.onReady = onReady
        }

        func load() {
            guard let webView, !didLoad else { return }
            didLoad = true
            updater.ensureBaseline()
            let index = updater.docsWeb.appendingPathComponent("index.html")
            webView.loadFileURL(index, allowingReadAccessTo: updater.docsWeb)
            // 热更新检查：有新版则后台覆盖，下次启动生效（避免刷写中途被换文件）。
            updater.checkUpdate { changed in
                if changed { NSLog("[Shell] web updated, effective on next launch") }
            }
        }

        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            bridge?.userContentController(c, didReceive: message)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onReady()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            NSLog("[Shell] web load failed: \(error)")
        }
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

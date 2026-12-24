import SwiftUI
import WebKit

/// WKWebView 容器（v1.1.0 瘦壳架构）
/// - 在线：加载远端网页（带 sharecode）；polyfill 由 WKUserScript 注入，线上页面零改动。
/// - 离线：加载 Documents/web 本地缓存。
/// - 版本更新 / 网络恢复：updater 回调触发 reload。
struct WebShellView: UIViewRepresentable {
    let updater: HotUpdater
    let onReady: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(updater: updater, onReady: onReady) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // 允许 file:// 页面 fetch 同目录固件（离线模式 fw/*.bin）
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        // v1.1.5 客户端准入：UA 追加 MzMixKitShell/1.1.5，主文档与子资源都会带（服务端网关/兜底校验用）。
        config.applicationNameForUserAgent = HotUpdater.clientUA

        let contentController = WKUserContentController()
        contentController.add(context.coordinator, name: "nbBridge")
        config.userContentController = contentController

        // v1.1.0：把 webble-polyfill.js 作为 WKUserScript 注入到每个文档开始处。
        // 这样线上网页版（本身没有 polyfill 标签）也能获得 navigator.bluetooth 桥接，
        // 网页业务代码零改动；且 polyfill 始终用壳子内置版，不受远端缓存覆盖影响。
        if let polyPath = Bundle.main.url(forResource: "webble-polyfill", withExtension: "js", subdirectory: "webroot"),
           let polySrc = try? String(contentsOf: polyPath, encoding: .utf8) {
            let script = WKUserScript(source: polySrc, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            contentController.addUserScript(script)
            NSLog("[Shell] polyfill injected as WKUserScript (\(polySrc.count) chars)")
        } else {
            // 兼容：若 subdirectory 结构不同，尝试从 webroot 资源根查找。
            if let polyPath = Bundle.main.url(forResource: "webble-polyfill", withExtension: "js"),
               let polySrc = try? String(contentsOf: polyPath, encoding: .utf8) {
                let script = WKUserScript(source: polySrc, injectionTime: .atDocumentStart, forMainFrameOnly: true)
                contentController.addUserScript(script)
                NSLog("[Shell] polyfill injected (fallback path, \(polySrc.count) chars)")
            } else {
                NSLog("[Shell] ERROR: webble-polyfill.js not found in bundle")
            }
        }

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = UIColor(hex: 0x0b0f19)
        webView.isOpaque = false
        context.coordinator.webView = webView
        // bridge 必须在加载页面前创建——polyfill 脚本执行时会立即 postMessage。
        context.coordinator.bridge = NBBridge(webView: webView)
        // 注册 reload 回调 + 启动同步循环 + 前台通知。
        context.coordinator.bindUpdater()
        DispatchQueue.main.async { context.coordinator.load() }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let updater: HotUpdater
        let onReady: () -> Void
        weak var webView: WKWebView?
        var bridge: NBBridge?
        private var didLoad = false       // 首次加载已发起（reload 的 guard）
        private var didStartLoad = false  // load() 只调度一次（等待网络判定期间也算已调度）
        private var currentMode: HotUpdater.LoadMode = .offline

        init(updater: HotUpdater, onReady: @escaping () -> Void) {
            self.updater = updater
            self.onReady = onReady
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func bindUpdater() {
            // 网络恢复/断开时由 updater 回调 reload。
            updater.onShouldReload = { [weak self] mode in
                self?.reload(mode: mode)
            }
            // 缓存同步到新版：离线模式下 reload 到本地新缓存呈现最新内容；
            // 在线模式下界面已是远端最新，无需 reload（避免打断用户操作）。
            updater.onCacheUpdated = { [weak self] _ in
                guard let self, self.currentMode == .offline else { return }
                NSLog("[Shell] cache updated while offline -> reload local")
                self.reload(mode: .offline, force: true)
            }
            NotificationCenter.default.addObserver(
                self, selector: #selector(willEnterForeground),
                name: UIApplication.willEnterForegroundNotification, object: nil)
        }

        @objc private func willEnterForeground() {
            // 回到前台：按当前网络重载，并触发一次版本同步。
            reload(mode: updater.currentMode)
            updater.syncFromRemoteIfNeeded()
        }

        func load() {
            guard let webView, !didStartLoad else { return }
            didStartLoad = true
            // v1.1.2 黑屏修复：先等 NWPathMonitor 首次判定（≤0.6s）再一次性加载。
            // 之前在这 0.2~0.5s 内 currentMode 还是 offline → 先载本地缓存、判到联网后又 reload
            // 远端，整页加载两次，黑屏/闪动明显。
            updater.waitForInitialPath(timeout: 0.6) { [weak self, weak webView] online in
                guard let self, let webView, !self.didLoad else { return }
                self.didLoad = true
                let mode: HotUpdater.LoadMode = online ? .online : .offline
                self.loadIn(mode: mode, webView: webView)
                if mode == .online { self.updater.prepareBaselineAsync() }
                // 离线基线就绪后启动同步循环：发现新版则更新缓存并回调 reload。
                self.updater.startSyncLoop()
            }
        }

        private func loadIn(mode: HotUpdater.LoadMode, webView: WKWebView) {
            currentMode = mode
            if updater.isFileURL(mode) {
                // 离线加载前确保本地基线已就绪（首次安装/升级时后台可能仍在复制 webroot）。
                updater.ensureBaselineReady()
                let url = updater.indexURL(for: mode)
                webView.loadFileURL(url, allowingReadAccessTo: updater.docsWeb)
                NSLog("[Shell] load offline: \(url.absoluteString)")
                return
            }
            let url = updater.indexURL(for: mode)
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            req.httpMethod = "GET"
            // v1.1.5 客户端准入：带 X-MzShell-Token，服务端校验后下发 mzk_client cookie 供子资源使用。
            HotUpdater.applyClientAuth(&req)
            webView.load(req)
            NSLog("[Shell] load \(mode.rawValue): \(url.absoluteString)")
        }

        /// 网络恢复 / 版本更新时切换加载源。force=true 时即使模式未变也 reload（缓存已更新）。
        private func reload(mode: HotUpdater.LoadMode, force: Bool = false) {
            guard let webView, didLoad else { return }
            guard force || mode != currentMode else { return }
            loadIn(mode: mode, webView: webView)
        }

        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            bridge?.userContentController(c, didReceive: message)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onReady()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            NSLog("[Shell] web load failed: \(error)")
            // 远端加载失败（网络波动/403）自动回退到本地缓存。
            if currentMode == .online {
                NSLog("[Shell] remote load failed -> fallback to offline cache")
                loadIn(mode: .offline, webView: webView)
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            NSLog("[Shell] web provisional load failed: \(error)")
            if currentMode == .online {
                loadIn(mode: .offline, webView: webView)
            }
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

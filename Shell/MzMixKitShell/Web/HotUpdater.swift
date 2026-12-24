import Foundation
import CryptoKit
import Network

/// 网页资源同步引擎（v1.1.0 瘦壳架构）
///
/// 设计：在线优先 + 本地缓存兜底 + 实时同步。
/// - 在线：WKWebView 直接加载远端网页（带 sharecode 鉴权 cookie），保证与线上 100% 一致。
/// - 离线：加载 Documents/web 本地缓存副本，功能持续可用。
/// - 同步：轮询远端 index.html 内容 hash，与本地缓存比对；不同则逐文件下载到 staging、
///   原子替换缓存，并回调 onCacheUpdated 让离线界面 reload 到最新内容。
///   ▶ 版本信号取自网页本身，网页照常发布即可，无需维护额外的 version.json。
/// - 网络恢复：NWPathMonitor 检测到重新联网时，立即 reload 到远端并触发一次同步。
final class HotUpdater {

    // MARK: - 远端配置

    /// 线上网页版入口（带 sharecode；首次访问下发 __wb_rsc cookie，子资源凭 cookie 自动鉴权）。
    static let remoteBase = "https://wbapp-k1gn38ysjq7qzqdpcsxy1b.app.workbuddy.host"
    static let shareCode = "BOOXESOP6L"
    /// 客户端准入凭证（v1.1.5）：与 server.js 的 SHELL_TOKEN 完全一致。
    /// 主文档加载与热更新请求都带 X-MzShell-Token，服务端严格模式下只放行 Shell 客户端。
    static let clientToken = "2a9f68d307ce2bb37e906c1d5d6a78b0"
    /// 追加到 WKWebView UA 的应用标识（服务端兜底校验 UA 含 MzMixKitShell/）。
    static let clientUA = "MzMixKitShell/1.1.5"
    /// 给发往线上源的请求附加客户端凭证头。
    static func applyClientAuth(_ req: inout URLRequest) {
        req.setValue(clientToken, forHTTPHeaderField: "X-MzShell-Token")
    }
    /// 同步轮询间隔（秒）。静态托管无推送能力，30s + 前后台切换已足够接近实时。
    static let pollInterval: TimeInterval = 30
    /// 纳入缓存同步的静态资源（固件体积大，随 IPA 基线更新，不纳入常规同步）。
    /// web-b141：webble-polyfill.js 也纳入同步——此前离线缓存保留壳子内置旧 polyfill（扫 0 台直接抛错、无诊断），
    /// 而扫描/选择器现已由 nbdebug.js 承载，polyfill 只需保持与线上一致。
    static let syncFiles = ["index.html", "style.css", "nbprotocol.js", "nbextras.js", "nbnotify.js", "nbdebug.js",
                            "ndash-themes.js", "app.js", "install-latest.js",
                            "webble-polyfill.js", "vendor/crypto-js.min.js"]

    // MARK: - 本地缓存目录

    private let fm = FileManager.default
    var docsWeb: URL {
        let d = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("web", isDirectory: true)
    }
    private var versionFile: URL { docsWeb.appendingPathComponent(".version") }
    private var bundleMarkFile: URL { docsWeb.appendingPathComponent(".bundle_version") }

    /// 本地缓存版本 = 上次同步时远端 index.html 的 SHA256。
    var localVersion: String {
        (try? String(contentsOf: versionFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    }
    private var appliedBundleVersion: String {
        (try? String(contentsOf: bundleMarkFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    }

    /// 随 App 内嵌的离线基线版本。App 升级时若变化，强制用 bundle 覆盖 Documents/web。
    static let bundleWebVersion = "1.1.0"

    // MARK: - 网络状态

    enum LoadMode: String {
        case online    // 加载远端网页
        case offline   // 加载本地缓存
    }

    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "shell.net.monitor")
    private(set) var isOnline = false
    /// 网络恢复/断开时回调（调用方据此 reload WebView）。
    var onShouldReload: ((LoadMode) -> Void)?
    /// 缓存已更新到新版时回调（调用方据此 reload 离线界面呈现最新内容）。
    var onCacheUpdated: ((Bool) -> Void)?

    private var pollTimer: Timer?
    private var isSyncing = false

    // MARK: - 首屏网络判定（v1.1.2 黑屏修复）

    /// NWPathMonitor 首次回调到达前 isOnline 默认 false。此前 WebShellView 在这段时间就发起
    /// 加载 → 先加载离线缓存、等回调到达再 reload 远端 → 二次整页加载（黑屏明显变长）。
    /// 这里记录首次判定结果并让调用方等待（带超时），首屏只加载一次。
    private var initialPathResolved = false
    private var initialPathWaiters: [(Bool) -> Void] = []

    init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            guard let self else { return }
            let wasOnline = self.isOnline
            self.isOnline = online
            DispatchQueue.main.async {
                if !self.initialPathResolved {
                    self.initialPathResolved = true
                    let ws = self.initialPathWaiters
                    self.initialPathWaiters = []
                    ws.forEach { $0(online) }
                }
                if online && !wasOnline {
                    NSLog("[HotUpdater] network restored -> reload online")
                    self.onShouldReload?(.online)
                    self.syncFromRemoteIfNeeded()
                } else if !online && wasOnline {
                    NSLog("[HotUpdater] network lost -> reload offline cache")
                    self.onShouldReload?(.offline)
                }
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    deinit {
        pathMonitor.cancel()
        pollTimer?.invalidate()
    }

    /// 当前应使用的加载模式。
    var currentMode: LoadMode { isOnline ? .online : .offline }

    /// 等待 NWPathMonitor 首次网络判定（最多 timeout 秒；超时按当前 isOnline 处理，通常为离线）。
    /// 首屏据此一次性选择在线/离线加载，避免「本地缓存 → 远端」二次整页加载。
    func waitForInitialPath(timeout: TimeInterval = 0.6, _ completion: @escaping (Bool) -> Void) {
        if initialPathResolved || isOnline {
            completion(isOnline)
            return
        }
        var fired = false
        let fire: (Bool) -> Void = { online in
            guard !fired else { return }
            fired = true
            completion(online)
        }
        initialPathWaiters.append(fire)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            fire(self?.isOnline ?? false)
        }
    }

    /// 构造 WKWebView 要加载的 URL。
    func indexURL(for mode: LoadMode) -> URL {
        switch mode {
        case .online:
            return URL(string: "\(Self.remoteBase)/?sharecode=\(Self.shareCode)")!
        case .offline:
            return docsWeb.appendingPathComponent("index.html")
        }
    }

    func isFileURL(_ mode: LoadMode) -> Bool { mode == .offline }

    // MARK: - 基线

    /// 首次启动 / App 升级后：把 Bundle/webroot 复制到 Documents/web 作为离线基线。
    @discardableResult
    func ensureBaseline() -> Bool {
        guard let bundled = Bundle.main.url(forResource: "webroot", withExtension: nil) else {
            NSLog("[HotUpdater] bundle webroot missing")
            return false
        }
        let needCopy = !fm.fileExists(atPath: docsWeb.path)
            || !fm.fileExists(atPath: docsWeb.appendingPathComponent("index.html").path)
            || appliedBundleVersion != Self.bundleWebVersion
        if needCopy {
            do {
                if fm.fileExists(atPath: docsWeb.path) {
                    try fm.removeItem(at: docsWeb)
                }
                try fm.createDirectory(at: docsWeb.parentDirectory, withIntermediateDirectories: true)
                try fm.copyItem(at: bundled, to: docsWeb)
                try Self.bundleWebVersion.write(to: bundleMarkFile, atomically: true, encoding: .utf8)
                // 首次写入占位版本，触发上线后第一次同步（hash ≠ 版本号字符串）。
                if !fm.fileExists(atPath: versionFile.path) {
                    try Self.bundleWebVersion.write(to: versionFile, atomically: true, encoding: .utf8)
                }
                NSLog("[HotUpdater] baseline synced to Documents/web (v\(Self.bundleWebVersion))")
            } catch {
                NSLog("[HotUpdater] baseline copy failed: \(error)")
                return false
            }
        }
        return fm.fileExists(atPath: docsWeb.appendingPathComponent("index.html").path)
    }

    /// 保证基线复制串行执行：在线首屏放后台，离线加载前同步等待。
    private let baselineQueue = DispatchQueue(label: "shell.web.baseline")

    /// 后台准备离线基线（在线首屏不占主线程；首次安装/升级时整目录复制约 11MB webroot）。
    func prepareBaselineAsync() {
        baselineQueue.async { [weak self] in _ = self?.ensureBaseline() }
    }

    /// 确保离线基线就绪（离线加载前调用；若后台复制进行中会等待其完成）。
    @discardableResult
    func ensureBaselineReady() -> Bool {
        if fm.fileExists(atPath: docsWeb.appendingPathComponent("index.html").path),
           appliedBundleVersion == Self.bundleWebVersion {
            return true
        }
        return baselineQueue.sync { self.ensureBaseline() }
    }

    // MARK: - 同步循环

    /// 启动轮询：立即检查一次，此后每 30s；App 进入前台也会触发 syncFromRemoteIfNeeded。
    func startSyncLoop() {
        syncFromRemoteIfNeeded()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            self?.syncFromRemoteIfNeeded()
        }
    }

    /// 检查远端 index.html 的 hash，变化则下载全部静态资源并原子替换本地缓存。
    func syncFromRemoteIfNeeded(completion: ((Bool) -> Void)? = nil) {
        guard isOnline, !isSyncing else { completion?(false); return }
        guard let u = URL(string: "\(Self.remoteBase)/index.html?sharecode=\(Self.shareCode)") else {
            completion?(false); return
        }
        isSyncing = true
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        req.httpMethod = "GET"
        Self.applyClientAuth(&req)
        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            guard let self else { completion?(false); return }
            guard err == nil, let data, data.count > 100 else {
                NSLog("[HotUpdater] remote index fetch failed, keep cache")
                self.isSyncing = false
                completion?(false); return
            }
            let remoteHash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard remoteHash != self.localVersion else {
                self.isSyncing = false
                completion?(false); return
            }
            NSLog("[HotUpdater] remote changed: %@ -> %@", self.localVersion, remoteHash)
            self.apply(hash: remoteHash) { changed in
                self.isSyncing = false
                if changed { self.onCacheUpdated?(true) }
                completion?(changed)
            }
        }.resume()
    }

    /// 逐文件下载到 staging，成功后整体替换 Documents/web。任一失败则整体放弃（保旧缓存）。
    private func apply(hash: String, completion: @escaping (Bool) -> Void) {
        let staging = fm.temporaryDirectory.appendingPathComponent("webstage-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let group = DispatchGroup()
        let lock = NSLock()
        var failed = false

        for name in Self.syncFiles {
            guard let u = URL(string: "\(Self.remoteBase)/\(name)?sharecode=\(Self.shareCode)") else { continue }
            group.enter()
            var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            req.httpMethod = "GET"
            Self.applyClientAuth(&req)
            URLSession.shared.dataTask(with: req) { data, _, err in
                defer { group.leave() }
                guard err == nil, let data, !data.isEmpty else {
                    NSLog("[HotUpdater] download failed: \(name)")
                    lock.lock(); failed = true; lock.unlock()
                    return
                }
                let safe = name.replacingOccurrences(of: "..", with: "")
                let dest = staging.appendingPathComponent(safe)
                try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: dest)
            }.resume()
        }

        group.notify(queue: .global()) { [weak self] in
            guard let self else { completion(false); return }
            if failed { NSLog("[HotUpdater] sync aborted, old cache kept"); completion(false); return }
            do {
                // 用旧缓存补齐未变更/未纳入同步的文件（polyfill 现已纳入 syncFiles）。
                let carry = [".bundle_version"]
                for name in carry {
                    let dst = staging.appendingPathComponent(name)
                    if !FileManager.default.fileExists(atPath: dst.path) {
                        let src = self.docsWeb.appendingPathComponent(name)
                        if FileManager.default.fileExists(atPath: src.path) {
                            try FileManager.default.copyItem(at: src, to: dst)
                        }
                    }
                }
                // staging 不含固件目录：整体替换前先把本地固件复制进去，保证离线刷固件仍可用。
                let fwSrc = self.docsWeb.appendingPathComponent("fw")
                let fwDst = staging.appendingPathComponent("fw")
                if FileManager.default.fileExists(atPath: fwSrc.path) && !FileManager.default.fileExists(atPath: fwDst.path) {
                    try FileManager.default.copyItem(at: fwSrc, to: fwDst)
                }
                try hash.write(to: staging.appendingPathComponent(".version"), atomically: true, encoding: .utf8)
                if FileManager.default.fileExists(atPath: self.docsWeb.path) {
                    try FileManager.default.replaceItemAt(self.docsWeb, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: self.docsWeb)
                }
                NSLog("[HotUpdater] cache synced to hash \(hash)")
                completion(true)
            } catch {
                NSLog("[HotUpdater] apply failed: \(error)")
                completion(false)
            }
        }
    }
}

extension URL {
    var parentDirectory: URL { deletingLastPathComponent() }
}

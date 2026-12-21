import Foundation

/// 网页资源热更新：Bundle 内嵌 webroot 作基线，Documents/web 作运行时目录。
/// 启动时先把基线复制到 Documents（若不存在），再异步拉远端 manifest 比对版本；
/// 有新版本则下载 zip 覆盖。WebView 始终加载 Documents/web/index.html。
final class HotUpdater {

    /// 远端 manifest 地址。发布网页时只需更新这个 JSON（列出各文件下载直链）。
    /// 用 GitHub raw（与 IPA 下载同仓库、可达性已验证）；ghfast 代理国内可达。
    static let manifestURL = "https://ghfast.top/https://raw.githubusercontent.com/gengsan/ninebottest/main/Shell/web-manifest.json"

    private let fm = FileManager.default
    var docsWeb: URL {
        let d = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("web", isDirectory: true)
    }
    private var versionFile: URL { docsWeb.appendingPathComponent(".version") }
    /// 独立标记：记录已应用的 bundle 基线版本，与热更新的 .version 分离，避免热更新后被误判为需回滚。
    private var bundleMarkFile: URL { docsWeb.appendingPathComponent(".bundle_version") }

    var localVersion: String {
        (try? String(contentsOf: versionFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    }
    private var appliedBundleVersion: String {
        (try? String(contentsOf: bundleMarkFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    }

    /// 随 App 内嵌的网页基线版本。App 升级时版本号变化 → 强制用 bundle 覆盖 Documents/web，
    /// 否则老用户永远停留在旧 JS（ensureBaseline 原本只在目录不存在时复制）。
    /// 每次随 IPA 更新网页资源都要同步升这个值。
    static let bundleWebVersion = "1.0.2"

    /// 首次启动：复制 Bundle/webroot → Documents/web。App 升级时强制刷新基线。返回是否可用。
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
                    try fm.removeItem(at: docsWeb)   // 全静态资源，可安全整体替换
                }
                try fm.createDirectory(at: docsWeb.parentDirectory, withIntermediateDirectories: true)
                try fm.copyItem(at: bundled, to: docsWeb)
                try Self.bundleWebVersion.write(to: bundleMarkFile, atomically: true, encoding: .utf8)
                try Self.bundleWebVersion.write(to: versionFile, atomically: true, encoding: .utf8)
                NSLog("[HotUpdater] baseline synced to Documents/web (v\(Self.bundleWebVersion))")
            } catch {
                NSLog("[HotUpdater] baseline copy failed: \(error)")
                return false
            }
        }
        return fm.fileExists(atPath: docsWeb.appendingPathComponent("index.html").path)
    }

    /// 异步检查更新。completion 传是否有新版本（调用方可决定是否 reload）。
    /// manifest 格式：{"version":"1.1.0","files":{"index.html":"<url>","nbdebug.js":"<url>",...}}
    /// 逐文件下载到 staging，全部成功后整体替换 documents/web。不用 zip（iOS 无 Process/unzip）。
    func checkUpdate(completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: Self.manifestURL) else { completion(false); return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self, let data,
                  let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let remote = manifest["version"] as? String,
                  self.isNewer(remote, than: self.localVersion),
                  let files = manifest["files"] as? [String: String], !files.isEmpty else {
                completion(false); return
            }
            self.apply(files: files, version: remote, completion: completion)
        }.resume()
    }

    /// 简易版本比较：按点分段数字比较。
    private func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// 逐文件下载到 staging，成功后整体替换 Documents/web。
    /// 用 DispatchGroup 并发下载所有文件，任一失败则整体放弃（保持旧版本可用）。
    private func apply(files: [String: String], version: String, completion: @escaping (Bool) -> Void) {
        let staging = fm.temporaryDirectory.appendingPathComponent("webstage-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let group = DispatchGroup()
        let lock = NSLock()
        var failed = false

        for (name, urlString) in files {
            guard let u = URL(string: urlString) else { continue }
            group.enter()
            URLSession.shared.dataTask(with: u) { data, _, err in
                defer { group.leave() }
                guard err == nil, let data, !data.isEmpty else {
                    lock.lock(); failed = true; lock.unlock()
                    return
                }
                // 防目录穿越：只接受简单文件名（可含 vendor/ 等子目录，但不含 ..）
                let safe = name.replacingOccurrences(of: "..", with: "")
                let dest = staging.appendingPathComponent(safe)
                try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: dest)
            }.resume()
        }

        group.notify(queue: .global()) { [weak self] in
            guard let self else { completion(false); return }
            if failed { completion(false); return }
            do {
                // 用 staging 里的内容补齐未变更文件（从旧 docsWeb 复制），再整体替换。
                for name in ["index.html", "style.css", "nbprotocol.js", "ndash-themes.js", "install-latest.js", "webble-polyfill.js", ".bundle_version", "web-manifest.json"] {
                    let dst = staging.appendingPathComponent(name)
                    if !FileManager.default.fileExists(atPath: dst.path) {
                        let src = self.docsWeb.appendingPathComponent(name)
                        if FileManager.default.fileExists(atPath: src.path) { try FileManager.default.copyItem(at: src, to: dst) }
                    }
                }
                try version.write(to: staging.appendingPathComponent(".version"), atomically: true, encoding: .utf8)
                if FileManager.default.fileExists(atPath: self.docsWeb.path) {
                    try FileManager.default.replaceItemAt(self.docsWeb, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: self.docsWeb)
                }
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

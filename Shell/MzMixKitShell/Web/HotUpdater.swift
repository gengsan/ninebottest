import Foundation

/// 网页资源热更新：Bundle 内嵌 webroot 作基线，Documents/web 作运行时目录。
/// 启动时先把基线复制到 Documents（若不存在），再异步拉远端 manifest 比对版本；
/// 有新版本则下载 zip 覆盖。WebView 始终加载 Documents/web/index.html。
final class HotUpdater {

    /// 远端 manifest 地址。发布网页时只需更新这个地址下的 manifest.json + web.zip。
    static let manifestURL = "https://wbapp-k1gn38ysjq7qzqdpcsxy1b.app.workbuddy.host/share/manifest.json"

    private let fm = FileManager.default
    var docsWeb: URL {
        let d = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("web", isDirectory: true)
    }
    private var versionFile: URL { docsWeb.appendingPathComponent(".version") }

    var localVersion: String {
        (try? String(contentsOf: versionFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    }

    /// 首次启动：复制 Bundle/webroot → Documents/web。返回是否可用。
    @discardableResult
    func ensureBaseline() -> Bool {
        guard let bundled = Bundle.main.url(forResource: "webroot", withExtension: nil) else {
            NSLog("[HotUpdater] bundle webroot missing")
            return false
        }
        if !fm.fileExists(atPath: docsWeb.path) {
            do {
                try fm.createDirectory(at: docsWeb.parentDirectory, withIntermediateDirectories: true)
                try fm.copyItem(at: bundled, to: docsWeb)
                try "1.0.0".write(to: versionFile, atomically: true, encoding: .utf8)
                NSLog("[HotUpdater] baseline copied to Documents/web")
            } catch {
                NSLog("[HotUpdater] baseline copy failed: \(error)")
                return false
            }
        }
        return fm.fileExists(atPath: docsWeb.appendingPathComponent("index.html").path)
    }

    /// 异步检查更新。completion 传是否有新版本（调用方可决定是否 reload）。
    func checkUpdate(completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: Self.manifestURL) else { completion(false); return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self, let data,
                  let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let remote = manifest["version"] as? String,
                  self.isNewer(remote, than: self.localVersion),
                  let zipURL = manifest["zip"] as? String,
                  let zu = URL(string: zipURL) else { completion(false); return }
            URLSession.shared.dataTask(with: zu) { zipData, _, _ in
                guard let zipData else { completion(false); return }
                let ok = self.apply(zip: zipData, version: remote)
                completion(ok)
            }.resume()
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

    /// 解压 zip 覆盖 Documents/web（保留 .version）。
    private func apply(zip: Data, version: String) -> Bool {
        let tmp = fm.temporaryDirectory.appendingPathComponent("web-\(UUID().uuidString).zip")
        do {
            try zip.write(to: tmp)
            // 用系统 unzip（通过 Process）——沙盒内可用；解压到临时目录后整体替换。
            let staging = fm.temporaryDirectory.appendingPathComponent("webstage-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            p.arguments = ["-q", tmp.path, "-d", staging.path]
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else { return false }
            let old = docsWeb
            try fm.replaceItemAt(old, withItemAt: staging)
            try version.write(to: versionFile, atomically: true, encoding: .utf8)
            return true
        } catch {
            NSLog("[HotUpdater] apply failed: \(error)")
            return false
        }
    }
}

extension URL {
    var parentDirectory: URL { deletingLastPathComponent() }
}

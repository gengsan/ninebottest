import Foundation
import UIKit

// CI build trigger: source-feed self-update

// MARK: - AltSource (AltStore / SideStore 兼容源格式)
// 源 JSON 托管在 GitHub raw，App 读取 versions[0] 作为最新版本。
// SideStore 自身也订阅同一个源，因此 App 内检查与 SideStore 更新看到的是同一份数据。

struct AltSource: Codable {
    let name: String?
    let identifier: String?
    let apps: [AltSourceApp]
}

struct AltSourceApp: Codable {
    let name: String?
    let bundleIdentifier: String
    let developerName: String?
    let subtitle: String?
    let localizedDescription: String?
    let versions: [AltSourceVersion]
}

struct AltSourceVersion: Codable {
    let version: String
    let build: Int?
    let date: String?
    let size: Int?
    let downloadURL: String
    let localizedDescription: String?
    let minOSVersion: String?
}

// MARK: - 检查结果

struct AvailableUpdate {
    let version: String
    let build: Int?
    let downloadURL: String
    let notes: String?
    let sizeBytes: Int?

    var sizeText: String {
        guard let s = sizeBytes, s > 0 else { return "" }
        if s < 1024 * 1024 { return String(format: "%.0f KB", Double(s) / 1024.0) }
        return String(format: "%.1f MB", Double(s) / (1024.0 * 1024.0))
    }
}

enum UpdateCheckError: LocalizedError {
    case badURL
    case network(String)
    case parse(String)
    case appNotFound(String)
    case noVersions

    var errorDescription: String? {
        switch self {
        case .badURL: return "更新源地址无效"
        case .network(let m): return "网络错误：\(m)"
        case .parse(let m): return "更新源解析失败：\(m)"
        case .appNotFound(let id): return "更新源中没有找到 \(id)"
        case .noVersions: return "更新源中没有版本信息"
        }
    }
}

// MARK: - UpdateChecker

/// 版本检查器。默认读取仓库根的 apps.json（AltSource 格式）。
/// 发现新版本后由 UI 层提示；安装通过「复制下载链接 → 牛蛙助手粘贴下载 → 签名安装」完成，
/// 装有 SideStore/AltStore 时优先直接移交。
@MainActor
final class UpdateChecker: ObservableObject {
    @Published private(set) var isChecking = false
    @Published private(set) var availableUpdate: AvailableUpdate?
    @Published private(set) var lastError: String?

    /// 更新源候选：ghfast raw 代理优先（无缓存、永远最新、实测稳定），
    /// jsdelivr CDN 次之（偶发缓存滞后），GitHub raw 兜底。
    /// 任一成功即用，全部失败才报网络错误。
    static let sourceCandidates = [
        "https://ghfast.top/https://raw.githubusercontent.com/gengsan/ninebottest/main/apps.json",
        "https://cdn.jsdelivr.net/gh/gengsan/ninebottest@main/apps.json",
        "https://raw.githubusercontent.com/gengsan/ninebottest/main/apps.json",
    ]
    private let bundleID: String

    init(bundleID: String = Bundle.main.bundleIdentifier ?? "com.gs.mzmixkit") {
        self.bundleID = bundleID
    }

    /// 拉取源并比较版本。返回是否有可用更新。
    @discardableResult
    func check() async -> Bool {
        isChecking = true
        lastError = nil
        defer { isChecking = false }

        do {
            let update = try await fetchLatest()
            let current = Self.currentVersion()

            // 判定规则：语义版本更高 → 更新；语义版本相同但远端 build 更新 → 也算更新。
            // build 号由 CI 的 GITHUB_RUN_NUMBER 驱动；语义版本相同时必须靠 build 号
            // 区分「同版本的修复重发」，否则旧包会误报"已是最新"。
            let isUpdate = Self.isNewer(update.version, than: current)
                || (update.version == current && (update.build ?? 0) > Self.currentBuild())
            guard isUpdate else {
                availableUpdate = nil
                return false
            }
            availableUpdate = update
            return true
        } catch let e as UpdateCheckError {
            lastError = e.localizedDescription
            availableUpdate = nil
            return false
        } catch {
            lastError = error.localizedDescription
            availableUpdate = nil
            return false
        }
    }

    private func fetchLatest() async throws -> AvailableUpdate {
        // 依次尝试各镜像源
        var lastNetworkError: String?
        for candidate in Self.sourceCandidates {
            guard let url = URL(string: candidate) else { continue }
            do {
                // 双保险绕过缓存：显式 reloadIgnoringLocalCacheData + 时间戳参数。
                // 之前旧包「已是最新」实因 URLSession 按 HTTP 启发式缓存了旧 apps.json。
                var busted = URLComponents(url: url, resolvingAgainstBaseURL: false)!
                busted.queryItems = (busted.queryItems ?? []) + [URLQueryItem(name: "t", value: "\(Int(Date().timeIntervalSince1970))")]
                var request = URLRequest(url: busted.url!,
                                         cachePolicy: .reloadIgnoringLocalCacheData,
                                         timeoutInterval: 15)
                request.httpMethod = "GET"
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    lastNetworkError = "\(candidate.prefix(30))… HTTP \(http.statusCode)"
                    continue
                }
                let source: AltSource
                do {
                    source = try JSONDecoder().decode(AltSource.self, from: data)
                } catch {
                    throw UpdateCheckError.parse(error.localizedDescription)
                }
                guard let app = source.apps.first(where: { $0.bundleIdentifier == bundleID }) else {
                    throw UpdateCheckError.appNotFound(bundleID)
                }
                guard let latest = app.versions.first else { throw UpdateCheckError.noVersions }
                return AvailableUpdate(
                    version: latest.version,
                    build: latest.build,
                    downloadURL: latest.downloadURL,
                    notes: latest.localizedDescription,
                    sizeBytes: latest.size
                )
            } catch let e as UpdateCheckError {
                throw e   // 解析/结构错误是源本身的问题，不换源重试
            } catch {
                lastNetworkError = error.localizedDescription
            }
        }
        throw UpdateCheckError.network(lastNetworkError ?? "所有更新源均不可达")
    }

    // MARK: 版本比较

    /// 语义化版本比较，支持 "1.2.3" / "v1.2" 形式。
    /// 只有语义版本更高才算更新；build 号仅用于显示，不参与判定。
    static func isNewer(_ remote: String, than local: String) -> Bool {
        guard let vc = compareVersion(remote, local) else { return false }
        return vc > 0
    }

    private static func compareVersion(_ a: String, _ b: String) -> Int? {
        let pa = versionParts(a)
        let pb = versionParts(b)
        guard !pa.isEmpty, !pb.isEmpty else { return nil }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y ? 1 : -1 }
        }
        return 0
    }

    private static func versionParts(_ s: String) -> [Int] {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "v", with: "", options: .caseInsensitive)
        return trimmed.split(separator: ".").compactMap { part in
            let digits = part.filter { $0.isNumber }
            return digits.isEmpty ? nil : Int(digits)
        }
    }

    static func currentVersion() -> String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static func currentBuild() -> Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
    }
}

// MARK: - 安装移交

enum UpdateInstaller {
    /// 是否有任一可直接调起的安装器（用于更新弹窗按钮文案）。
    static var canHandoff: Bool {
        let app = UIApplication.shared
        let schemes = ["sidestore://", "altstore://", "nsk-sign://"]
        return schemes.contains { app.canOpenURL(URL(string: $0)!) }
    }

    /// 调起侧载工具安装远程 IPA（SideStore/AltStore）。
    @discardableResult
    static func handoffToSideStore(downloadURL: String) async -> Bool {
        let encoded = downloadURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
            ?? downloadURL
        let candidates = ["sidestore://install?url=\(encoded)",
                          "altstore://install?url=\(encoded)"]
        for s in candidates {
            guard let url = URL(string: s), UIApplication.shared.canOpenURL(url) else { continue }
            let ok = await UIApplication.shared.open(url)
            if ok { return true }
        }
        return false
    }

    /// 调起全能签（官方 scheme）：`nsk-sign://web?url=<IPA>`，全能签会自动下载该 IPA。
    /// 文档：https://em.iipan.top —— 地址为 IPA 时唤起全能签并下载，之后在全能签内签名安装。
    @discardableResult
    static func handoffToNskSign(downloadURL: String) async -> Bool {
        let encoded = downloadURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
            ?? downloadURL
        guard let url = URL(string: "nsk-sign://web?url=\(encoded)") else { return false }
        guard UIApplication.shared.canOpenURL(url) else { return false }
        return await UIApplication.shared.open(url)
    }

    /// 牛蛙助手路线（兜底）：把 IPA 直链放入剪贴板，由用户到牛蛙「下载」页粘贴下载。
    /// 牛蛙无公开 URL Scheme，剪贴板 + 三步引导是最顺的降级路径。
    static func copyDownloadLink(_ url: String) {
        UIPasteboard.general.string = url
    }

    static let niuwaGuide = """
        已复制下载链接。请打开签名工具：
        牛蛙助手：底部「下载」→ 粘贴链接下载 → IPA签名 → 安装
        全能签：设置 → 导入文件（或资源页粘贴）→ 签名 → 安装
        """

    /// 降级：在 Safari 打开下载链接（下载到「文件」后可分享给签名工具导入）。
    @discardableResult
    static func openInSafari(downloadURL: String) async -> Bool {
        guard let url = URL(string: downloadURL) else { return false }
        return await UIApplication.shared.open(url)
    }
}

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
/// 发现新版本后由 UI 层决定提示；安装通过 SideStore URL Scheme 移交，
/// 未安装 SideStore 时降级为在 Safari 打开下载链接。
@MainActor
final class UpdateChecker: ObservableObject {
    @Published private(set) var isChecking = false
    @Published private(set) var availableUpdate: AvailableUpdate?
    @Published private(set) var lastError: String?

    /// 仓库根的 AltSource 源。GitHub raw 地址，iPhone 原生可达。
    static let defaultSourceURL = "https://raw.githubusercontent.com/gengsan/ninebottest/main/apps.json"

    private let sourceURL: String
    private let bundleID: String

    init(sourceURL: String = UpdateChecker.defaultSourceURL,
         bundleID: String = Bundle.main.bundleIdentifier ?? "com.gs.mzmixkit") {
        self.sourceURL = sourceURL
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

            // 只以语义版本（CFBundleShortVersionString）判更新。
            // build 号由 CI 的 GITHUB_RUN_NUMBER 驱动，会频繁漂移，不参与判定，
            // 否则每次 CI 出包都会让旧包误报"有新版本"。
            guard Self.isNewer(update.version, than: current) else {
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
        guard let url = URL(string: sourceURL) else { throw UpdateCheckError.badURL }
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdateCheckError.network("HTTP \(http.statusCode)")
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
    /// 是否有能力调起 SideStore / AltStore。
    static var canHandoff: Bool {
        let app = UIApplication.shared
        return app.canOpenURL(URL(string: "sidestore://")!)
            || app.canOpenURL(URL(string: "altstore://")!)
    }

    /// 调起侧载工具安装远程 IPA。优先 SideStore。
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

    /// 降级：在 Safari 打开下载链接（用户手动保存后用签名工具安装）。
    @discardableResult
    static func openInSafari(downloadURL: String) async -> Bool {
        guard let url = URL(string: downloadURL) else { return false }
        return await UIApplication.shared.open(url)
    }
}

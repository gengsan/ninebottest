import Foundation

/// 固件加载器（v1.4.7）：13 个固件（6.5MB）已打进 IPA 的 fw/ 资源目录，
/// 运行时优先从 Bundle 读取，无需联网；校验 SHA256 后再交给 OTA 写入。
/// 仅当内置固件缺失（异常情况）时回退到在线下载，保证可用性。
@MainActor
final class NBFirmwareDownloader: ObservableObject {
    static let shared = NBFirmwareDownloader()

    @Published var downloading = false
    @Published var progress: Double = 0        // 0..1
    @Published var lastError: String?

    /// 加载固件并校验 SHA256，返回原始字节（本地优先，在线兜底）
    func download(_ meta: NBFirmwareMeta) async throws -> [UInt8] {
        downloading = true
        progress = 0
        lastError = nil
        defer { downloading = false; progress = 0 }

        let bytes: Data
        if let url = Bundle.main.url(forResource: meta.name, withExtension: nil, subdirectory: "fw"),
           let local = try? Data(contentsOf: url) {
            // 内置固件：直接从 IPA 资源读取
            bytes = local
        } else {
            // 兜底：内置缺失时走在线下载
            guard let url = NBFirmwareCatalog.downloadURL(meta.name) else {
                throw NBError.notAuthenticated("固件下载地址无效：\(meta.name)")
            }
            let (remote, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw NBError.notAuthenticated("固件下载失败 HTTP \(http.statusCode)")
            }
            bytes = remote
        }
        progress = 0.5

        let sha = NBHash.sha256Hex(bytes)
        guard sha.lowercased() == meta.sha256.lowercased() else {
            let msg = "固件 SHA256 校验失败：期望 \(meta.sha256.prefix(12))… 实得 \(sha.prefix(12))…"
            lastError = msg
            throw NBError.notAuthenticated(msg)
        }
        progress = 1
        return Array(bytes)
    }
}

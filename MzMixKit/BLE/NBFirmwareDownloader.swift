import Foundation

/// 固件在线下载器（v1.4.6）：按需从网页端 fw/ 目录下载固件并做 SHA256 校验。
/// 13 个固件共 6.5MB，不打包进 IPA，运行时下载，避免包体膨胀。
@MainActor
final class NBFirmwareDownloader: ObservableObject {
    static let shared = NBFirmwareDownloader()

    @Published var downloading = false
    @Published var progress: Double = 0        // 0..1
    @Published var lastError: String?

    /// 下载固件并校验 SHA256，返回原始字节
    func download(_ meta: NBFirmwareMeta) async throws -> [UInt8] {
        guard let url = NBFirmwareCatalog.downloadURL(meta.name) else {
            throw NBError.notAuthenticated("固件下载地址无效：\(meta.name)")
        }
        downloading = true
        progress = 0
        lastError = nil
        defer { downloading = false; progress = 0 }

        let (bytes, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NBError.notAuthenticated("固件下载失败 HTTP \(http.statusCode)")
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

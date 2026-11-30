import Foundation
import UIKit

/// 调试日志实时上传器。
/// 把 DashboardController 的诊断日志按批次 POST 到日志接收服务（3 秒一批），
/// 电脑浏览器打开查看页即可远程定位连接问题，无需连数据线抓日志。
/// 安全约定：凭证（SN/appEnc）从不进日志，因此也不会被上传。
@MainActor
final class DiagnosticUploader: ObservableObject {
    /// 日志接收服务（WorkBuddy 发布的 Node 服务，API 需带 sharecode + 访问密钥）。
    /// 密钥约定：日志仅供 WorkBuddy 拉取，其它来源服务端一律 403。
    static let defaultUploadURL =
        "https://wbapp-k1gn38ysjq7qzqdpcsxy1b.app.workbuddy.host/log?sharecode=BOOXESOP6L&key=dc34222c60899c4659bb2403e6b5a210"
    /// 浏览器查看页（自动刷新，可按设备 ID 过滤；需带 key）。
    static let viewURL =
        "https://wbapp-k1gn38ysjq7qzqdpcsxy1b.app.workbuddy.host/?sharecode=BOOXESOP6L&key=dc34222c60899c4659bb2403e6b5a210"

    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "logUploadEnabled") }
    }
    @Published var uploadURL: String {
        didSet { UserDefaults.standard.set(uploadURL, forKey: "logUploadURL") }
    }
    @Published private(set) var uploadedCount = 0
    @Published private(set) var lastUploadError: String?

    private var pending: [[String: Any]] = []
    private let deviceID: String
    private var flushTimer: Timer?

    init() {
        let d = UserDefaults.standard
        enabled = d.object(forKey: "logUploadEnabled") as? Bool ?? true
        // 迁移：b21 存的旧默认地址不带访问密钥，会被服务端 403；凡无 key 一律重置为新默认
        let stored = d.string(forKey: "logUploadURL")
        uploadURL = (stored?.contains("key=") == true) ? stored! : Self.defaultUploadURL
        if let id = d.string(forKey: "logUploadDeviceId"), !id.isEmpty {
            deviceID = id
        } else {
            let id = String(UUID().uuidString.prefix(8)).lowercased()
            d.set(id, forKey: "logUploadDeviceId")
            deviceID = id
        }
        startTimer()
    }

    var deviceIDForDisplay: String { deviceID }

    /// 追加一行待上传日志（本地 diagnostics 的镜像）。
    func enqueue(_ message: String) {
        guard enabled else { return }
        pending.append([
            "t": Int64(Date().timeIntervalSince1970 * 1000),
            "msg": String(message.prefix(1500)),
        ])
        if pending.count > 300 { pending.removeFirst(pending.count - 300) }
    }

    /// 立即冲刷待上传批次（定时器每 3 秒也会调一次）。
    func flush() {
        guard enabled, !pending.isEmpty, let url = URL(string: uploadURL) else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        let payload: [String: Any] = [
            "deviceId": deviceID,
            "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            "lines": batch,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.lastUploadError = error.localizedDescription
                } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    self.lastUploadError = "HTTP \(http.statusCode)"
                } else {
                    self.lastUploadError = nil
                    self.uploadedCount += batch.count
                }
            }
        }.resume()
    }

    private func startTimer() {
        flushTimer?.invalidate()
        flushTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.flush() }
        }
    }
}

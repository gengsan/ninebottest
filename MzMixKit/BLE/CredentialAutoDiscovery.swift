import Foundation

/// 连接后「自动分析凭证」引擎（v1.1.5）。
///
/// 设计原则——绝不猜错保存：
/// 1. 只从公开可观测数据推导：GATT 名（14B SN）、广播 manufacturer data、BLE identifier。
/// 2. 每条候选凭证都用车机自发加密帧的 CBC-MAC 做密码学验证；MIC 通过才算命中。
/// 3. 命中才写 Keychain；未命中明确记录缺什么，不写任何东西、不破坏已有凭证。
///
/// 可自动恢复的边界（协议/实车实证，见 V3_PROTOCOL_NOTES.md）：
/// - SN：100% 来自 GATT 名（0WDAB2416J4314 即 14B SN）。
/// - appEnc：仅当它是默认值 / 公开派生值（空、SN 变体、常见默认口令、UUID 等）时
///   本引擎能自动命中。九号云端下发的随机绑定密钥属高熵秘密，本地任何算法都推不出，
///   必须从官方 App 绑定数据导出——此时引擎会如实说明，不会伪造成功。
@MainActor
final class CredentialAutoDiscovery {
    /// 命中结果。
    struct Result {
        let credentials: NinebotBLECredentials
        /// 命中的 SHA1 拼接候选下标（A~E），持久化后可跳过 A/B。
        let keyCandidateIndex: Int
        /// 命中路径说明（进诊断日志，不含密钥明文）。
        let method: String
    }

    /// 连接期可观测数据。
    struct Observation {
        var gattName: String = ""
        var explicitSN: String = ""
        var manufacturerData: [UInt8] = []
        var bleIdentifier: String = ""
    }

    var eventLog: ((String) -> Void)?

    /// 缓存的车机自发加密帧（连接期持续喂入）。
    private var capturedFrames: [[UInt8]] = []
    private static let maxFrames = 8
    /// 已经完整分析过一轮（避免每个通知都重跑字典）。
    private var lastAnalyzedFrameCount = 0

    /// 车机每来一帧就喂进来；只保留 counter 非 0 的加密帧（明文帧无 MIC 可验）。
    func observe(frame: [UInt8]) {
        guard frame.count >= 13, frame[0] == 0x5A, frame[1] == 0xA5 else { return }
        let c = (UInt16(frame[frame.count - 2]) << 8) | UInt16(frame[frame.count - 1])
        guard c != 0 else { return }
        if !capturedFrames.contains(frame) {
            if capturedFrames.count >= Self.maxFrames { capturedFrames.removeFirst() }
            capturedFrames.append(frame)
        }
    }

    var frameCount: Int { capturedFrames.count }

    /// 有新帧且尚未分析过才运行，返回命中结果。
    func discoverIfNeeded(observation: Observation) -> Result? {
        guard capturedFrames.count > lastAnalyzedFrameCount else { return nil }
        lastAnalyzedFrameCount = capturedFrames.count
        return discover(observation: observation)
    }

    /// 强制重新分析（设置页手动触发 / 观测数据更新后）。
    func discover(observation: Observation) -> Result? {
        let sns = Self.snCandidates(observation)
        let encs = Self.appEncCandidates(observation)
        guard !sns.isEmpty else {
            eventLog?("自动分析凭证失败：拿不到 SN（GATT 名为空）")
            return nil
        }
        eventLog?("自动分析凭证开始：\(sns.count) SN × \(encs.count) appEnc × 5 派生，\(capturedFrames.count) 帧 MIC 验证…")
        guard !capturedFrames.isEmpty else {
            eventLog?("自动分析凭证等待中：车机还没推加密帧（请点亮仪表 / 拧电门唤醒）")
            return nil
        }

        var tested = 0
        // 路径 1：SN + appEnc 的 SHA1 拼接候选（A~E）——需要 appEnc 恰为默认/派生值。
        for sn in sns {
            for enc in encs {
                let keys = V3KeyDerivation.candidates(serialNumber: sn, appEnc: enc)
                    .map { V3KeyDerivation.digest($0) }
                for (idx, key) in keys.enumerated() {
                    for frame in capturedFrames {
                        tested += 1
                        guard V3SessionCipher.verifyCapturedFrame(frame, key: key) else { continue }
                        let creds = NinebotBLECredentials(
                            deviceName: observation.gattName,
                            appEncInput: enc,
                            serialNumber: sn)
                        let method = "SN=\(sn) · appEnc=\(Self.mask(enc)) · SHA1 派生候选 \(idx)"
                        eventLog?("凭证自动分析命中：\(method)（\(tested) 次 MIC 校验）→ 写 Keychain，下次连接直接复用")
                        return Result(credentials: creds, keyCandidateIndex: idx, method: method)
                    }
                }
            }
        }
        // 路径 2：Ninebot 经典默认密钥（MD5({2,4}‖设备标识)），免官方 App 绑定的入口。
        // 只在车机仍是出厂/默认密钥时命中；已绑定过官方 App 的车机会换成派生密钥，此路径落空。
        for sn in sns {
            for key in V3KeyDerivation.defaultKeyCandidates(deviceName: sn) {
                for frame in capturedFrames {
                    tested += 1
                    guard V3SessionCipher.verifyCapturedFrame(frame, key: key) else { continue }
                    let hex = key.map { String(format: "%02X", $0) }.joined()
                    let creds = NinebotBLECredentials(
                        deviceName: observation.gattName,
                        appEncInput: "",
                        serialNumber: sn,
                        rawAESKeyHex: hex)
                    let method = "SN=\(sn) · 默认密钥 MD5({2,4}‖标识) = \(Self.mask(hex))"
                    eventLog?("凭证自动分析命中：\(method)（\(tested) 次 MIC 校验）→ 原始 key 写 Keychain，下次直接复用")
                    return Result(credentials: creds, keyCandidateIndex: 0, method: method)
                }
            }
        }
        eventLog?("自动分析未命中（\(tested) 次 MIC）：SN 已自动取到，但密钥不是默认值 / 公开派生值——车机已绑定官方 App 的高熵密钥，本机 BLE 无法推出。请从官方九号 App 导出 appEnc 填入设置页（或继续备份提取）。")
        return nil
    }

    /// 连接断开后清空帧缓存，但保留"已分析"计数由调用方 reset() 处理。
    func resetFrames() {
        capturedFrames.removeAll(keepingCapacity: true)
        lastAnalyzedFrameCount = 0
    }

    // MARK: - 候选生成

    private static func snCandidates(_ o: Observation) -> [String] {
        var out: [String] = []
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, !out.contains(t) { out.append(t) }
        }
        add(o.explicitSN)
        add(o.gattName)
        // 部分固件 GATT 名带前后缀，取纯字母数字子串
        let alnum = o.gattName.filter { $0.isLetter || $0.isNumber }
        add(alnum)
        return out
    }

    private static func appEncCandidates(_ o: Observation) -> [String] {
        var out: [String] = []
        func add(_ s: String) {
            if !out.contains(s) { out.append(s) }
        }
        // 1) 空 / 常见默认口令
        add("")
        for d in ["0000000000000000", "1234567812345678", "00000000", "12345678",
                  "0000", "1234", "ninebot", "segway", "Ninebot", "Segway",
                  "NINEBOT", "SEGWAY"] { add(d) }
        // 2) SN / GATT 名变体
        let sn = o.explicitSN.isEmpty ? o.gattName : o.explicitSN
        add(sn)
        add(String(sn.reversed()))
        add(sn.lowercased())
        add(sn.uppercased())
        // 3) 广播 manufacturer data（hex 大小写两种）
        let mfgHex = o.manufacturerData.map { String(format: "%02X", $0) }.joined()
        if !mfgHex.isEmpty { add(mfgHex); add(mfgHex.lowercased()) }
        // 4) BLE identifier 去横线（32 hex，前 16 作 ASCII）
        let uuidHex = o.bleIdentifier.replacingOccurrences(of: "-", with: "")
        if !uuidHex.isEmpty { add(uuidHex); add(uuidHex.lowercased()) }
        return Array(out.prefix(40))
    }

    /// 日志脱敏：只留首尾各 2 字符。
    private static func mask(_ s: String) -> String {
        guard s.count > 4 else { return "****" }
        return String(s.prefix(2)) + "…" + String(s.suffix(2))
    }
}

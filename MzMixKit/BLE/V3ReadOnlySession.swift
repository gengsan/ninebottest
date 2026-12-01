import Foundation

/// V3 只读会话。对齐 IPA 的 `NinebotV3ReadOnlySession`（13 方法，版本间未变）。
///
/// 安全取向与 IPA 一致：**默认只读**，唯一允许的写入是握手本身（SET_PWD）
/// 与 TFT 开屏指令（本轮投屏未实现，故不写）。
///
/// 流程（实车 B 级证据）：
/// 1. INIT：命中车机 0x5B 应答
/// 2. AUTH：用 V3SessionCipher 构造 0x60 0x65 认证帧
/// 3. SET_PWD + 5D 01 三段式：零按键完成免确认
/// 4. READ：按 VehicleProfile 的寄存器表轮询
@MainActor
final class V3ReadOnlySession {
    enum State: String {
        case idle, initSent, authing, pwdSent, ready, failed
    }

    private(set) var state: State = .idle
    private let profile: NinebotVehicleProfile
    private var cipher: V3SessionCipher?
    private let credentials: NinebotBLECredentials?
    private var onSend: (([UInt8]) -> Void)?
    /// 过程日志（解密失败、握手超时、明文应答等），供 UI 直接展示。
    /// 2026-11-30 新增：此前解密失败/无凭证全部静默，「连接后无数据」无从排查。
    var eventLog: ((String) -> Void)?
    /// 成功解密后的明文回调 (board, register, data)，供寄存器探测与写回读验证。
    var onPlainText: ((UInt8, UInt8, [UInt8]) -> Void)?
    private var micFailures = 0
    /// TimingConfig.standard 实证 maxConsecutiveMACErrors=2：连续 2 次 MIC 失败触发候选 A/B。
    private static let micRetryThreshold = 2
    private var framesSeen = 0

    init(profile: NinebotVehicleProfile = .mzMix2024,
         credentials: NinebotBLECredentials?) {
        self.profile = profile
        self.credentials = credentials
    }

    func attach(send: @escaping ([UInt8]) -> Void) {
        onSend = send
    }

    /// 开始握手。
    ///
    /// 实证（v1.4.1 IPA）：0x6005 认证请求由 `build60056` 构造，内部走
    /// AES-128-CCM（tag=16、SN 作 AAD）；应答 0x6006 载荷为 TLV tag 0x18。
    /// 注意：**SET_PWD / 5D 01 在 IPA 的 V3 路径中未找到实证**，
    /// 三段式的第一段保留INIT探测（来自实车 B 级证据），但逐字节布局需抓包校准。
    func startHandshake() {
        guard let credentials else {
            state = .failed
            eventLog?("未配置蓝牙凭证（车辆 SN / appEnc）：握手未开始。请到设置页填入凭证后重连")
            return
        }
        // 握手超时看门狗（TimingConfig.standard 实证 authTimeout=5.0）
        // v1.1.6 修复死锁：零应答时原先只能等帧才能试解候选，而车机正因首帧 key 不对才沉默。
        // 现在超时后主动逐个候选重发 0x6005，不再依赖"先收到帧"这个前提。
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.state != .ready, self.state != .idle else { return }
            if self.framesSeen == 0 {
                self.eventLog?("握手 5 秒零应答（状态 \(self.state.rawValue)）：无帧可试解，启动候选轮转重发 0x6005")
                await self.rotateAuthCandidates()
            } else {
                self.eventLog?("握手 5 秒无应答（状态 \(self.state.rawValue)，已收到 \(self.framesSeen) 帧）：请把诊断页的 RX/帧 hex 日志发回来校准")
            }
        }
        eventLog?("本次握手凭证指纹：\(credentials.fingerprint)")
        state = .initSent
        // 1) INIT 探测帧（实车证据；非 IPA 实证）——board 0x01 / cmd 0x5B
        send([0x5A, 0xA5, 0x04, 0x00, profile.bleBoard, 0x5B, 0x00, 0x00, 0x00, 0x00])

        // 密钥派生：serialNumber + appEnc（SHA1，拼接顺序见 V3KeyDerivation）
        cipher = V3SessionCipher(serialNumber: credentials.serialNumber,
                                 appEnc: credentials.appEncInput,
                                 rawAESKeyHex: credentials.rawAESKeyHex)
        state = .authing
        // 2) 认证请求 0x6005（实证命令号；逐字节布局待抓包校准）
        let auth = cipher!.encryptRead(board: profile.bleBoard, register: 0x60, readLength: 0x05)
        send(auth.wire)
        eventLog?("握手帧已发出：INIT 0x5B + 认证 0x6005（counter=\(auth.counter)，密钥候选 \(cipher!.candidateLabel)，\(V3KeyDerivation.savedCandidateIndex == 0 ? "默认" : "已锁定")）")
    }

    /// 收到一帧后推进状态机，返回解码出的遥测键值（握手帧返回空）。
    func handle(frame: [UInt8]) -> [TelemetryFieldUpdate] {
        framesSeen += 1
        // 明文 V1 帧（INIT 0x5B 应答等）：不走解密，仅记录
        if frame.count >= 6, frame[5] == 0x5B {
            eventLog?("收到明文 0x5B INIT 应答（\(frame.count)B）：车机对探测有回应")
            return []
        }
        guard let cipher else { return [] }

        // 解密当前帧；MIC 连续失败达阈值时自动试解全部候选 key。
        // 车机应答帧自带 counter，解密不依赖本地发送链，故可用同一帧反复试。
        let plain: [UInt8]
        do {
            plain = try cipher.decryptFrame(frame)
            micFailures = 0
        } catch {
            micFailures += 1
            let hex = frame.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
            eventLog?("解密失败(第\(micFailures)次)：\(error.localizedDescription) · 帧[\(frame.count)B] \(hex)")

            guard error is V3SessionCipher.V3Error, micFailures >= Self.micRetryThreshold else {
                return []
            }
            // 当前帧试解全部候选（优先从当前 active 轮转）
            guard let hit = cipher.probeCandidate(for: frame) else {
                eventLog?("A/B 失败：全部 \(cipher.candidateCount) 个 SHA1 拼接候选对本帧均 MIC 不符——key 派生以外的环节（0x6005 布局 / counter 起点 / SN 取值）需抓包校准")
                return []
            }
            if hit == cipher.activeCandidateIndex {
                // 已锁定候选仍失败 → 不是 key 问题，避免反复刷日志
                if micFailures == Self.micRetryThreshold {
                    eventLog?("已锁定候选 \(cipher.candidateLabel) 仍 MIC 失败：请抓 RX 帧 hex 校准帧布局（非 key 派生问题）")
                }
                return []
            }
            let from = cipher.candidateLabel
            cipher.lockCandidate(hit)
            V3KeyDerivation.savedCandidateIndex = hit
            micFailures = 0
            eventLog?("A/B 命中候选 \(cipher.candidateId(at: hit))：由 [\(from)] → [\(cipher.candidateLabel)]，已锁定并持久化；counter 链保持 \(cipher.currentCounter) 不重发握手")
            guard let recovered = try? cipher.decryptFrame(frame) else { return [] }
            eventLog?("用命中候选重解本帧成功（\(recovered.count)B），继续握手")
            plain = recovered
        }
        // 明文结构：board, cmd, register, len, data...
        if plain.count >= 4 {
            onPlainText?(plain[0], plain[2], Array(plain[4...]))
        }

        if state == .authing {
            state = .pwdSent
            // 3) SET_PWD 回落（IPA 无实证，保留实车已知流程；如握手失败先关掉这段）
            let pwd = cipher.encryptRead(board: profile.bleBoard, register: 0x5D, readLength: 0x01)
            send(pwd.wire)
            return []
        }
        if state == .pwdSent {
            state = .ready
            return decode(plain)
        }
        // ready 状态下直接解常规轮询应答
        return decode(plain)
    }

    /// 零应答时主动轮转全部 SHA1 候选，逐个重发 0x6005。
    /// 车机一旦应答（握手推进 / 收到加密帧），probeCandidate 会锁定正确候选；
    /// 若某候选重发后车机回帧，handle() 的 MIC 试解链会接管并停止轮转。
    private func rotateAuthCandidates() async {
        guard let cipher else { return }
        // 原始 key（自动发现命中 MD5 默认密钥）不走 SHA1 派生，无需轮转。
        if credentials?.rawAESKeyHex != nil {
            eventLog?("使用已验证的原始 AES key，跳过候选轮转")
            return
        }
        let total = cipher.candidateCount
        guard total > 1 else { return }
        // 从当前候选的下一个开始，把全部候选都试一遍（含当前，最后兜底）。
        let start = cipher.activeCandidateIndex
        for step in 1..<total {
            guard state == .authing, framesSeen == 0 else {
                eventLog?("候选轮转中止：车机已开始应答（已收 \(framesSeen) 帧 / 状态 \(state.rawValue)）")
                return
            }
            let idx = (start + step) % total
            guard let frame = cipher.reauthFrame(usingCandidate: idx,
                                                 board: profile.bleBoard,
                                                 register: 0x60, readLength: 0x05) else { continue }
            eventLog?("候选轮转 \(step)/\(total-1)：用 [\(cipher.candidateId(at: idx))] 重发 0x6005（counter=\(frame.counter)）")
            send(frame.wire)
            // 给车机约 1.2 秒应答窗口；收帧后 handle() 会推进状态并让本循环下一轮停下。
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        if state == .authing, framesSeen == 0 {
            eventLog?("全部 \(total) 个 SHA1 候选重发 0x6005 均零应答：key 派生拼接顺序不是唯一瓶颈，需核对 0x6005 帧布局 / counter 起点 / SN 取值，或确认仪表已点亮")
        }
    }

    /// 构建下一次寄存器读请求，交给传输层发送。
    func nextRead(for field: NinebotTelemetryField) -> [UInt8]? {
        guard state == .ready, let cipher, let spec = profile.spec(for: field) else { return nil }
        return cipher.encryptRead(board: spec.board,
                                  register: spec.register,
                                  readLength: spec.length).wire
    }

    /// 构建任意寄存器读请求（探测/写回读验证用）。
    func buildRead(board: UInt8, register: UInt8, length: UInt8 = 2) -> [UInt8]? {
        guard state == .ready, let cipher else { return nil }
        return cipher.encryptRead(board: board, register: register, readLength: length).wire
    }

    /// 构建写寄存器请求（cmd 0x02，小端 u16 由调用方编码）。
    /// 写入结果必须由调用方回读验证，本方法只负责组帧发送。
    func buildWrite(board: UInt8, register: UInt8, data: [UInt8]) -> [UInt8]? {
        guard state == .ready, let cipher else { return nil }
        return cipher.encryptWrite(board: board, register: register, data: data).wire
    }

    var isReady: Bool { state == .ready }

    private func send(_ bytes: [UInt8]) {
        onSend?(bytes)
    }

    private func decode(_ payload: [UInt8]) -> [TelemetryFieldUpdate] {
        // 明文格式：board, cmd, register, len, data...
        guard payload.count >= 5 else { return [] }
        // 写应答（cmd 0x02）：车机确认写入，不算遥测。
        if payload[1] == 0x02 {
            let hex = payload.dropFirst(4).prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
            eventLog?(String(format: "写应答：板 0x%02X 寄 0x%02X ack（data \(hex)）", payload[0], payload[2]))
            return []
        }
        let board = payload[0]
        let register = payload[2]
        let data = Array(payload[4...])

        func value(spec: NinebotRegisterSpec) -> Double? {
            guard data.count >= Int(spec.length) else { return nil }
            let raw = spec.littleEndian
                ? data.enumerated().reduce(0) { $0 + Int($1.element) << (8 * $1.offset) }
                : data.reduce(0) { $0 * 256 + Int($1) }
            return Double(raw) * spec.scale
        }

        var updates: [TelemetryFieldUpdate] = []
        if register == profile.speedReg.register {
            if let v = value(spec: profile.speedReg) {
                updates.append(.speedKmh(v))
            }
        } else if register == profile.batteryReg.register {
            if let v = value(spec: profile.batteryReg) {
                updates.append(.batteryPercent(Int(v.rounded())))
            }
        } else if register == profile.powerReg.register {
            if let v = value(spec: profile.powerReg) {
                updates.append(.powerWatts(v))
            }
        } else if register == profile.voltageReg.register {
            if let v = value(spec: profile.voltageReg) {
                updates.append(.voltage(v))
            }
        } else if register == profile.estimatedRangeReg.register {
            if let v = value(spec: profile.estimatedRangeReg) {
                updates.append(.rangeKm(v))
            }
        }
        _ = board
        return updates
    }
}

enum TelemetryFieldUpdate {
    case speedKmh(Double)
    case batteryPercent(Int)
    case powerWatts(Double)
    case voltage(Double)
    case rangeKm(Double)
}

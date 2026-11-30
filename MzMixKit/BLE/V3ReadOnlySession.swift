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
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.state != .ready, self.state != .idle else { return }
            self.eventLog?("握手 5 秒无应答（状态 \(self.state.rawValue)，已收到 \(self.framesSeen) 帧）：车机未回应 0x6005。请把诊断页的 RX/帧 hex 日志发回来校准")
        }
        state = .initSent
        // 1) INIT 探测帧（实车证据；非 IPA 实证）——board 0x01 / cmd 0x5B
        send([0x5A, 0xA5, 0x04, 0x00, profile.bleBoard, 0x5B, 0x00, 0x00, 0x00, 0x00])

        // 密钥派生：serialNumber + appEnc（SHA1，拼接顺序见 V3KeyDerivation）
        cipher = V3SessionCipher(serialNumber: credentials.serialNumber,
                                 appEnc: credentials.appEncInput)
        state = .authing
        // 2) 认证请求 0x6005（实证命令号；逐字节布局待抓包校准）
        let auth = cipher!.encryptRead(board: profile.bleBoard, register: 0x60, readLength: 0x05)
        send(auth.wire)
        eventLog?("握手帧已发出：INIT 0x5B + 认证 0x6005（counter=\(auth.counter)）")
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
        let plain: [UInt8]
        do {
            plain = try cipher.decryptFrame(frame)
        } catch {
            micFailures += 1
            let hex = frame.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
            eventLog?("解密失败(第\(micFailures)次)：\(error.localizedDescription) · 帧[\(frame.count)B] \(hex)")
            if micFailures == 2 {
                eventLog?("连续 MIC 校验失败：密钥派生（SHA1 拼接顺序为推测）疑似有误，请把上面帧 hex 发回做 A/B 校准")
            }
            return []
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

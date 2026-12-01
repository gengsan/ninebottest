import Foundation
import CommonCrypto
import Security

// MARK: - 老协议（NinebotCrypto）自动配对会话
//
// 目标：凭证不再依赖用户从官方 App 导出。App 自己生成 16B appKey，
// 走车机三段式注册 0x5B(INIT) → 0x5C(PING+appKey) → 0x5D(PAIR+SN)，
// 成功后车机把 appKey 记进配对表，下次连接直接复用，无需用户介入。
//
// 协议来源：.tools/ref/miauth_nbcrypto.py（NinebotCrypto 的 Python 移植）与
// .tools/ref/transport.py（ownbee HA 集成，真车验证），均与本项目同 NUS 服务
// （写 6E400002 / 通知 6E400003）。历史会话 2026-11-20 已在实车解出 bleKey + SN。
//
// 帧格式：明文 5A A5 [len] [src] [dst] [cmd] [idx] [data…]；
// 线上 = 前 3B 明文 + 密文(len+4) + 6B 尾(crc4/it2/0) → 总长 = len + 13。

/// 老协议明文包（解密之后的结构）。
struct LegacyPacket {
    var source: UInt8
    var target: UInt8
    var command: UInt8
    var index: UInt8
    var data: [UInt8]

    static func parse(_ bytes: [UInt8]) -> LegacyPacket? {
        guard bytes.count >= 7, bytes[0] == 0x5A, bytes[1] == 0xA5 else { return nil }
        let payloadLen = Int(bytes[2])
        guard bytes.count >= 7 + payloadLen else { return nil }
        return LegacyPacket(source: bytes[3], target: bytes[4], command: bytes[5],
                            index: bytes[6], data: Array(bytes[7..<(7 + payloadLen)]))
    }

    func packed() -> [UInt8] {
        [0x5A, 0xA5, UInt8(data.count), source, target, command, index] + data
    }
}

/// NinebotCrypto 加密原语（SHA1 三段密钥演进 + AES-128-ECB 流 + CRC）。
/// 逐行对齐 .tools/ref/miauth_nbcrypto.py，保证与官方 App / ownbee 互通。
final class LegacyNbCrypto {
    private static let fwData: [UInt8] = [
        0x97, 0xCF, 0xB8, 0x02, 0x84, 0x41, 0x43, 0xDE,
        0x56, 0x00, 0x2B, 0x3B, 0x34, 0x78, 0x0A, 0x5D,
    ]

    private var name: [UInt8] = []
    private var bleData: [UInt8]? = nil
    private var appData: [UInt8]? = nil
    private var sha1Key: [UInt8] = []
    /// 双向 counter：发送时 ++，接收时从应答末 2B 覆盖。
    var it: UInt32 = 0
    /// 最近一次 decrypt 的明文（含 3B 头），供配对层诊断"解出来但非 5AA5 包"。
    var lastDecrypted: [UInt8] = []

    func setName(_ n: String) {
        name = Self.pad16(Array(n.utf8))
        sha1Key = Self.sha1Key(name, Self.fwData)
    }

    func setBleData(_ ble: [UInt8]) {
        bleData = ble
        sha1Key = Self.sha1Key(name, ble)
    }

    func setAppData(_ app: [UInt8]) {
        appData = app
        if let ble = bleData { sha1Key = Self.sha1Key(app, ble) }
    }

    private func genAesData() -> [UInt8] {
        var d = [UInt8](repeating: 0, count: 16)
        d[0] = 1
        d[1] = UInt8((it & 0xFF000000) >> 24)
        d[2] = UInt8((it & 0x00FF0000) >> 16)
        d[3] = UInt8((it & 0x0000FF00) >> 8)
        d[4] = UInt8(it & 0x000000FF)
        if let ble = bleData {
            for i in 0..<8 { d[5 + i] = ble[i] }
        }
        d[15] = 0
        return d
    }

    /// 加密一帧明文包，返回线上字节（总长 = 明文长度 + 6）。
    func encrypt(_ frame: [UInt8]) -> [UInt8] {
        let head = Array(frame.prefix(3))
        let payload = Array(frame.dropFirst(3))
        var result = head

        if it == 0 || bleData == nil {
            // 首帧（INIT）：crc_first + 固定 FW_DATA 流
            let crc = Self.crcFirst(payload)
            let enc = Self.cryptoNext(payload, key: sha1Key, aesData: nil)
            result += enc
            result += [0, 0, crc[0], crc[1], 0, 0]
        } else {
            it += 1
            var aes = genAesData()
            let enc = Self.cryptoNext(payload, key: sha1Key, aesData: aes)
            result += enc
            var crcAes = aes
            crcAes[0] = 0x59
            crcAes[15] = UInt8(payload.count & 0xFF)
            let crc = Self.crcNext(frame, key: sha1Key, aesData: &crcAes)
            result += Array(crc.prefix(4))
            result += [UInt8((it & 0xFF00) >> 8), UInt8(it & 0x00FF)]
        }
        return result
    }

    /// 解密线上帧，返回明文包；同时更新 it。
    func decrypt(_ wire: [UInt8]) -> [UInt8]? {
        guard wire.count >= 9 else { return nil }
        let head = Array(wire.prefix(3))
        let payloadLen = wire.count - 9
        let payload = Array(wire[3..<(3 + payloadLen)])
        let counter = (UInt32(wire[wire.count - 2]) << 8) | UInt32(wire[wire.count - 1])
        it = counter

        let dec: [UInt8]
        if counter == 0 || bleData == nil {
            dec = Self.cryptoNext(payload, key: sha1Key, aesData: nil)
        } else {
            var aes = genAesData()
            dec = Self.cryptoNext(payload, key: sha1Key, aesData: aes)
        }
        lastDecrypted = head + dec
        return lastDecrypted
    }

    // MARK: 原语

    private static func pad16(_ src: [UInt8]) -> [UInt8] {
        var out = Array(src.prefix(16))
        if out.count < 16 { out += [UInt8](repeating: 0, count: 16 - out.count) }
        return out
    }

    private static func sha1Key(_ b1: [UInt8], _ b2: [UInt8]) -> [UInt8] {
        let data = pad16(b1) + pad16(b2)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_SHA1(buffer.baseAddress, CC_LONG(data.count), &digest)
        }
        return Array(digest.prefix(16))
    }

    private static func aesEcb(_ block: [UInt8], key: [UInt8]) -> [UInt8] {
        var input = Array(block.prefix(16))
        if input.count < 16 { input += [UInt8](repeating: 0, count: 16 - input.count) }
        var keyBytes = Array(key.prefix(16))
        if keyBytes.count < 16 { keyBytes += [UInt8](repeating: 0, count: 16 - keyBytes.count) }
        var out = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        var outLength = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionECBMode),
                             keyBytes, keyBytes.count, nil,
                             input, input.count, &out, out.count, &outLength)
        return status == kCCSuccess ? Array(out.prefix(outLength)) : [UInt8](repeating: 0, count: 16)
    }

    private static func xor(_ a: [UInt8], _ b: [UInt8], _ count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        for i in 0..<count { out[i] = a[i] ^ b[i] }
        return out
    }

    /// CRC-first：~sum(payload) 的低 16 位（小端）。
    private static func crcFirst(_ payload: [UInt8]) -> [UInt8] {
        let sum = payload.reduce(0) { Int($0) + Int($1) }
        let crc = ~sum
        return [UInt8(truncatingIfNeeded: crc), UInt8(truncatingIfNeeded: crc >> 8)]
    }

    /// 流加密：每块 AES(key, aesData with [15]++)，与 payload 异或。
    /// v1.2.3 关键修复：参考实现 `miauth_nbcrypto.py::crypto_next` 是**先**把 aesData[15] 加 1、
    /// **再**做 AES；旧代码先用 [15]=0 加密、事后才 ++，导致所有 counter>0 的帧（包括车机回的
    /// 5D 01）用错 keystream，实车已配对成功却被解成乱码「cmd=CF/06/A8」。
    private static func cryptoNext(_ input: [UInt8], key: [UInt8], aesData: [UInt8]?) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: input.count)
        var local = aesData
        var offset = 0
        while offset < input.count {
            let n = min(16, input.count - offset)
            if local != nil { local![15] &+= 1 }
            let block = aesEcb(local ?? fwData, key: key)
            var src = [UInt8](repeating: 0, count: 16)
            for i in 0..<n { src[i] = input[offset + i] }
            let x = xor(src, block, 16)
            for i in 0..<n { out[offset + i] = x[i] }
            offset += n
        }
        return out
    }

    /// CRC-next：CBC-MAC 变体，输入含 3B 明文头。
    private static func crcNext(_ frame: [UInt8], key: [UInt8], aesData: inout [UInt8]) -> [UInt8] {
        var xor2 = aesEcb(aesData, key: key)
        var src = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(3, frame.count) { src[i] = frame[i] }
        xor2 = aesEcb(xor(xor2, src, 16), key: key)

        var offset = 3
        while offset < frame.count {
            let n = min(16, frame.count - offset)
            src = [UInt8](repeating: 0, count: 16)
            for i in 0..<n { src[i] = frame[offset + i] }
            xor2 = aesEcb(xor(src, xor2, 16), key: key)
            offset += n
        }
        var tail = aesData
        tail[0] = 1
        tail[15] = 0
        let last = aesEcb(tail, key: key)
        return xor(Array(last.prefix(4)), xor2, 4)
    }
}

/// 自动配对状态机：无凭证时启动，成功后把 appKey/bleKey/SN 交给调用方存 Keychain。
@MainActor
final class LegacyPairingSession {
    enum Phase: String {
        case idle, initial, registering, confirming, done, failed
    }

    struct Result {
        let serial: String
        let bleKeyHex: String
        let appKeyHex: String
        let registered: Bool
    }

    var eventLog: ((String) -> Void)?
    var onSendFrame: (([UInt8]) -> Void)?
    var onSuccess: ((Result) -> Void)?
    var onFailure: (() -> Void)?
    /// v1.2.2：阶段变化回调，供 UI 在「需要按一次车机电源键」的准确时机弹出明确提示。
    var onPhaseChange: ((Phase) -> Void)?

    private(set) var phase: Phase = .idle
    private var crypto = LegacyNbCrypto()
    private var rxBuffer: [UInt8] = []
    private var appKey: [UInt8] = []
    private var serial: [UInt8] = []
    private var bleKey: [UInt8] = []
    private var deviceName: String = ""
    private var registerTicks = 0
    private var timer: Timer?
    private let maxTicks = 18   // 4 种寻址 × 4 轮 + 按键窗口

    /// 车机寻址实证（2026-12-01 由 b35 历史帧解出）：车机主动推的 INIT 应答明文
    /// `5A A5 1E 04 3E 5B 01 …` → source=04 target=3E cmd=5B idx=1；
    /// 而标准 Ninebot 参考实现用 3D(PC)→21(ES_BLE)。b43 写死 3D→21 导致 28 次 INIT 零应答。
    /// 这台 2024 Mz MIX 具体吃哪套未知 → 逐轮轮询全部候选，一次实车覆盖，不再赌单一寻址。
    private struct AddressVariant {
        let source: UInt8
        let target: UInt8
        let index: UInt8
        let label: String
    }

    private static let addressVariants: [AddressVariant] = [
        AddressVariant(source: 0x04, target: 0x3E, index: 0, label: "04→3E/0"),  // 车机实证帧同寻址
        AddressVariant(source: 0x3E, target: 0x04, index: 0, label: "3E→04/0"),  // 反向（App→车机）
        AddressVariant(source: 0x3D, target: 0x21, index: 0, label: "3D→21/0"),  // 标准 Ninebot
        AddressVariant(source: 0x04, target: 0x3E, index: 1, label: "04→3E/1"),  // 实证 idx=1
    ]
    private var activeVariant = 0
    /// v1.2.0：注册降频——每次 tick 只发一帧，5C/5D 交替，避免连发打满 iOS 写缓冲导致 canSend 死锁。
    private var registrationSend5D = false

    /// 用户接受一次按键：注册阶段每 1 秒发一组注册帧，按键后车机回 5C 01。
    func start(deviceName: String) {
        stop()
        self.deviceName = deviceName
        self.appKey = Self.randomBytes(16)
        self.serial = []
        self.bleKey = []
        self.registerTicks = 0
        self.activeVariant = 0
        self.registrationSend5D = false
        setPhase(.initial)
        self.rxBuffer.removeAll()
        crypto = LegacyNbCrypto()
        crypto.setName(deviceName)

        log("自动配对启动：设备 \(deviceName) · 已生成 16B appKey；INIT 寻址轮询 \(Self.addressVariants.count) 种（首轮 \(Self.addressVariants[0].label)）")
        sendInit()
        scheduleTick()
    }

    /// 用当前寻址变体发 INIT（首帧，it=0 走固定 FW_DATA 密钥流）。
    private func sendInit() {
        let v = Self.addressVariants[activeVariant]
        send(LegacyPacket(source: v.source, target: v.target, command: 0x5B,
                          index: v.index, data: []).packed())
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// 统一入口：阶段变化时通知 UI，避免在 TX/RX 回调里散落界面状态更新。
    private func setPhase(_ newPhase: Phase) {
        guard phase != newPhase else { return }
        phase = newPhase
        onPhaseChange?(newPhase)
    }

    /// 把通知原始字节喂进来；按 5A A5 [len] + len+13 切帧后解密。
    func feed(_ chunk: [UInt8]) {
        rxBuffer += chunk
        while rxBuffer.count >= 3 {
            if rxBuffer[0] != 0x5A || rxBuffer[1] != 0xA5 {
                rxBuffer.removeFirst()
                continue
            }
            let need = Int(rxBuffer[2]) + 13
            guard rxBuffer.count >= need else { break }
            let wire = Array(rxBuffer[0..<need])
            rxBuffer.removeFirst(need)
            // 无论解密成功与否，都记完整 wire（历史上只打 8B 导致无法复盘）
            log("配对 RX wire \(wire.count)B: \(Self.hex(wire))")
            guard let plain = crypto.decrypt(wire), let packet = LegacyPacket.parse(plain) else {
                let plainGuess = crypto.lastDecrypted
                log("配对 RX 解密后非 5AA5 包：plain=\(plainGuess.isEmpty ? "(空)" : Self.hex(plainGuess))")
                continue
            }
            log("配对 RX：src=\(String(format: "%02X", packet.source)) dst=\(String(format: "%02X", packet.target)) cmd=\(String(format: "%02X", packet.command)) idx=\(packet.index) data=\(packet.data.count)B plain=\(Self.hex(plain))")
            handle(packet)
        }
    }

    // MARK: - 状态机

    private func handle(_ packet: LegacyPacket) {
        switch (packet.command, packet.index) {
        case (0x5B, _):
            // INIT 应答：前 16B bleKey，其余为 SN（14B）
            guard packet.data.count >= 16 else {
                log("配对失败：INIT 应答太短（\(packet.data.count)B）")
                fail()
                return
            }
            bleKey = Array(packet.data[0..<16])
            serial = Array(packet.data[16...])
            crypto.setBleData(bleKey)
            let sn = String(decoding: serial.filter { $0 != 0 }, as: UTF8.self)
            log("INIT 成功（命中寻址 \(Self.addressVariants[activeVariant].label)）：bleKey=\(Self.mask(Self.hex(bleKey)))，车机 SN=\(sn.isEmpty ? "(空)" : sn)（INIT idx=\(packet.index)）")
            setPhase(.registering)
            registerTicks = 0
            // v1.2.1：传输层已改 0.15s 节流队列（不再瞬时连发打满缓冲），恢复请求-应答节奏：
            // INIT 应答一到立即发首帧 5C，给用户留出按键窗口，后续 tick 再每秒重发。
            registrationSend5D = false
            sendRegistrationRound()
            scheduleTick()

        case (0x5C, 1):
            // 配对确认：车机接受了我们的 appKey，切 k2 后补 0x5D 落表
            log("5C 01：车机已接受本软件生成的 appKey（无需用户导出凭证）")
            crypto.setAppData(appKey)
            setPhase(.confirming)
            let v = Self.addressVariants[activeVariant]
            send(LegacyPacket(source: v.source, target: v.target, command: 0x5D,
                              index: 0, data: serial).packed())
            scheduleTick()

        case (0x5D, 1):
            log("5D 01：配对落表完成，凭证已由车机记住，下次连接可直接复用")
            succeed()

        case (0x5C, 0):
            log("5C 00：车机仍未记住这把 key（可能需要按一次电源键），继续注册…")

        default:
            log("配对 RX 未处理：cmd=\(String(format: "%02X", packet.command)) idx=\(packet.index)")
        }
    }

    /// v1.2.0：注册降频，每次只发一帧；首帧 always 5C（带 appKey），之后 5C/5D 交替。
    /// b44 旧实现每次 tick 连发 5C+5D 两帧，把 iOS 写缓冲瞬间打满 → canSend 持续 false → 队列死锁。
    private func sendRegistrationRound() {
        let v = Self.addressVariants[activeVariant]
        if registrationSend5D && !serial.isEmpty {
            send(LegacyPacket(source: v.source, target: v.target, command: 0x5D,
                              index: 0, data: serial).packed())
            log("注册帧：5D（SN 确认）")
        } else {
            send(LegacyPacket(source: v.source, target: v.target, command: 0x5C,
                              index: 0, data: appKey).packed())
            log("注册帧：5C（appKey）")
        }
        registrationSend5D.toggle()
    }

    private func scheduleTick() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.tick() }
        }
    }

    private func tick() {
        guard phase == .initial || phase == .registering || phase == .confirming else { return }
        registerTicks += 1
        if registerTicks > maxTicks {
            log("自动配对超时（\(maxTicks)s）：4 种寻址均发出 INIT 但车机无应答。请把完整 RX wire 日志发回，按车机实际应答的 src/dst 校准寻址。")
            fail()
            return
        }
        switch phase {
        case .initial:
            // 每轮换一种寻址：4 种 × 3~4 轮，14 秒内把 04→3E / 3E→04 / 3D→21 全覆盖
            activeVariant = (activeVariant + 1) % Self.addressVariants.count
            sendInit()
            log("INIT 重发 \(registerTicks)/\(maxTicks) · 寻址 \(Self.addressVariants[activeVariant].label)")
        case .registering:
            if registerTicks == 2 {
                log("现在请按一次车机电源键（只需这一次；一车可绑多机，不用解绑官方 App）")
            }
            sendRegistrationRound()
        case .confirming:
            let v = Self.addressVariants[activeVariant]
            send(LegacyPacket(source: v.source, target: v.target, command: 0x5D,
                              index: 0, data: serial).packed())
            log("等待 5D 01 重发 \(registerTicks)/\(maxTicks)")
        default:
            break
        }
    }

    private func succeed() {
        stop()
        setPhase(.done)
        let sn = String(decoding: serial.filter { $0 != 0 }, as: UTF8.self)
        onSuccess?(Result(serial: sn.isEmpty ? deviceName : sn,
                          bleKeyHex: Self.hex(bleKey),
                          appKeyHex: Self.hex(appKey),
                          registered: true))
    }

    private func fail() {
        stop()
        setPhase(.failed)
        onFailure?()
    }

    private func send(_ bytes: [UInt8]) {
        let wire = crypto.encrypt(bytes)
        // v1.2.1：带 it 与完整 wire 尾巴——下轮若车机仍不应答，可据此核对 counter 链是否对齐。
        let tail = wire.suffix(6).map { String(format: "%02X", $0) }.joined()
        log("配对 TX：cmd=\(String(format: "%02X", bytes[5])) idx=\(bytes[6]) it=\(crypto.it) \(wire.count)B \(Self.hex(wire.prefix(8)))…尾[\(tail)]")
        onSendFrame?(wire)
    }

    private func log(_ msg: String) {
        eventLog?("[自动配对] \(msg)")
    }

    private static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return status == errSecSuccess ? bytes : (0..<count).map { _ in UInt8.random(in: 0...255) }
    }

    private static func hex(_ bytes: ArraySlice<UInt8>) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    private static func mask(_ s: String) -> String {
        guard s.count > 4 else { return "****" }
        return String(s.prefix(2)) + "…" + String(s.suffix(2))
    }
}

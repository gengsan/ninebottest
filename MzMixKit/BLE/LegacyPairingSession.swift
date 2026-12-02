import Foundation
import CommonCrypto
import Security

// MARK: - 老协议（NinebotCrypto）自动配对会话 // b57 (v1.2.12)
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

    /// v1.2.7：判断解出的包是否是「合法老协议包」，用于 k1/k2 双试判据。
    /// 解密失败时 magic 头 5AA5 仍是明文会保留，但 cmd/src/dst 会随机化；用已知命令/设备白名单识破乱码。
    static func isPlausible(_ packet: LegacyPacket?) -> Bool {
        guard let p = packet else { return false }
        let knownCommands: Set<UInt8> = [0x01, 0x02, 0x03, 0x04, 0x05, 0x5B, 0x5C, 0x5D]
        let knownDevices: Set<UInt8> = [0x04, 0x20, 0x21, 0x22, 0x3D, 0x3E]
        return knownCommands.contains(p.command) && knownDevices.contains(p.source) && knownDevices.contains(p.target)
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
    /// v1.2.7：当前是否已切到 k2=sha1(appKey,ble)。车机重连落表后会走这条链，仅供诊断日志。
    private(set) var usingAppKeyChain = false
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
        // v1.2.7：INIT 拿到新 bleKey 后密钥链回到 k1=sha1(name,ble)，
        // 若车机已落表需要 k2，由 feed 的确认帧双试命中后再 setAppData 切过去。
        appData = nil
        usingAppKeyChain = false
        sha1Key = Self.sha1Key(name, ble)
    }

    func setAppData(_ app: [UInt8]) {
        appData = app
        usingAppKeyChain = true
        if let ble = bleData { sha1Key = Self.sha1Key(app, ble) }
    }

    /// v1.2.7：用「另一把」密钥临时解同一帧，不改变对象当前 sha1Key/it/密钥链状态。
    /// 用于确认帧 k1/k2 双试：先用当前链解，若非合法包再用另一把试解。
    /// b56：app 传 nil 表示 k1=sha1(name,ble)，传 appKey 表示 k2=sha1(app,ble)——双向双试用。
    /// aesData 只依赖 counter + ble 前 8B（与 key 无关），故两把密钥共用同一 aesData。
    func decryptWithKey(_ wire: [UInt8], app: [UInt8]?) -> [UInt8]? {
        guard let ble = bleData, wire.count >= 9 else { return nil }
        let savedIt = it
        it = (UInt32(wire[wire.count - 2]) << 8) | UInt32(wire[wire.count - 1])
        let aes = genAesData()
        it = savedIt
        let key = app != nil ? Self.sha1Key(app!, ble) : Self.sha1Key(name, ble)
        return Self.decryptWire(wire, key: key, aesData: aes)
    }

    /// b56：用指定密钥链加密一帧（不改变全局 sha1Key），共享同一 counter 链。
    /// app 传 nil 用 k1=sha1(name,ble)，传 appKey 用 k2=sha1(app,ble)。仅用于遥测/扫描（bleData 已就绪）。
    func encryptWithChain(_ frame: [UInt8], app: [UInt8]?) -> [UInt8]? {
        guard let ble = bleData, frame.count >= 3 else { return nil }
        let key = app != nil ? Self.sha1Key(app!, ble) : Self.sha1Key(name, ble)
        it += 1
        var aes = genAesData()
        let payload = Array(frame.dropFirst(3))
        let enc = Self.cryptoNext(payload, key: key, aesData: aes)
        var result = Array(frame.prefix(3)) + enc
        var crcAes = aes
        crcAes[0] = 0x59
        crcAes[15] = UInt8(payload.count & 0xFF)
        let crc = Self.crcNext(frame, key: key, aesData: &crcAes)
        result += Array(crc.prefix(4))
        result += [UInt8((it & 0xFF00) >> 8), UInt8(it & 0x00FF)]
        return result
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
        let counter = (UInt32(wire[wire.count - 2]) << 8) | UInt32(wire[wire.count - 1])
        it = counter
        let plain = Self.decryptWire(wire, key: sha1Key, aesData: bleData == nil ? nil : genAesData())
        lastDecrypted = plain ?? []
        return plain
    }

    /// 静态解密原语：给定密钥与 aesData 解一帧，返回含 3B 头的明文；不触碰实例状态。
    /// aesData=nil 表示 INIT 首帧（counter=0）走 FW_DATA 流。
    private static func decryptWire(_ wire: [UInt8], key: [UInt8], aesData: [UInt8]?) -> [UInt8]? {
        guard wire.count >= 9 else { return nil }
        let head = Array(wire.prefix(3))
        let payloadLen = wire.count - 9
        let payload = Array(wire[3..<(3 + payloadLen)])
        let counter = (UInt32(wire[wire.count - 2]) << 8) | UInt32(wire[wire.count - 1])
        let dec = Self.cryptoNext(payload, key: key, aesData: counter == 0 ? nil : aesData)
        return head + dec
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
        /// v1.2.4：配对成功后不销毁会话，用同一条 k1 加密链继续读寄存器。
        case telemetry
    }

    /// v1.2.4 老协议遥测读规格。b48 实证：5D 01 用 k1=sha1(name, bleKey) 解密，
    /// 参考实现 transport.py 在 5D 01 路径同样不切 k2，故遥测继续用当前 crypto。
    /// 寄存器号来自参考实现真车验证表：Ctrl 0x65 平均速度（x0.1），BMS 0x32 电量%、0x34 电压（x0.01）。
    struct LegacyReadSpec {
        let field: NinebotTelemetryField
        let register: UInt8
        let length: UInt8
        let scale: Double
        /// 目标设备候选：参考实现用 PC(3D)→ES_CONTROL(20)/ES_BATT(22)，
        /// 本车 INIT 实证 BLE 模块自报 04，故 04 也列入候选，逐个试到 READ_ACK 为止。
        let targets: [UInt8]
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
    /// v1.2.4：老协议 READ_ACK 明文回调 (board, register, data)，供探测日志与写回读验证。
    var onPlainText: ((UInt8, UInt8, [UInt8]) -> Void)?
    /// v1.2.4：老协议遥测字段更新，直接喂给 DashboardController.apply()。
    var onTelemetry: (([TelemetryFieldUpdate]) -> Void)?

    private(set) var phase: Phase = .idle
    /// INIT 命中寻址的 source（本车实证 0x3E），READ 帧沿用同一 source。
    private var pairedSource: UInt8 = 0x3E
    /// 遥测轮询规格与进度。
    /// v1.2.8/b53：0x04 提到候选首位——本车 INIT 实证车机自报 src=04，
    /// 而参考实现用 PC(3D)→ES_BLE(21)/ES_CONTROL(20)/ES_BATT(22)，
    /// 2024 款寻址体系整体不同，优先用实证地址 04，避免多轮轮询才试到。
    private static let telemetrySpecs: [LegacyReadSpec] = [
        LegacyReadSpec(field: .speedKmh, register: 0x65, length: 2, scale: 0.1,
                       targets: [0x04, 0x20, 0x21]),
        LegacyReadSpec(field: .batteryPercent, register: 0x32, length: 2, scale: 1,
                       targets: [0x04, 0x22, 0x20]),
        LegacyReadSpec(field: .busVoltage, register: 0x34, length: 2, scale: 0.01,
                       targets: [0x04, 0x22, 0x20]),
    ]
    private var telemetryIndex = 0
    /// 每个寄存器已确认命中的目标板（命中后锁定，不再轮询）。
    private var targetHits: [UInt8: UInt8] = [:]
    private var targetProbeIndex: [UInt8: Int] = [:]

    /// v1.2.9/b54：目标板扫描。b53 证明 READ 帧（加密/CRC/counter/寄存器号）与参考逐字节一致，
    /// 但 0x04 仍零应答 → 问题在寻址语义。一次实车把 source∈{3E,3D} × target∈{04,20,21,22}
    /// 共 8 组合连续发完，收到 cmd=04 ACK 即从包内 src/dst 反推命中组合并锁定。
    /// b58：分阶段归因探针（替代 b56/b57 的批量扫描）。
    /// b57 实锤：① 扫描期间 GATT 超时断链（车机侧 radio 级 supervision timeout）；
    /// ② 5D01 由 k1 直接解开（无双试命中日志）→ 免按键重连模式下车机应答用 k1，
    /// 而 b56/b57 切 k2 后发 k2 READ 与断链强相关。为归因到「具体哪一帧杀死了链路」，
    /// 改为：静默 10s（对照，不发帧）→ 单帧 k1 READ 等 5s → 单帧 k2 READ 等 5s → 常规轮询。
    /// 哪个阶段完成后链路断（日志停在哪个 Stage），凶手就是哪个变量。
    private var probeStage = 0
    private var probeStageStart: Date?
    private var scanSentCount = 0
    private var scanActive = false
    /// 探针是否进行中（controller tick 据此暂停常规轮询，避免与探针帧交错）。
    var isTargetScanning: Bool { scanActive && phase == .telemetry }
    private let scanRegister: UInt8 = 0x65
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
    /// v1.2.4：`storedAppKeyHex` 非空时（重连，车机已记住 key）复用它，跳过注册直接进遥测；
    /// 为空时（首次）生成新 appKey 走三段式注册。两种情况都走 INIT 拿当次会话 bleKey。
    func start(deviceName: String, storedAppKeyHex: String? = nil) {
        stop()
        self.deviceName = deviceName
        if let hex = storedAppKeyHex, let key = Self.bytes(fromHex: hex), key.count == 16 {
            self.appKey = key
            self.reuseStoredKey = true
        } else {
            self.appKey = Self.randomBytes(16)
            self.reuseStoredKey = false
        }
        self.serial = []
        self.bleKey = []
        self.registerTicks = 0
        self.activeVariant = 0
        self.registrationSend5D = false
        self.telemetryIndex = 0
        self.targetHits.removeAll()
        self.targetProbeIndex.removeAll()
        setPhase(.initial)
        self.rxBuffer.removeAll()
        crypto = LegacyNbCrypto()
        crypto.setName(deviceName)

        if reuseStoredKey {
            log("老协议重连启动：设备 \(deviceName) · 复用 Keychain 已存 appKey（车机已记住，免按键）；INIT 取当次 bleKey")
        } else {
            log("自动配对启动：设备 \(deviceName) · 已生成 16B appKey；INIT 寻址轮询 \(Self.addressVariants.count) 种（首轮 \(Self.addressVariants[0].label)）")
        }
        sendInit()
        scheduleTick()
    }

    private var reuseStoredKey = false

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
            var plain = crypto.decrypt(wire)
            var packet = plain.flatMap { LegacyPacket.parse($0) }

            // v1.2.7：确认帧 k1/k2 双试。b56 升级为对称双试：
            // 车机落表后可能切 k2=sha1(appKey,ble)（官方 App 全程 k2，b55 抓包实证），
            // 也可能在扫描双链期对 k1 帧回 k1 ACK。判据：当前链解出的包 cmd/src/dst
            // 不属于已知合法值时，用「另一把」密钥试解；命中合法包则全局切换到命中链。
            if !LegacyPacket.isPlausible(packet), !appKey.isEmpty, !bleKey.isEmpty {
                let altApp: [UInt8]? = crypto.usingAppKeyChain ? nil : appKey
                if let p2 = crypto.decryptWithKey(wire, app: altApp), let packet2 = LegacyPacket.parse(p2),
                   LegacyPacket.isPlausible(packet2) {
                    plain = p2
                    packet = packet2
                    if let a = altApp {
                        crypto.setAppData(a)
                        log("当前链解出乱码，k2 试解命中：车机已切 sha1(appKey,ble) 密钥链，全局切换到 k2")
                    } else {
                        crypto.setBleData(bleKey)
                        log("k2 解出乱码，k1 试解命中：车机此帧用 k1=sha1(name,ble) 加密，全局切回 k1")
                    }
                }
            }

            guard let plain, let packet else {
                let plainGuess = crypto.lastDecrypted
                log("配对 RX 解密后非 5AA5 包：plain=\(plainGuess.isEmpty ? "(空)" : Self.hex(plainGuess))")
                continue
            }
            let tag = phase == .telemetry ? "遥测 RX" : "配对 RX"
            log("\(tag)：src=\(String(format: "%02X", packet.source)) dst=\(String(format: "%02X", packet.target)) cmd=\(String(format: "%02X", packet.command)) idx=\(packet.index) data=\(packet.data.count)B plain=\(Self.hex(plain))")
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
            pairedSource = Self.addressVariants[activeVariant].source
            let sn = String(decoding: serial.filter { $0 != 0 }, as: UTF8.self)
            log("INIT 成功（命中寻址 \(Self.addressVariants[activeVariant].label)）：bleKey=\(Self.mask(Self.hex(bleKey)))，车机 SN=\(sn.isEmpty ? "(空)" : sn)（INIT idx=\(packet.index)）")

            // v1.2.6 关键修复：重连也必须走 5C/5D 握手，不能 INIT 后直接读寄存器。
            // b50 实证：INIT 应答 counter=0，若跳过握手，READ 帧 it 恒为 0 → 走 INIT 的 FW 流
            // 加密，车机不认 → 200+ READ 零应答 → 界面无数据。握手让车机回带 counter 的确认帧
            // （5D 01 / 5C 01，b48 实证 counter=2），decrypt 把 it 推进，后续 READ 才用正确的 AES 流。
            // 参考实现 transport.py connect() 即使已配对也必发 PING(5C)+PAIR(5D) 来同步 counter；
            // 已配对时车机立即应答（无需按键），只有 key 失效时才需要按一次电源键。
            setPhase(.registering)
            registerTicks = 0
            // v1.2.1：传输层已改 0.15s 节流队列（不再瞬时连发打满缓冲），恢复请求-应答节奏：
            // INIT 应答一到立即发首帧 5C，给用户留出按键窗口，后续 tick 再每秒重发。
            registrationSend5D = false
            if reuseStoredKey {
                log("复用已存 appKey：仍走 5C/5D 握手同步 counter（已配对时车机立即应答，无需按键）")
            }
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
            // b56 根因修复：此前只有 5C 01 分支才 setAppData 切 k2，但已配对重连时车机跳过
            // 5C01 直接回 5D01（b55 日志实证），导致遥测 READ 仍用 k1 加密；而车机落表后只认
            // k2=sha1(appKey,ble)（官方 App 全程 k2，b55 抓包实证）→ READ 全部被静默丢弃。
            if !appKey.isEmpty, !crypto.usingAppKeyChain {
                crypto.setAppData(appKey)
                log("落表后切换 k2=sha1(appKey,ble)：遥测 READ/后续帧全部改用 appKey 链")
            }
            succeed()

        case (0x5C, 0):
            log("5C 00：车机仍未记住这把 key（可能需要按一次电源键），继续注册…")

        case (0x05, _):
            // v1.2.5 WRITE_ACK：车机确认写入（参考实现 transport.py Command.WRITE_ACK=0x05）。
            // 真正的成功判据仍以控制器回读比对为准，这里只记录车机已应答。
            log("WRITE_ACK：车机确认写入 寄0x\(Self.hexByte(packet.index))（最终以回读比对为准）")

        case (0x04, _):
            // v1.2.4 READ_ACK：命中则锁定目标板、解出遥测字段。
            guard phase == .telemetry else {
                log("非遥测阶段收到 READ_ACK，忽略")
                return
            }
            // v1.2.9/b54：扫描期命中——ACK 的 target 即请求 source，ACK 的 source 即应答板。
            // 参考实现 request 匹配 recv.source==req.target && recv.target==req.source，
            // 故从包内可直接反推命中组合，锁定后停止扫描。
            if scanActive {
                scanActive = false
                probeStage = 3
                let hitSource = packet.target   // 我们发帧用的 source
                let hitBoard = packet.source    // 应答板
                pairedSource = hitSource
                // 命中板锁定给全部轮询字段（速度/电量/电压共用同一应答板）。
                for spec in Self.telemetrySpecs { targetHits[spec.register] = hitBoard }
                log("目标板扫描命中：source=0x\(Self.hexByte(hitSource)) → 板0x\(Self.hexByte(hitBoard)) 应答寄0x\(Self.hexByte(packet.index))！已锁定该组合并切回常规遥测")
            }
            if let spec = Self.telemetrySpecs.first(where: { $0.register == packet.index }) {
                if targetHits[packet.index] != packet.source {
                    targetHits[packet.index] = packet.source
                    log("遥测命中：寄0x\(Self.hexByte(packet.index)) 由板 0x\(Self.hexByte(packet.source)) 应答，已锁定该目标")
                }
                onPlainText?(packet.source, packet.index, packet.data)
                let updates = Self.decode(packet: packet, spec: spec)
                if updates.isEmpty {
                    log("遥测 寄0x\(Self.hexByte(packet.index)) 解码失败：data \(packet.data.count)B 不足 \(spec.length)B")
                } else {
                    onTelemetry?(updates)
                }
            } else {
                // 探测期其他寄存器的应答也回传给 controller 打日志（复用现有探测 UI）。
                onPlainText?(packet.source, packet.index, packet.data)
                log("遥测 READ_ACK 寄0x\(Self.hexByte(packet.index)) data=\(Self.hex(packet.data))（非轮询字段，仅记录）")
            }

        default:
            log("配对 RX 未处理：cmd=\(String(format: "%02X", packet.command)) idx=\(packet.index)")
        }
    }

    /// v1.2.4：把老协议 READ_ACK 明文解码成遥测字段。data 为小端整数，乘 scale 得工程值。
    private static func decode(packet: LegacyPacket, spec: LegacyReadSpec) -> [TelemetryFieldUpdate] {
        guard packet.data.count >= Int(spec.length) else { return [] }
        let raw = packet.data.enumerated().reduce(0) { $0 + Int($1.element) << (8 * $1.offset) }
        let value = Double(raw) * spec.scale
        switch spec.field {
        case .speedKmh: return [.speedKmh(value)]
        case .batteryPercent: return [.batteryPercent(Int(value.rounded()))]
        case .busVoltage: return [.voltage(value)]
        default: return []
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
        let sn = String(decoding: serial.filter { $0 != 0 }, as: UTF8.self)
        log(reuseStoredKey
            ? "重连握手完成：counter 已同步，车机确认继续使用已存 appKey（无需按键）"
            : "配对落表完成：车机已记住 appKey")
        let result = Result(serial: sn.isEmpty ? deviceName : sn,
                            bleKeyHex: Self.hex(bleKey),
                            appKeyHex: Self.hex(appKey),
                            registered: !reuseStoredKey)
        onSuccess?(result)
        // v1.2.4：握手成功后不销毁会话——同一 crypto（k1 链，counter 已由确认帧推进）继续读寄存器。
        enterTelemetry(result: result)
    }

    /// v1.2.4：进入老协议遥测。沿用当前 crypto 的 k1 加密链与配对命中的 source 寻址，
    /// 由 controller 的 tick 驱动 nextRead() 逐字段读寄存器；READ_ACK 在 feed() 里解码。
    private func enterTelemetry(result: Result) {
        stop()   // 停掉注册/INIT 的 1s tick；遥测读由 controller 的 0.1s tick 驱动
        setPhase(.done)
        setPhase(.telemetry)
        log("老协议遥测链路就绪：密钥链=\(crypto.usingAppKeyChain ? "k2=sha1(appKey,bleKey)" : "k1=sha1(name,bleKey)") · source=0x\(Self.hexByte(pairedSource)) · 开始逐字段读寄存器（0x65 速度 / 0x32 电量 / 0x34 电压）")
    }

    /// v1.2.13/b58：分阶段链路归因探针，替代 b56/b57 的批量扫描。
    /// Stage0：静默 10s（不发任何帧）——对照实验，若链路自然死亡则断链与 READ 无关（弱信号/车机休眠）。
    /// Stage1：发单帧 k1 READ（3E→04 寄0x65），静默 5s——若链路死，凶手是 k1 帧本身。
    /// Stage2：发单帧 k2 READ（3E→04 寄0x65），静默 5s——若链路死，凶手是 k2 帧（b57 实锤嫌疑）。
    /// Stage3：探针结束，恢复常规轮询（保持当前链；ACK 命中路径见 feed 的 READ_ACK 分支）。
    func startTargetScan() {
        guard phase == .telemetry else { return }
        scanActive = true
        probeStage = 0
        probeStageStart = Date()
        scanSentCount = 0
        log("链路归因探针启动（b58）：Stage0 静默10s → Stage1 单帧 k1 READ 等5s → Stage2 单帧 k2 READ 等5s → 常规轮询。日志停在哪个 Stage，凶手就是哪个变量")
    }

    /// b58：探针状态机推进（由 controller 的心跳节奏 tick 驱动，约 0.85s 一次）。
    /// 返回待发送的帧（每阶段最多一帧），nil 表示本 tick 无事可做或探针已结束。
    func nextScanFrame() -> [UInt8]? {
        guard scanActive, phase == .telemetry else { return nil }
        guard let start = probeStageStart else {
            scanActive = false
            return nil
        }
        let elapsed = Date().timeIntervalSince(start)
        switch probeStage {
        case 0:
            guard elapsed >= 10 else { return nil }
            log("Stage0 静默10s：链路存活 ✓（断链与空闲无关，排除弱信号/车机休眠假说）→ Stage1：发单帧 k1 READ")
            probeStage = 1
            probeStageStart = Date()
            return makeProbeFrame(useK2: false)
        case 1:
            guard elapsed >= 5 else { return nil }
            log("Stage1 k1 READ 后 5s：链路存活 ✓（k1 帧不是凶手）→ Stage2：发单帧 k2 READ")
            probeStage = 2
            probeStageStart = Date()
            return makeProbeFrame(useK2: true)
        case 2:
            guard elapsed >= 5 else { return nil }
            scanActive = false
            probeStage = 3
            log("Stage2 k2 READ 后 5s：链路存活 ✓（k2 帧也不是凶手，b57 断链另有原因）→ 探针结束，恢复常规轮询")
            return nil
        default:
            scanActive = false
            return nil
        }
    }

    /// b58：构造单帧探针 READ（3E→04 寄0x65），显式指定密钥链。
    private func makeProbeFrame(useK2: Bool) -> [UInt8]? {
        let packet = LegacyPacket(source: 0x3E, target: 0x04,
                                  command: 0x01, index: scanRegister,
                                  data: [2]).packed()
        var wire: [UInt8]
        let chainLabel: String
        if useK2 {
            if crypto.usingAppKeyChain {
                wire = crypto.encrypt(packet); chainLabel = "k2 appKey"
            } else if let appKey = appKeyOptional, let w = crypto.encryptWithChain(packet, app: appKey) {
                wire = w; chainLabel = "k2 appKey"
            } else {
                log("Stage2 跳过：appKey 为空，无法构造 k2 探针帧")
                return nil
            }
        } else {
            if !crypto.usingAppKeyChain {
                wire = crypto.encrypt(packet); chainLabel = "k1 name"
            } else if let w = crypto.encryptWithChain(packet, app: nil) {
                wire = w; chainLabel = "k1 name"
            } else { return nil }
        }
        scanSentCount += 1
        log("探针 TX #\(scanSentCount) [\(chainLabel)]：source=0x3E → 目标0x04 寄0x\(Self.hexByte(scanRegister)) it=\(crypto.it) wire=\(Self.hex(wire))")
        return wire
    }

    /// appKey 的可选视图（会话存的是非可选数组）。
    private var appKeyOptional: [UInt8]? { appKey.isEmpty ? nil : appKey }

    /// 构建下一条老协议 READ 请求，交给传输层发送。每次只发一条，读到应答后再切下一个字段。
    func nextRead() -> [UInt8]? {
        guard phase == .telemetry, !Self.telemetrySpecs.isEmpty else { return nil }
        let spec = Self.telemetrySpecs[telemetryIndex % Self.telemetrySpecs.count]
        telemetryIndex += 1
        let target = resolvedTarget(for: spec)
        let packet = LegacyPacket(source: pairedSource, target: target,
                                  command: 0x01, index: spec.register,
                                  data: [spec.length])
        let wire = crypto.encrypt(packet.packed())
        // v1.2.8/b53：打完整 wire（此前只打尾 6B，无法逐字节核对参考实现的帧结构）。
        log("遥测 TX：READ 寄0x\(Self.hexByte(spec.register)) → 目标0x\(Self.hexByte(target)) it=\(crypto.it) \(wire.count)B wire=\(Self.hex(wire))")
        return wire
    }

    /// 目标板解析：命中过的锁定，未命中的按候选轮询（每轮 +1）。
    private func resolvedTarget(for spec: LegacyReadSpec) -> UInt8 {
        if let hit = targetHits[spec.register] { return hit }
        let idx = targetProbeIndex[spec.register] ?? 0
        targetProbeIndex[spec.register] = idx + 1
        return spec.targets[idx % spec.targets.count]
    }

    // MARK: - 任意寄存器读写（v1.2.5：车机容量基准探测/写入）

    /// 构建任意寄存器老协议 READ 请求（探测/写回读验证用）。
    /// source 沿用配对命中的板（本车 0x3E），target 直接取调用方给的板号，不走遥测候选轮询。
    func buildRead(board: UInt8, register: UInt8, length: UInt8 = 2) -> [UInt8]? {
        guard phase == .telemetry else { return nil }
        let packet = LegacyPacket(source: pairedSource, target: board,
                                  command: 0x01, index: register,
                                  data: [length])
        let wire = crypto.encrypt(packet.packed())
        log("探测/验证 TX：READ 板0x\(Self.hexByte(board)) 寄0x\(Self.hexByte(register)) it=\(crypto.it)")
        return wire
    }

    /// 构建任意寄存器老协议 WRITE 请求（cmd 0x02）。
    /// 明文 data 段 = [len] + data（对齐参考实现 V3 encryptWrite 与 Ninebot 老协议帧格式）。
    /// 写入结果必须由调用方回读验证；本方法只负责组帧，不做任何状态变更。
    func buildWrite(board: UInt8, register: UInt8, data: [UInt8]) -> [UInt8]? {
        guard phase == .telemetry else { return nil }
        var payload: [UInt8] = [UInt8(data.count)]
        payload += data
        let packet = LegacyPacket(source: pairedSource, target: board,
                                  command: 0x02, index: register,
                                  data: payload)
        let wire = crypto.encrypt(packet.packed())
        log("写入 TX：WRITE 板0x\(Self.hexByte(board)) 寄0x\(Self.hexByte(register)) data=\(Self.hex(data)) it=\(crypto.it)")
        return wire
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

    /// 单字节 hex。避免 `hex([x])` 数组字面量同时匹配 `hex([UInt8])` 与
    /// `hex(ArraySlice<UInt8>)` 两个重载导致 Xcode 编译报 ambiguous。
    private static func hexByte(_ b: UInt8) -> String {
        String(format: "%02X", b)
    }

    /// hex 字符串转字节（奇数长度/非 hex 字符返回 nil）。用于重连复用 Keychain 的 appKey。
    private static func bytes(fromHex s: String) -> [UInt8]? {
        guard s.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        var iter = s.makeIterator()
        while let hi = iter.next(), let lo = iter.next() {
            guard let h = hexVal(hi), let l = hexVal(lo) else { return nil }
            out.append((h << 4) | l)
        }
        return out
    }

    private static func hexVal(_ c: Character) -> UInt8? {
        guard let v = c.unicodeScalars.first?.value else { return nil }
        if v >= 48 && v <= 57 { return UInt8(v - 48) }        // 0-9
        if v >= 97 && v <= 102 { return UInt8(v - 87) }       // a-f
        if v >= 65 && v <= 70 { return UInt8(v - 55) }        // A-F
        return nil
    }

    private static func mask(_ s: String) -> String {
        guard s.count > 4 else { return "****" }
        return String(s.prefix(2)) + "…" + String(s.suffix(2))
    }
}

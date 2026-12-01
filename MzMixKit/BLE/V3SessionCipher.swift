import Foundation
import CommonCrypto

/// V3 会话加密。对齐 IPA 的 `NinebotV3SessionCipher`（16 方法，
/// v1.3.8 → v1.4.1 符号数未变）。
///
/// 以下结构均为 v1.4.1 反汇编实证（详见工程根目录 V3_PROTOCOL_NOTES.md）：
/// - AES-128-ECB：CCCrypt(kCCEncrypt, AES128, ECB, key16, iv=nil) @0x1000430f4
/// - AES-128-CCM：RFC3610，key16 / nonce 7..13 / tagLength 16 / SN 作 AAD
/// - nonce13 = 常量 {4,8}(16B) + counter 大端 4B（makeNonce13 @0x10003fac8）
/// - CTR / CBC-MAC counter block = 常量 {2,4}(16B) + 块序号（ctrXOR @0x10003fb74）
/// - CBC-MAC 输出 **16 字节**（cbcMAC @0x10003fdb8）
/// - 读帧：5A A5 开头、末尾 2B counter 大端 u16、长度 >= 13
///
/// 标注为「推测」的部分（SHA1 拼接顺序、0x6005 帧逐字节布局）集中在
/// `V3KeyDerivation`，实车握手失败时优先做 A/B 验证。
/// 引用类型（对齐 IPA 的 `V3SessionCipherC` class）：counter 需在握手与多次轮询间持续递增，
/// 值类型会让 `guard let cipher` 的局部副本丢失递增状态。
final class V3SessionCipher {
    /// 当前生效的 key（可被 probeCandidate + lockCandidate 切换）。
    private var aesKey: [UInt8]
    /// 全部候选 key / 说明，按反汇编可信度排序（A 最优先）。
    private let candidateKeys: [[UInt8]]
    private let candidateLabels: [String]
    private let candidateIds: [String]
    /// 当前候选下标（0 基）。默认读取上次实车锁定的值。
    private(set) var activeCandidateIndex: Int
    private var counter: UInt16 = 0

    /// candidateIndex 传 nil 时自动读取 UserDefaults 里已锁定的候选，
    /// 使握手会话与投屏会话共用同一把实车验证过的 key。
    init(serialNumber: String, appEnc: String, candidateIndex: Int? = nil, rawAESKeyHex: String? = nil) {
        let all = V3KeyDerivation.candidates(serialNumber: serialNumber, appEnc: appEnc)
        let requested = candidateIndex ?? V3KeyDerivation.savedCandidateIndex
        let idx = all.indices.contains(requested) ? requested : 0
        self.candidateKeys = all.map { V3KeyDerivation.digest($0) }
        self.candidateLabels = all.map { "\($0.id)·\($0.label)" }
        self.candidateIds = all.map { $0.id }
        self.activeCandidateIndex = idx
        // 自动发现命中的默认密钥优先：不走 SN+appEnc 派生，直接用保存的原始 key。
        if let hex = rawAESKeyHex, let raw = Self.parseHexKey(hex), raw.count == 16 {
            self.aesKey = raw
        } else {
            self.aesKey = candidateKeys[idx]
        }
    }

    private static func parseHexKey(_ hex: String) -> [UInt8]? {
        let s = hex.filter { $0.isHexDigit }
        guard s.count == 32 else { return nil }
        var out: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let next = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<next], radix: 16) else { return nil }
            out.append(b)
            i = next
        }
        return out
    }

    /// 构造读寄存器请求。返回 wire 帧与使用的 counter（UInt16，实证）。
    func encryptRead(board: UInt8, register: UInt8, readLength: UInt8) -> (wire: [UInt8], counter: UInt16) {
        counter &+= 1
        let c = counter

        // 明文：board + cmd(0x01 读) + register + length + 3 保留
        let plaintext: [UInt8] = [board, 0x01, register, readLength, 0, 0, 0]

        // 1) makeNonce13(counter) = {4,8} 前缀 + counter 大端 4B
        let nonce = V3KeyDerivation.makeNonce13(counter: UInt32(c))
        // 2) CTR 流加密
        let ciphertext = CTR.xor(plaintext, nonce13: nonce, key: aesKey)
        // 3) CBC-MAC 16 字节
        let mac = CBCMAC.compute(ciphertext, nonce13: nonce, key: aesKey)

        // wire: 5A A5 [len] [board] [cmd] 60 06 [counter BE u16] [ciphertext] [mac16]
        var wire: [UInt8] = [0x5A, 0xA5]
        let payloadCount = ciphertext.count + mac.count + 2  // +2 counter
        wire += [UInt8(payloadCount & 0xFF), UInt8(payloadCount >> 8)]
        wire += [board, 0x01, 0x60, 0x06]
        wire += [UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]     // counter 大端
        wire += ciphertext
        wire += mac
        return (wire, c)
    }

    /// 构造写寄存器请求（cmd 0x02）。
    ///
    /// 证据等级：MockV3VehicleResponder.setRegister(board:register:uint16LE/int16LE)
    /// 证明车机侧接受 `board, 0x02, register, len, data…` 明文（小端 u16），
    /// 帧加密结构与读帧同构（CTR + CBC-MAC + counter，本侧推测但结构一致）。
    /// **写入前必须回读验证**；错误寄存器的写入可能影响车控参数。
    func encryptWrite(board: UInt8, register: UInt8, data: [UInt8]) -> (wire: [UInt8], counter: UInt16) {
        counter &+= 1
        let c = counter

        var plaintext: [UInt8] = [board, 0x02, register, UInt8(data.count)]
        plaintext += data
        while plaintext.count < 7 { plaintext.append(0) }   // 与读帧最小长度对齐

        let nonce = V3KeyDerivation.makeNonce13(counter: UInt32(c))
        let ciphertext = CTR.xor(plaintext, nonce13: nonce, key: aesKey)
        let mac = CBCMAC.compute(ciphertext, nonce13: nonce, key: aesKey)

        var wire: [UInt8] = [0x5A, 0xA5]
        let payloadCount = ciphertext.count + mac.count + 2
        wire += [UInt8(payloadCount & 0xFF), UInt8(payloadCount >> 8)]
        wire += [board, 0x02, 0x60, 0x06]
        wire += [UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]
        wire += ciphertext
        wire += mac
        return (wire, c)
    }

    /// TFT 投屏命令帧（实证：1.4.1 encryptTFTProjectionCommand @0x10003c1a4）。
    ///
    /// 明文帧头：`5A A5 <len> 3E <board> 71 <idx> <payload...>`。
    /// - 第 4 字节固定 0x3E（TFT 目标板标识，反汇编 strb #0x3e @0x10003c33c）
    /// - cmd 固定 0x71（strb #0x71 @0x10003c348）
    /// - idx 由 command 决定：==3 → 0x30，==4 → 0xFF，其余 → 0x00
    ///   （csel/csinv @0x10003c350..364，对应日志串 idx=0x00/0x30/0xFF）
    /// - len 只计 payload + idx（与 FrameAccumulator 实证一致）
    /// - 加密复用 V3 CTR + CBC-MAC，counter 为投屏独立链（stats 内独立 counter）
    ///
    /// 注意：counter 起始值、command→payload 逐字节映射仍是推测，需实车日志校准。
    /// 所有帧 hex 都会打进诊断日志供 A/B 对照。
    func encryptTFTProjectionCommand(board: UInt8, command: UInt8,
                                     payload: [UInt8] = []) -> (wire: [UInt8], counter: UInt16) {
        projectionCounter &+= 1
        let c = projectionCounter

        let idx: UInt8 = command == 3 ? 0x30 : (command == 4 ? 0xFF : 0x00)
        var plaintext: [UInt8] = [0x3E, board, 0x71, idx]
        plaintext += payload
        if plaintext.count < 7 { plaintext += [UInt8](repeating: 0, count: 7 - plaintext.count) }

        let nonce = V3KeyDerivation.makeNonce13(counter: UInt32(c))
        let ciphertext = CTR.xor(plaintext, nonce13: nonce, key: aesKey)
        let mac = CBCMAC.compute(ciphertext, nonce13: nonce, key: aesKey)

        var wire: [UInt8] = [0x5A, 0xA5]
        let payloadCount = ciphertext.count + mac.count + 2
        wire += [UInt8(payloadCount & 0xFF), UInt8(payloadCount >> 8)]
        wire += ciphertext
        wire += mac
        wire += [UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]   // 末尾 2B counter 大端
        return (wire, c)
    }

    private var projectionCounter: UInt16 = 0

    /// 解密读应答帧。实证：长度>=13、5A A5 开头、末尾 2B counter 大端非 0。
    func decryptFrame(_ frame: [UInt8]) throws -> [UInt8] {
        try Self.decrypt(frame, key: aesKey)
    }

    /// 用指定 key 试解一帧（不改任何状态）。候选 A/B 校准核心：
    /// 车机应答帧自带 counter，解密只依赖帧内 counter，不依赖本地发送链，
    /// 因此可以用同一帧逐一试全部候选 key，命中即证明该 key 正确。
    static func decrypt(_ frame: [UInt8], key: [UInt8]) throws -> [UInt8] {
        guard frame.count >= 13, frame[0] == 0x5A, frame[1] == 0xA5 else {
            throw V3Error.invalidFrame
        }
        let n = frame.count
        let rawCounter = (UInt16(frame[n - 2]) << 8) | UInt16(frame[n - 1])
        guard rawCounter != 0 else { throw V3Error.badCounter }

        // 帧体：offset 6 起为密文，末尾 2B counter 之前为 MAC(16)
        let bodyEnd = n - 2
        guard bodyEnd >= 6 + 16 else { throw V3Error.invalidFrame }
        let ciphertext = Array(frame[6..<(bodyEnd - 16)])
        let mac = Array(frame[(bodyEnd - 16)..<bodyEnd])

        let nonce = V3KeyDerivation.makeNonce13(counter: UInt32(rawCounter))
        let expected = CBCMAC.compute(ciphertext, nonce13: nonce, key: key)
        guard expected == mac else { throw V3Error.micMismatch }

        return CTR.xor(ciphertext, nonce13: nonce, key: key)
    }

    /// 凭证自动发现专用：用任意 key 试验一帧的 MIC，不改任何状态。
    /// 兼容两种 tag 长度假设——实车四帧实证是 tag 8B（帧结构 `5A A5 [len] [cipher] [tag8] [counter2]`），
    /// v1.4.1 反汇编 CBC-MAC 输出 16B（可能是截断）。两者都试，命中任一即确认 key 正确。
    static func verifyCapturedFrame(_ frame: [UInt8], key: [UInt8]) -> Bool {
        guard frame.count >= 13, frame[0] == 0x5A, frame[1] == 0xA5 else { return false }
        let n = frame.count
        let rawCounter = (UInt16(frame[n - 2]) << 8) | UInt16(frame[n - 1])
        guard rawCounter != 0 else { return false }
        // 密文从 offset 3 起（byte[2] = 密文长度），tag 紧随其后，末 2B 是 counter。
        let len = Int(frame[2])
        guard len >= 0, 3 + len + 8 <= n - 2 else { return false }
        let ciphertext = Array(frame[3..<(3 + len)])
        let nonce = V3KeyDerivation.makeNonce13(counter: UInt32(rawCounter))

        let tagGiven = Array(frame[(3 + len)..<(n - 2)])

        // 假设 1：工程现有 CBC-MAC（截断 8B / 完整 16B）。
        let mac16 = CBCMAC.compute(ciphertext, nonce13: nonce, key: key)
        if tagGiven.count == 8, Array(mac16.prefix(8)) == tagGiven { return true }
        if tagGiven == mac16 { return true }

        // 假设 2：标准 RFC3610 CCM-MAC。反汇编只实证了 nonce 前缀常量 {4,8}，
        // 逐字节 nonce 布局未定论，故把前缀的前 13B / 后 13B 都试一遍。
        let nonceCandidates = [
            Array(V3KeyDerivation.noncePrefix.prefix(13)),
            Array(V3KeyDerivation.noncePrefix.suffix(13)),
        ]
        for nc in nonceCandidates {
            let tag = Self.ccmMac(ciphertext, nonce: nc, key: key,
                                  tagLength: tagGiven.count, counter: rawCounter)
            if tag == tagGiven { return true }
        }
        return false
    }

    /// RFC3610 CBC-MAC：B0 = flags‖nonce‖counter_BE，逐块 AES-ECB 链，取前 tagLength 字节。
    private static func ccmMac(_ data: [UInt8], nonce: [UInt8], key: [UInt8],
                               tagLength: Int, counter: UInt16) -> [UInt8] {
        let flags: UInt8 = UInt8(((tagLength - 2) / 2) << 3 | (2 - 1))  // L=2
        var b0: [UInt8] = [flags]
        b0 += Array(nonce.prefix(15 - 2))
        b0 += [UInt8((counter >> 8) & 0xFF), UInt8(counter & 0xFF)]
        var x = AESECB.encryptBlock(b0, key: key)
        var offset = 0
        while offset < data.count {
            let chunk = Array(data[offset..<min(offset + 16, data.count)])
            var block = [UInt8](repeating: 0, count: 16)
            for (i, b) in chunk.enumerated() { block[i] = b }
            let y = zip(x, block).map { $0 ^ $1 }
            x = AESECB.encryptBlock(y, key: key)
            offset += 16
        }
        return Array(x.prefix(max(0, min(tagLength, x.count))))
    }

    /// 逐一试解全部候选 key，返回第一个 MIC 通过的候选下标；全失败返回 nil。
    /// 从当前 active 候选开始轮转，优先复用已命中项。
    func probeCandidate(for frame: [UInt8]) -> Int? {
        var order = Array(activeCandidateIndex..<candidateKeys.count)
        order += Array(0..<activeCandidateIndex)
        for idx in order {
            if (try? Self.decrypt(frame, key: candidateKeys[idx])) != nil { return idx }
        }
        return nil
    }

    /// 锁定候选 key：切换 aesKey，但保留发送 counter 链（不重发 INIT/认证帧）。
    /// 返回说明文字供诊断日志。
    @discardableResult
    func lockCandidate(_ index: Int) -> Bool {
        guard candidateKeys.indices.contains(index) else { return false }
        activeCandidateIndex = index
        aesKey = candidateKeys[index]
        return true
    }

    /// 零应答轮转：用指定候选 key 重建 0x6005 认证帧，counter 重置为 0（加密后为 1），
    /// 等价于一次全新的握手尝试——车机若拒绝了首帧，其期望 counter 大概率仍停在 1。
    /// 切换 aesKey 到该候选，便于车机一旦应答，handle() 直接用当前 key 试解命中。
    func reauthFrame(usingCandidate index: Int, board: UInt8,
                     register: UInt8, readLength: UInt8) -> (wire: [UInt8], counter: UInt16)? {
        guard candidateKeys.indices.contains(index) else { return nil }
        lockCandidate(index)
        counter = 0
        return encryptRead(board: board, register: register, readLength: readLength)
    }

    var candidateLabel: String {
        candidateLabels.indices.contains(activeCandidateIndex)
            ? candidateLabels[activeCandidateIndex]
            : "候选\(activeCandidateIndex)"
    }

    /// 当前发送 counter 值（供 A/B 命中日志确认链路未被重置）。
    var currentCounter: UInt16 { counter }

    /// 指定下标的候选 id（供命中日志）。
    func candidateId(at index: Int) -> String {
        candidateIds.indices.contains(index) ? candidateIds[index] : "\(index)"
    }

    /// 候选数量（供诊断日志，避免构造临时 key）。
    var candidateCount: Int { candidateKeys.count }

    enum V3Error: LocalizedError {
        case invalidFrame, badCounter, micMismatch
        var errorDescription: String? {
            switch self {
            case .invalidFrame: return "V3 帧格式无效（长度<13 或魔数错误）"
            case .badCounter: return "V3 counter 非法（0）"
            case .micMismatch: return "V3 MIC 校验失败"
            }
        }
    }
}

/// 密钥与 nonce 派生。
enum V3KeyDerivation {
    /// nonce13 固定前缀常量 @0x1001e5f70：`04 00..00 08 00..00`（两个小端 u64 = {4,8}）。
    static let noncePrefix: [UInt8] = [
        0x04, 0, 0, 0, 0, 0, 0, 0,
        0x08, 0, 0, 0, 0, 0, 0, 0,
    ]
    /// CTR / CBC-MAC counter block 前缀 @0x1001e4f90：`02 00..00 04 00..00`（{2,4}）。
    static let counterPrefix: [UInt8] = [
        0x02, 0, 0, 0, 0, 0, 0, 0,
        0x04, 0, 0, 0, 0, 0, 0, 0,
    ]

    /// makeNonce13：前缀 16B + counter 大端 4B（实证）。
    static func makeNonce13(counter: UInt32) -> [UInt8] {
        noncePrefix + [
            UInt8((counter >> 24) & 0xFF), UInt8((counter >> 16) & 0xFF),
            UInt8((counter >> 8) & 0xFF), UInt8(counter & 0xFF),
        ]
    }

    /// SHA1 拼接顺序候选。实证：50B 缓冲、prefix(16)、SHA1 更新链 4 次；
    /// 第一段疑似 SN.prefix(16)、第二段 16B 零、第四段 appEnc 派生物。
    /// 桩符号（__got）无法逐指令确认顺序，故给出 A~E 候选由实车 MIC 命中锁定。
    struct KeyCandidate {
        let id: String
        let label: String
        let joined: [UInt8]
    }

    /// 已锁定候选的下标持久化（UserDefaults）。默认 0 = 候选 A。
    private static let savedIndexKey = "com.gs.mzmixkit.v3KeyCandidateIndex"
    static var savedCandidateIndex: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: savedIndexKey)
            return v >= 0 && v < 5 ? v : 0
        }
        set { UserDefaults.standard.set(newValue, forKey: savedIndexKey) }
    }

    /// 候选派生表。顺序按反汇编可信度排列，候选 A 为原默认实现。
    static func candidates(serialNumber: String, appEnc: String) -> [KeyCandidate] {
        let sn = Array(serialNumber.prefix(16).utf8)
        let snPadded = sn + [UInt8](repeating: 0, count: max(0, 16 - sn.count))
        let appEncBytes = Array(appEnc.utf8)
        let appEncKey = appEncBytes.count >= 16
            ? Array(appEncBytes.prefix(16))
            : appEncBytes + [UInt8](repeating: 0, count: 16 - appEncBytes.count)
        let zero16 = [UInt8](repeating: 0, count: 16)

        return [
            KeyCandidate(id: "A", label: "SN16‖零‖SN16‖appEnc（反汇编默认）",
                         joined: snPadded + zero16 + snPadded + appEncKey),
            KeyCandidate(id: "B", label: "SN‖appEnc（原 alternative）",
                         joined: sn + appEncBytes),
            KeyCandidate(id: "C", label: "SN16‖零‖appEnc16",
                         joined: snPadded + zero16 + appEncKey),
            KeyCandidate(id: "D", label: "appEnc16‖SN16",
                         joined: appEncKey + snPadded),
            KeyCandidate(id: "E", label: "SN16‖appEnc16",
                         joined: snPadded + appEncKey),
        ]
    }

    /// Ninebot 经典默认密钥候选（凭证自动发现用）。
    /// scooterhacking/NinebotCrypto 实证：default key = MD5({2,4} 常量 ‖ 反向设备标识)，
    /// 其中 {2,4} 常量与本固件 counterPrefix 完全相同（@0x1001e4f90），
    /// 车机在绑定前用这把密钥加密自发帧——这是第三方工具免官方 App 取密钥的入口。
    /// iOS 拿不到真实 BLE MAC，故用 GATT 名（即 SN ASCII）与其变体作标识。
    static func defaultKeyCandidates(deviceName: String) -> [[UInt8]] {
        let id = Array(deviceName.utf8)
        guard !id.isEmpty else { return [] }
        let reversed = Array(id.reversed())
        let variants = [id, reversed,
                        Array(String(deviceName.replacingOccurrences(of: "-", with: "")).utf8)]
        var out: [[UInt8]] = []
        for v in variants {
            out.append(md5(counterPrefix + v))
            out.append(md5(v + counterPrefix))
            out.append(md5(v))
        }
        return out
    }

    private static func md5(_ message: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        message.withUnsafeBytes { buffer in
            _ = CC_MD5(buffer.baseAddress, CC_LONG(message.count), &digest)
        }
        return digest
    }

    /// 由候选拼接缓冲派生 AES key（取 SHA1 前 16B）。
    static func digest(_ candidate: KeyCandidate) -> [UInt8] {
        Array(SHA1.hash(candidate.joined).prefix(16))
    }

    /// 默认候选 A（保留旧调用点兼容）。
    static func deriveAESKey(serialNumber: String, appEnc: String) -> [UInt8] {
        digest(candidates(serialNumber: serialNumber, appEnc: appEnc)[0])
    }

    /// 候选 B（保留旧调用点兼容）。
    static func deriveAESKeyAlternative(serialNumber: String, appEnc: String) -> [UInt8] {
        digest(candidates(serialNumber: serialNumber, appEnc: appEnc)[1])
    }
}

// MARK: - CommonCrypto 原语

/// AES-128-ECB 单块加密。实证：CCCrypt(op=0, AES128, ECB=2, key16, iv=nil, block16) @0x1000430f4。
private enum AESECB {
    static func encryptBlock(_ block: [UInt8], key: [UInt8]) -> [UInt8] {
        var input = Array(block.prefix(16))
        if input.count < 16 { input += [UInt8](repeating: 0, count: 16 - input.count) }
        var keyBytes = Array(key.prefix(16))
        if keyBytes.count < 16 { keyBytes += [UInt8](repeating: 0, count: 16 - keyBytes.count) }
        var out = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        var outLength = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionECBMode),
                             keyBytes, keyBytes.count, nil,
                             input, input.count, &out, out.count, &outLength)
        return status == kCCSuccess ? Array(out.prefix(outLength)) : []
    }
}

/// CTR 流：counter block = {2,4} 前缀 + 块序号（从 1 递增），实证 @0x10003fb74。
private enum CTR {
    static func xor(_ input: [UInt8], nonce13: [UInt8], key: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: input.count)
        var offset = 0
        var blockIndex: UInt8 = 1
        while offset < input.count {
            var block = V3KeyDerivation.counterPrefix + [UInt8](repeating: 0, count: 15)
            block[16] = blockIndex
            let keystream = AESECB.encryptBlock(block, key: key)
            for i in offset..<min(offset + 16, input.count) {
                output[i] = input[i] ^ keystream[i - offset]
            }
            offset += 16
            blockIndex &+= 1
        }
        return output
    }
}

/// CBC-MAC：复用 {2,4} 前缀，逐块 AES-ECB 后 XOR 累积，输出 16 字节（实证 @0x10003fdb8）。
private enum CBCMAC {
    static func compute(_ data: [UInt8], nonce13: [UInt8], key: [UInt8]) -> [UInt8] {
        var state = [UInt8](repeating: 0, count: 16)
        var offset = 0
        var blockIndex: UInt8 = 1
        while offset < data.count {
            let chunk = Array(data[offset..<min(offset + 16, data.count)])
            var block = V3KeyDerivation.counterPrefix + [UInt8](repeating: 0, count: 15)
            block[16] = blockIndex
            var padded = [UInt8](repeating: 0, count: 16)
            for (i, b) in chunk.enumerated() { padded[i] = b }
            let xored = zip(block, padded).map { $0 ^ $1 }
            state = zip(state, AESECB.encryptBlock(xored, key: key)).map { $0 ^ $1 }
            offset += 16
            blockIndex &+= 1
        }
        return state
    }
}

private enum SHA1 {
    static func hash(_ message: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        message.withUnsafeBytes { buffer in
            _ = CC_SHA1(buffer.baseAddress, CC_LONG(message.count), &digest)
        }
        return digest
    }
}

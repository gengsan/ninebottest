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
    private let aesKey: [UInt8]
    private var counter: UInt16 = 0

    init(serialNumber: String, appEnc: String) {
        aesKey = V3KeyDerivation.deriveAESKey(serialNumber: serialNumber, appEnc: appEnc)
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
        let expected = CBCMAC.compute(ciphertext, nonce13: nonce, key: aesKey)
        guard expected == mac else { throw V3Error.micMismatch }

        return CTR.xor(ciphertext, nonce13: nonce, key: aesKey)
    }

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

    /// AES key 派生。
    ///
    /// 实证：使用 CryptoKit.Insecure.SHA1，50B 拼接缓冲、prefix(16)、20B digest；
    /// SHA1 更新链 4 次，第一段疑似 `SN.prefix(16)`、第二段 16B 零填充，
    /// 第四段为 appEnc 派生物。
    /// 推测：拼接顺序 `SN.prefix(16) ‖ 16B零 ‖ SN.prefix(16) ‖ appEncKey`
    /// 因桩符号（__got）无法逐指令确认。**实车握手失败时按候选顺序 A/B 验证。**
    static func deriveAESKey(serialNumber: String, appEnc: String) -> [UInt8] {
        let sn = Array(serialNumber.prefix(16).utf8)
        let snPadded = sn + [UInt8](repeating: 0, count: max(0, 16 - sn.count))
        let appEncBytes = Array(appEnc.utf8)
        let appEncKey = appEncBytes.count >= 16
            ? Array(appEncBytes.prefix(16))
            : appEncBytes + [UInt8](repeating: 0, count: 16 - appEncBytes.count)

        // 候选拼接（A/B）：默认按反汇编观察到的四段顺序
        let joined = snPadded + [UInt8](repeating: 0, count: 16) + snPadded + appEncKey
        let digest = SHA1.hash(joined)
        return Array(digest.prefix(16))
    }

    /// A/B 备用拼接候选，供实车校准时切换。
    static func deriveAESKeyAlternative(serialNumber: String, appEnc: String) -> [UInt8] {
        let sn = Array(serialNumber.prefix(16).utf8)
        let appEncBytes = Array(appEnc.utf8)
        let joined = sn + appEncBytes
        return Array(SHA1.hash(joined).prefix(16))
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

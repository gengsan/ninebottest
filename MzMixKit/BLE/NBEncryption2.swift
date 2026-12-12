import Foundation
import CryptoKit
import CommonCrypto

/// NB Encryption2 协议栈 — 原生移植（来源：MzMixKitWeb/nbprotocol.js ← EVWD1337/NinebotDebug v2.6.8）
/// v1.3.0：与 legacy V3 链路完全隔离——独立 GATT 会话、独立帧格式、独立密钥链。
/// 关键次序约定（b62 教训的镜像）：本栈 counterXor/mac 均由 JS 参考实现逐行对齐，
/// Node 参考向量见 NBSelfTest.swift。
enum NBConstants {
    static let apkConstant: [UInt8] = [0x97, 0xCF, 0xB8, 0x02, 0x84, 0x41, 0x43, 0xDE,
                                       0x56, 0x00, 0x2B, 0x3B, 0x34, 0x78, 0x0A, 0x5D]
    static let protocol2BtId: UInt8 = 0x3E
    static let disBoardId: UInt8 = 0x01
    static let tireBoardId: UInt8 = 0x04
}

enum NBError: LocalizedError {
    case invalidPlainFrame
    case frameTooShort
    case counterOutOfRange
    case sessionNotEstablished
    case notAuthenticated(String)
    var errorDescription: String? {
        switch self {
        case .invalidPlainFrame: return "明文帧头必须是 5A A5"
        case .frameTooShort: return "加密帧过短（<9 字节）"
        case .counterOutOfRange: return "counter 超出 1..0xFFFF"
        case .sessionNotEstablished: return "Encryption2 会话尚未建立"
        case .notAuthenticated(let m): return m
        }
    }
}

/// AES-128-ECB 单块加密（16B→16B）。CryptoKit 无 ECB，走 CommonCrypto one-shot。
func nbAesEcbBlock(key: [UInt8], block: [UInt8]) -> [UInt8] {
    var keyPadded = Array(key.prefix(16))
    var blockPadded = Array(block.prefix(16))
    if keyPadded.count < 16 { keyPadded.append(contentsOf: Array(repeating: 0, count: 16 - keyPadded.count)) }
    if blockPadded.count < 16 { blockPadded.append(contentsOf: Array(repeating: 0, count: 16 - blockPadded.count)) }
    var out = [UInt8](repeating: 0, count: 16)
    var moved = 0
    let status = keyPadded.withUnsafeBufferPointer { kb in
        blockPadded.withUnsafeBufferPointer { bb in
            out.withUnsafeMutableBufferPointer { ob in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                        kb.baseAddress, 16, nil, bb.baseAddress, 16, ob.baseAddress, 16, &moved)
            }
        }
    }
    precondition(status == kCCSuccess, "AES-ECB 单块加密失败 status=\(status)")
    return out
}

func nbSha1(_ data: [UInt8]) -> [UInt8] {
    Array(Insecure.SHA1.hash(data: Data(data)))
}

func nbHex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02X", $0) }.joined()
}

/// hex 字符串 → 字节（奇数长度/非法字符返回 nil）。b84 密钥库使用。
func nbHexDecode(_ hex: String) -> [UInt8]? {
    let u = hex.uppercased()
    guard u.count % 2 == 0, !u.isEmpty else { return nil }
    var out = [UInt8](); out.reserveCapacity(u.count / 2)
    var i = u.startIndex
    while i < u.endIndex {
        let n = u.index(after: i)
        guard let b = UInt8(u[i...u.index(before: n)], radix: 16) else { return nil }
        out.append(b); i = n
    }
    return out
}

/// 名材料策略（b131）
/// PRE_COMM 初始掩码的密钥来源是「广播名」，但两个参考实现取名方式不同：
/// - NinebotDebug（EVWD1337，本项目原实现）：取广播名**前** 16 字节
/// - NinebotDash（zyfzsi）：取广播名**后** 16 字节（实车验证于 Gen2 车型如 MMAX90）
/// 名字 ≤16 字符时两者等价（整名右补 0），名字更长时掩码不同 → 车机不应答 PRE_COMM。
enum NBKeyVariant: String {
    case suffix   // 后 16 字节（默认，NinebotDash）
    case prefix   // 前 16 字节（NinebotDebug）
}

/// Encryption2 会话密码学（对齐 nbprotocol.js Encryption2.prototype.*）
final class NBEncryption2 {
    let first16: [UInt8]
    let fallbackPassword: [UInt8]
    private(set) var initialMask: [UInt8] = []
    private(set) var variant: NBKeyVariant = .suffix
    private(set) var sessionKey: [UInt8]?
    private(set) var authParameter: [UInt8]?

    init(bluetoothName: String, variant: NBKeyVariant = .suffix) {
        let a = Array(bluetoothName.utf8.map { $0 <= 0x7F ? UInt8($0) : UInt8(0x3F) })
        var f16 = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(16, a.count) { f16[i] = a[i] }
        first16 = f16
        fallbackPassword = a.count > 16 ? Array(a[(a.count - 16)..<a.count]) : f16
        self.variant = variant
        applyVariant()
    }

    /// 按名材料策略重算 PRE_COMM 初始掩码。
    private func applyVariant() {
        let material = variant == .prefix ? first16 : fallbackPassword
        let key = Array(nbSha1(material + NBConstants.apkConstant).prefix(16))
        initialMask = nbAesEcbBlock(key: key, block: NBConstants.apkConstant)
    }

    /// 切换名材料策略（PRE_COMM 无应答时由会话层自动探测）。
    func setVariant(_ v: NBKeyVariant) {
        guard v != variant else { return }
        variant = v
        applyVariant()
    }

    func establish(password16: [UInt8], auth16: [UInt8]) throws {
        guard password16.count == 16, auth16.count == 16 else { throw NBError.sessionNotEstablished }
        sessionKey = Array(nbSha1(password16 + auth16).prefix(16))
        authParameter = auth16
    }

    func establishPairing(auth16: [UInt8]) throws {
        try establish(password16: fallbackPassword, auth16: auth16)
    }

    private func requireSession() throws {
        guard sessionKey != nil, authParameter != nil else { throw NBError.sessionNotEstablished }
    }

    /// 初始帧：wire = head(3) + XOR(body, initialMask) + [00 00 ~sum_lo ~sum_hi 00 00]
    func encryptInitial(_ plain: [UInt8]) throws -> [UInt8] {
        guard plain.count >= 3, plain[0] == 0x5A, plain[1] == 0xA5 else { throw NBError.invalidPlainFrame }
        let body = Array(plain[3...])
        var encrypted = [UInt8](repeating: 0, count: body.count)
        var sum: UInt16 = 0
        for i in 0..<body.count {
            encrypted[i] = body[i] ^ initialMask[i & 15]
            sum &+= UInt16(body[i])
        }
        let comp = ~sum
        return Array(plain[0..<3]) + encrypted + [0, 0, UInt8(comp & 0xFF), UInt8((comp >> 8) & 0xFF), 0, 0]
    }

    func decryptInitial(_ wire: [UInt8]) throws -> [UInt8] {
        guard wire.count >= 9 else { throw NBError.frameTooShort }
        var plain = Array(wire[0..<(wire.count - 6)])
        for i in 3..<plain.count { plain[i] ^= initialMask[(i - 3) & 15] }
        return plain
    }

    private func nonce(_ counter: Int) -> [UInt8] {
        var n = [UInt8](repeating: 0, count: 13)
        n[2] = UInt8((counter >> 8) & 0xFF)
        n[3] = UInt8(counter & 0xFF)
        if let ap = authParameter {
            for i in 0..<8 { n[4 + i] = ap[i] }
        }
        return n
    }

    /// CTR 模式流加密：block=[01|nonce13|00|blockIndex]
    func counterXor(counter: Int, body: [UInt8]) throws -> [UInt8] {
        try requireSession()
        let n = nonce(counter)
        var out = [UInt8](repeating: 0, count: body.count)
        var blockIndex = 1
        var offset = 0
        while offset < body.count {
            var block = [UInt8](repeating: 0, count: 16)
            block[0] = 1
            for i in 0..<13 { block[1 + i] = n[i] }
            block[15] = UInt8(blockIndex & 0xFF)
            let mask = nbAesEcbBlock(key: sessionKey!, block: block)
            let len = min(16, body.count - offset)
            for j in 0..<len { out[offset + j] = body[offset + j] ^ mask[j] }
            offset += 16
            blockIndex += 1
        }
        return out
    }

    /// CBC-MAC 变体：block[0]=0x59 头块 → 逐块 XOR 链 → tag=state[0..4]^mask[0..4]
    func mac(counter: Int, plain: [UInt8]) throws -> [UInt8] {
        try requireSession()
        let n = nonce(counter)
        var block = [UInt8](repeating: 0, count: 16)
        block[0] = 0x59
        for i in 0..<13 { block[1 + i] = n[i] }
        block[15] = UInt8((plain.count - 3) & 0xFF)
        var state = nbAesEcbBlock(key: sessionKey!, block: block)
        let header = Array(plain[0..<3])
        var hb = [UInt8](repeating: 0, count: 16)
        for i in 0..<3 { hb[i] = header[i] }
        state = nbAesEcbBlock(key: sessionKey!, block: (0..<16).map { state[$0] ^ hb[$0] })
        var offset = 3
        while offset < plain.count {
            let len = min(16, plain.count - offset)
            var bodyBlock = [UInt8](repeating: 0, count: 16)
            for j in 0..<len { bodyBlock[j] = plain[offset + j] }
            state = nbAesEcbBlock(key: sessionKey!, block: (0..<16).map { state[$0] ^ bodyBlock[$0] })
            offset += 16
        }
        block[0] = 1
        block[15] = 0
        let mask = nbAesEcbBlock(key: sessionKey!, block: block)
        var tag = [UInt8](repeating: 0, count: 4)
        for k in 0..<4 { tag[k] = state[k] ^ mask[k] }
        return tag
    }

    func encryptFrame(counter: Int, plain: [UInt8]) throws -> [UInt8] {
        try requireSession()
        guard plain.count >= 3, plain[0] == 0x5A, plain[1] == 0xA5 else { throw NBError.invalidPlainFrame }
        guard counter >= 1, counter <= 0xFFFF else { throw NBError.counterOutOfRange }
        let body = try counterXor(counter: counter, body: Array(plain[3...]))
        let tag = try mac(counter: counter, plain: plain)
        return Array(plain[0..<3]) + body + tag + [UInt8((counter >> 8) & 0xFF), UInt8(counter & 0xFF)]
    }

    struct DecryptedFrame {
        let counter: Int
        let valid: Bool
        let plain: [UInt8]
    }

    func decryptFrame(_ wire: [UInt8]) throws -> DecryptedFrame {
        try requireSession()
        guard wire.count >= 9 else { throw NBError.frameTooShort }
        let counter = (Int(wire[wire.count - 2]) << 8) | Int(wire[wire.count - 1])
        let body = try counterXor(counter: counter, body: Array(wire[3..<(wire.count - 6)]))
        let plain = Array(wire[0..<3]) + body
        let expected = try mac(counter: counter, plain: plain)
        var valid = true
        for i in 0..<4 where expected[i] != wire[wire.count - 6 + i] { valid = false }
        return DecryptedFrame(counter: counter, valid: valid, plain: plain)
    }
}

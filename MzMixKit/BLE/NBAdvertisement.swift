import Foundation

/// 九号/极核车机厂商广播解析（b131）
///
/// 车机在广播里带三种厂商头：
///   0x4E42 ("NB")  —— 载荷：[kind][ver]...
///   0x4E43 ("NC")  —— 载荷：[modelHi][modelLo][ver]
///   0x1F0F (TLV)  —— 载荷：[ver][TLV...]，TLV type0=型号码，type1/2/3=SN 片段
///
/// 载荷最后一字节是「前序字节之和的反码」校验和，校验不通过直接丢弃。
///
/// 用途：
///   1. 判定车机是否支持本地 0x5B/0x5C/0x5D 握手（协议版本 2 或 3）
///   2. 取型号码 → 九号专用扫描能识别不在白名单里的老车型（如机械式二代）
///   3. 取广播声明的 SN 长度 → 与 0x5B 回包长度互相印证
///   4. 通电状态 → 提示用户车机是否已唤醒
struct NBAdvInfo: Equatable {
    /// 广播声明的协议版本（2 = V2 握手，3 = V3 握手，其余为更老协议）
    var protocolVersion: UInt8 = 0
    /// 16 位型号码（低 4 位通常与 SN 前 4 位一致）
    var modelCode: UInt16?
    /// 广播声明的序列号字节长度
    var snLength: Int?
    /// 车机电源是否已接通
    var powerConnected = false

    /// 本地 0x5B→0x5C→0x5D 握手是否可用（协议版本 2 或 3）
    var supportsLocalHandshake: Bool { protocolVersion == 2 || protocolVersion == 3 }

    /// 型号代号（如 "0WDA"）——型号码高 8 位为 ASCII 字符，低 8 位为 ASCII 字符
    var modelCodeText: String? {
        guard let modelCode else { return nil }
        let hi = UInt8((modelCode >> 8) & 0xFF)
        let lo = UInt8(modelCode & 0xFF)
        guard let hiScalar = UnicodeScalar(hi), let loScalar = UnicodeScalar(lo),
              hiScalar.value >= 0x20, hiScalar.value < 0x7F,
              loScalar.value >= 0x20, loScalar.value < 0x7F else { return nil }
        return String([hiScalar, loScalar])
    }

    /// 解析 CoreBluetooth 的 manufacturerData（首两字节为厂商 ID 的线上字节序）
    static func parse(_ data: Data) -> NBAdvInfo? {
        let raw = [UInt8](data)
        guard raw.count >= 4 else { return nil }
        let vendorID = (UInt16(raw[0]) << 8) | UInt16(raw[1])
        let payload = Array(raw[2...])
        guard payload.count >= 2 else { return nil }
        var sum: UInt8 = 0
        for b in payload[0..<(payload.count - 1)] { sum = sum &+ b }
        guard (~sum) == payload[payload.count - 1] else { return nil }
        let body = Array(payload[0..<(payload.count - 1)])
        switch vendorID {
        case 0x4E42: return parseNB(body)
        case 0x4E43: return parseNC(body)
        case 0x1F0F: return parseTLV(body)
        default: return nil
        }
    }

    private static func parseNB(_ body: [UInt8]) -> NBAdvInfo? {
        guard body.count >= 2 else { return nil }
        var info = NBAdvInfo()
        info.protocolVersion = body[1]
        let kind = body[0]
        if kind >= 1 && kind <= 15 {
            guard body.count >= 4 else { return nil }
            info.modelCode = (UInt16(kind) << 8) | UInt16(body[3])
        } else {
            info.modelCode = UInt16(kind)
        }
        if kind == 51, body.count >= 3 {
            info.powerConnected = (body[2] & 0x04) != 0
        }
        return info
    }

    private static func parseNC(_ body: [UInt8]) -> NBAdvInfo? {
        guard body.count >= 3 else { return nil }
        var info = NBAdvInfo()
        info.modelCode = (UInt16(body[0]) << 8) | UInt16(body[1])
        info.protocolVersion = body[2]
        return info
    }

    private static func parseTLV(_ body: [UInt8]) -> NBAdvInfo? {
        guard !body.isEmpty else { return nil }
        var info = NBAdvInfo()
        info.protocolVersion = body[0] & 0x0F
        var pos = 1
        while pos < body.count {
            let marker = body[pos]
            pos += 1
            let type = marker >> 5
            let len = Int(marker & 0x1F)
            guard pos + len <= body.count else { return nil }
            let value = Array(body[pos..<(pos + len)])
            pos += len
            switch type {
            case 0:
                guard len == 2 else { return nil }
                info.modelCode = (UInt16(value[0]) << 8) | UInt16(value[1])
            case 1, 2, 3:
                // 身份 TLV：以最后一个为准（与车机固件的 SN 长度约定一致）
                if len > 0 { info.snLength = len }
            default:
                break
            }
        }
        return info
    }
}

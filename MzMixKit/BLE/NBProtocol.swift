import Foundation

/// NB 帧构造/解析 + 遥测规格表 + 胎压解码（对齐 nbprotocol.js / nbdebug.js b84-b114）
enum NBProtocol {
    // 帧构造：[5A,A5,len,0x3E,board,cmd,index] + data；len = 4 字节路由头 + data
    static func buildBoardPlainFrame(board: UInt8, command: UInt8, index: UInt8, data: [UInt8]) -> [UInt8] {
        precondition(data.count <= 255, "NB 单包数据超过 255 字节")
        return [0x5A, 0xA5, UInt8(4 + data.count), NBConstants.protocol2BtId, board, command, index] + data
    }

    struct PlainFrame {
        let len: Int
        let source: UInt8
        let target: UInt8
        let command: UInt8
        let index: UInt8
        let data: [UInt8]
    }

    static func parsePlainFrame(_ plain: [UInt8]) -> PlainFrame? {
        guard plain.count >= 7, plain[0] == 0x5A, plain[1] == 0xA5 else { return nil }
        let len = Int(plain[2])
        guard plain.count == len + 7 else { return nil }
        return PlainFrame(len: len, source: plain[3], target: plain[4],
                          command: plain[5], index: plain[6], data: Array(plain[7...]))
    }

    // ---- 九号原厂胎压：压力 8bit×0.02bar（0=无传感器），温度 8bit−40℃；低字节后轮/高字节前轮 ----
    struct TireReading {
        let frontBar: Double?
        let rearBar: Double?
        let frontTemp: Int?
        let rearTemp: Int?
        let offset: Int
        let raw: [UInt8]
        let score: Int
    }

    static func decodeTire(_ data: [UInt8]) -> TireReading? {
        guard data.count >= 4 else { return nil }
        var best: TireReading?
        var off = 0
        while off + 3 < data.count {
            let fp = Int(data[off + 1]), rp = Int(data[off])
            let ft = Int(data[off + 3]), rt = Int(data[off + 2])
            let fb = Double(fp) * 0.02, rb = Double(rp) * 0.02
            let fv = ft - 40, rv = rt - 40
            let okF = fp == 0 || (fb >= 1.2 && fb <= 3.6)
            let okR = rp == 0 || (rb >= 1.2 && rb <= 3.6)
            let okT = (fp == 0 || (fv >= -10 && fv <= 90)) && (rp == 0 || (rv >= -10 && rv <= 90))
            if okF && okR && okT {
                let score = (fp != 0 && rp != 0 ? 3 : 0) + (fp == rp ? 1 : 0)
                    + (fv >= 0 && fv <= 60 ? 1 : 0) + (rv >= 0 && rv <= 60 ? 1 : 0)
                if best == nil || score > best!.score {
                    best = TireReading(frontBar: fp == 0 ? nil : (fb * 100).rounded() / 100,
                                       rearBar: rp == 0 ? nil : (rb * 100).rounded() / 100,
                                       frontTemp: fp == 0 ? nil : fv,
                                       rearTemp: rp == 0 ? nil : rv,
                                       offset: off, raw: [UInt8(fp), UInt8(rp), UInt8(ft), UInt8(rt)],
                                       score: score)
                }
            }
            off += 1
        }
        return best
    }

    // ---- 遥测规格表（nbdebug.js NB_TELEMETRY，b114 胎压另列） ----
    struct TelemetrySpec {
        let field: String
        let register: UInt8
        let length: Int
        let scale: Double
        let signed: Bool
        let board: UInt8
        let label: String
        let unit: String
        /// 连续刷新周期 ms：250 快层 / 2000 中层 / 30000 慢层（nbdebug.js CONT_PERIODS）
        var periodMs: Int { NBContPeriods.byRegister[register] ?? 30000 }
    }

    static let disBoard = NBConstants.disBoardId

    static let telemetrySpecs: [TelemetrySpec] = [
        TelemetrySpec(field: "speedKmh", register: 0x26, length: 2, scale: 0.1, signed: false, board: disBoard, label: "车速", unit: "km/h"),
        TelemetrySpec(field: "batteryPercent", register: 0xB5, length: 2, scale: 1, signed: false, board: disBoard, label: "电量", unit: "%"),
        TelemetrySpec(field: "powerWatts", register: 0xBD, length: 2, scale: 1, signed: true, board: disBoard, label: "功率", unit: "W"),
        TelemetrySpec(field: "rangeKm", register: 0xAF, length: 2, scale: 0.1, signed: false, board: disBoard, label: "精准续航", unit: "km"),
        TelemetrySpec(field: "voltage", register: 0xB1, length: 2, scale: 0.01, signed: false, board: disBoard, label: "总线电压 0xB1", unit: "V"),
        TelemetrySpec(field: "voltageAlt", register: 0x33, length: 2, scale: 0.01, signed: false, board: disBoard, label: "电压 0x33 保护板源", unit: "V"),
        TelemetrySpec(field: "odometer", register: 0xB7, length: 4, scale: 0.001, signed: false, board: disBoard, label: "总里程", unit: "km"),
        TelemetrySpec(field: "speedLock", register: 0x93, length: 2, scale: 1, signed: false, board: disBoard, label: "限速锁 0x93", unit: "km/h"),
        TelemetrySpec(field: "ratedSpeed", register: 0x48, length: 2, scale: 0.1, signed: false, board: disBoard, label: "额定上限 0x48", unit: "km/h")
    ]

    static func spec(field: String) -> TelemetrySpec? {
        telemetrySpecs.first { $0.field == field }
    }

    /// READ_ACK 明文 [5A,A5,len,src,dst,04,reg,...value]，值小端无长度前缀
    static func decodeNbTelemetry(spec: TelemetrySpec, frame: [UInt8]) -> (field: String, value: Double, raw: Int)? {
        guard frame.count >= 9 else { return nil }
        let data = Array(frame[7...])
        guard data.count >= 2 else { return nil }
        let n = min(spec.length, data.count)
        guard n >= 2 else { return nil }
        var raw = 0
        for j in 0..<n { raw += Int(data[j]) * (1 << (8 * j)) }
        var value = Double(raw) * spec.scale
        if spec.signed && raw >= (1 << (8 * n - 1)) {
            value = (Double(raw) - pow(2.0, Double(8 * n))) * spec.scale
        }
        if spec.field == "batteryPercent" { value = value.rounded() }
        return (spec.field, value, raw)
    }
}

/// 连续刷新分层周期（nbdebug.js b91 CONT_PERIODS）
enum NBContPeriods {
    // b76 省电：快层 250→400ms（对齐网页 web-b123，2.5Hz 骑行仍接近实时，减少 BLE 唤醒约 40%）
    static let byRegister: [UInt8: Int] = [0x26: 400, 0xBD: 400, 0xB1: 400, 0x33: 400,
                                           0xB5: 2000, 0xAF: 2000, 0x93: 2000, 0x48: 2000]
    static let tirePeriodMs = 2000
    static let tireMissLimit = 3
    static let tireCooldownMs = 10 * 60 * 1000
}

import Foundation

/// 一条寄存器读取规格。对应 IPA 中的 `NinebotRegisterSpec`。
///
/// board / register 采用九号 BLE 的"板号 + 寄存器号"二级寻址。
/// length 是期望返回的字节数；enabled=false 的条目只保留作探测候选，不进常规轮询。
struct NinebotRegisterSpec: Codable, Equatable, Hashable {
    var board: UInt8
    var register: UInt8
    var length: UInt8
    var enabled: Bool
    var scale: Double
    var littleEndian: Bool
    var label: String

    init(board: UInt8,
         register: UInt8,
         length: UInt8 = 2,
         enabled: Bool = true,
         scale: Double = 1,
         littleEndian: Bool = true,
         label: String = "") {
        self.board = board
        self.register = register
        self.length = length
        self.enabled = enabled
        self.scale = scale
        self.littleEndian = littleEndian
        self.label = label
    }

    var key: String { String(format: "%02X:%02X", board, register) }
}

/// 需要读取的遥测字段集合。
enum NinebotTelemetryField: String, Codable, CaseIterable {
    case speedKmh
    case powerWatts
    case batteryPercent
    case busVoltage
    case boardVoltage
    case bmsVoltage
    case estimatedRangeKm
    case mainPowerOn
    case lockStatus
    case maxSpeed
    case avgSpeed
    case tripDistance
    case tripDuration
}

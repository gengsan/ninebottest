import Foundation

/// 车型寄存器配置。结构对齐 IPA 的 `NinebotVehicleProfile`，
/// 但预设换成 2024 款 Mz MIX 的实车定标值（见 README「证据等级」）。
struct NinebotVehicleProfile: Codable {
    enum Preset: String, Codable, CaseIterable {
        case mzMix2024 = "mzmix_2024"
        case mainstream2W = "mainstream_2w"
        case custom = "custom"

        var displayName: String {
            switch self {
            case .mzMix2024: return "2024 款 Mz MIX"
            case .mainstream2W: return "通用两轮"
            case .custom: return "自定义"
            }
        }
    }

    var preset: Preset
    var bleBoard: UInt8
    var disBoard: UInt8
    var vcuBoard: UInt8
    var tftBoard: UInt8
    var bmsBoards: [UInt8]

    var speedReg: NinebotRegisterSpec
    var powerReg: NinebotRegisterSpec
    var batteryReg: NinebotRegisterSpec
    var voltageReg: NinebotRegisterSpec
    var estimatedRangeReg: NinebotRegisterSpec
    var mainPowerReg: NinebotRegisterSpec
    var disStatusReg: NinebotRegisterSpec

    /// 额外寄存器（IPA defaultTwoWheeler 实证共 11 个：
    /// 0x26/0xBD/0xB5/0x33/0xAF/0x25/0x24/0x27/0xB9/0xBA/0xB2）。
    /// 这些本车未定标，默认 enabled=false，仅保留供实车探测。
    var extraRegisters: [NinebotRegisterSpec]

    var voltageScale: Double
    var autoProbeVoltageRegister: Bool

    /// 电压探测候选：IPA 实证的 board1 0x33/0xB1 与 board 5/6/7 的 0x1A。
    /// 是否在本车有回包需实车确认，故默认 enabled=false，不进常规轮询。
    var voltageProbeCandidates: [NinebotRegisterSpec]

    static var mzMix2024: NinebotVehicleProfile {
        NinebotVehicleProfile(
            preset: .mzMix2024,
            bleBoard: 0x01,
            disBoard: 0x01,
            vcuBoard: 0x03,
            tftBoard: 0x3E,
            bmsBoards: [0x05, 0x06, 0x07],
            speedReg: NinebotRegisterSpec(board: 0x01, register: 0x26, length: 2, scale: 0.1, label: "车速"),
            powerReg: NinebotRegisterSpec(board: 0x01, register: 0xBD, length: 2, scale: 1, label: "功率"),
            batteryReg: NinebotRegisterSpec(board: 0x01, register: 0xB5, length: 1, scale: 1, label: "电量"),
            voltageReg: NinebotRegisterSpec(board: 0x01, register: 0xB1, length: 2, scale: 0.01, label: "总线电压"),
            estimatedRangeReg: NinebotRegisterSpec(board: 0x01, register: 0xAF, length: 2, scale: 1, label: "续航"),
            mainPowerReg: NinebotRegisterSpec(board: 0x03, register: 0x00, length: 1, label: "主电源"),
            disStatusReg: NinebotRegisterSpec(board: 0x01, register: 0xB2, length: 1, label: "锁车/电源"),
            extraRegisters: [
                NinebotRegisterSpec(board: 0x01, register: 0x25, length: 2, enabled: false, label: "0x25"),
                NinebotRegisterSpec(board: 0x01, register: 0x24, length: 2, enabled: false, label: "0x24"),
                NinebotRegisterSpec(board: 0x01, register: 0x27, length: 2, enabled: false, label: "0x27"),
                NinebotRegisterSpec(board: 0x01, register: 0xB9, length: 2, enabled: false, label: "0xB9"),
                NinebotRegisterSpec(board: 0x01, register: 0xBA, length: 2, enabled: false, label: "0xBA"),
            ],
            voltageScale: 0.01,
            autoProbeVoltageRegister: true,
            voltageProbeCandidates: [
                NinebotRegisterSpec(board: 0x01, register: 0x33, length: 2, enabled: false, scale: 0.01, label: "板1电压 0x33"),
                NinebotRegisterSpec(board: 0x01, register: 0xB1, length: 2, enabled: false, scale: 0.01, label: "板1总线 0xB1"),
                NinebotRegisterSpec(board: 0x05, register: 0x1A, length: 2, enabled: false, scale: 0.1, label: "BMS1 0x1A"),
                NinebotRegisterSpec(board: 0x06, register: 0x1A, length: 2, enabled: false, scale: 0.1, label: "BMS2 0x1A"),
                NinebotRegisterSpec(board: 0x07, register: 0x1A, length: 2, enabled: false, scale: 0.1, label: "BMS3 0x1A"),
            ]
        )
    }

    /// 通用两轮预设，对齐 IPA 的 `defaultTwoWheeler`（speed 0x26 / power 0xBD /
    /// battery 0xB5 / voltage 0x33 / range 0xAF）。
    static var mainstream2W: NinebotVehicleProfile {
        var p = mzMix2024
        p.preset = .mainstream2W
        p.voltageReg = NinebotRegisterSpec(board: 0x01, register: 0x33, length: 2, scale: 0.01, label: "板1电压")
        p.voltageScale = 0.01
        return p
    }

    func spec(for field: NinebotTelemetryField) -> NinebotRegisterSpec? {
        switch field {
        case .speedKmh: return speedReg
        case .powerWatts: return powerReg
        case .batteryPercent: return batteryReg
        case .busVoltage: return voltageReg
        case .estimatedRangeKm: return estimatedRangeReg
        case .mainPowerOn: return mainPowerReg
        case .lockStatus: return disStatusReg
        case .maxSpeed, .avgSpeed, .tripDistance, .tripDuration, .boardVoltage, .bmsVoltage:
            return nil
        }
    }
}

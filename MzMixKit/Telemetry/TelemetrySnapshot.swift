import Foundation

enum TelemetrySource: String, Codable {
    case ble
    case gps
    case simulated
}

enum BatterySourceKind: String, Codable {
    case blePercent
    case voltageEstimated
    case manual
}

/// 一帧遥测快照。字段命名对齐 IPA 的 `TelemetrySnapshot`，
/// 便于把 IPA 的主题渲染 / 导航 HUD 逻辑直接照搬。
struct TelemetrySnapshot: Equatable {
    var speedKmh: Double = 0
    var maxSpeedKmh: Double = 0
    var avgSpeedKmh: Double = 0
    var tripDistanceKm: Double = 0
    var tripDurationSec: Double = 0
    var headingDegrees: Double = 0
    var gpsAccuracyMeters: Double = 0
    var hasGPSFix: Bool = false
    var leanAngleDeg: Double = 0

    var vehiclePowerWatts: Double? = nil
    var peakPowerWatts: Double = 0
    var peakRegenWatts: Double = 0

    var vehicleBatteryPercent: Int? = nil
    /// 车机原始上报 SOC（校准前），校准显示值 = 原始 + 学习偏移。
    var rawReportedBatteryPercent: Int? = nil
    var vehicleBatteryVoltage: Double? = nil
    var batterySourceKind: BatterySourceKind = .blePercent
    var batteryNominalVoltage: Int? = nil
    var batteryIsEstimated: Bool = false
    var vehicleRangeKm: Double? = nil
    var vehicleMainPowerOn: Bool? = nil

    var bleConnected: Bool = false
    var batteryLevel: Double = 0
    var isCharging: Bool = false
    var speedHistory: [Double] = []
    var timestamp: Date = Date()
    var isSimulated: Bool = false
    var dashboardConnected: Bool = false
    var maxScaleKmh: Double = 60
    var telemetrySource: TelemetrySource = .ble

    /// 功率读数：优先车机 0xBD，无数据时用加速度估算回退（IPA 的 `computePowerReading`）。
    var powerReading: PowerReading {
        if let w = vehiclePowerWatts {
            return PowerReading(watts: w, isEstimated: false)
        }
        let estimated = estimatePowerFromAccel()
        return PowerReading(watts: estimated, isEstimated: true)
    }

    private func estimatePowerFromAccel() -> Double {
        // 0.95 的滚动惯性 + 速度平方风阻近似；仅作无 BLE 功率时的回退显示。
        let v = max(0, speedKmh) / 3.6
        let a = speedHistory.count >= 2
            ? (speedHistory[speedHistory.count - 1] - speedHistory[speedHistory.count - 2]) / 3.6
            : 0
        return max(0, 95.0 * 18.0 * a * v + 0.42 * v * v * v)
    }
}

struct PowerReading: Equatable {
    var watts: Double
    var isEstimated: Bool
}

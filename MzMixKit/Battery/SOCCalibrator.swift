import Foundation

/// 电量校准状态（UI 展示用）。
struct BatteryCalibrationStatus: Equatable {
    var reportedPercent: Int? = nil      // 车机上报 SOC
    var ocvPercent: Int? = nil           // OCV 电压查表估算
    var driftPercent: Int? = nil         // 最新一次 OCV − 上报
    var learnedOffsetPercent: Int = 0    // 已学习的修正量（应用到显示值）
    var sampleCount: Int = 0             // 参与学习的有效样本数
    var calibratedPercent: Int? = nil    // 校准后显示值
    var isAutoLearned: Bool = false
    var lastNote: String? = nil
}

/// SOC 校准器。
///
/// 思路对齐 IPA v1.4.1 的 `estimatedSoc` / `resetEstimator`：
/// 车机上报的 SOC 来自 BMS 安时积分，长期使用会漂移；静止时电池开路电压
/// （OCV）接近真值，查表估算可作为参照。校准器在「静止 + 低载」条件下
/// 采集两者的偏差样本，学出偏移量并持久化：
///   校准显示值 = 车机上报值 + 学习到的偏移（±20% 钳位）
/// 支持两种途径：行驶中自动采样学习（≥3 个一致样本）、设置页手动一键校准。
struct SOCCalibrator {
    /// 学习参数（保守取值，宁可学得慢也不学错）。
    static let maxSamples = 6
    static let minSamplesToLearn = 3
    static let maxSpreadPercent = 6.0      // 样本极差超过此值视为不稳定，不学习
    static let minCaptureInterval: Double = 60   // 采样最小间隔（秒）
    static let offsetClamp = 20

    private var samples: [(uptime: Double, drift: Double)] = []
    private var lastCaptureUptime: Double = -999
    private var lastLearnedOffset: Int = 0

    private(set) var learnedOffsetPercent: Int
    private(set) var sampleCount: Int
    private(set) var isAutoLearned: Bool

    // MARK: - 持久化

    private static let kOffset = "socCalibOffsetPercent"
    private static let kSamples = "socCalibSampleCount"
    private static let kAuto = "socCalibIsAutoLearned"

    init() {
        let d = UserDefaults.standard
        learnedOffsetPercent = min(max(d.integer(forKey: Self.kOffset), -Self.offsetClamp), Self.offsetClamp)
        sampleCount = d.integer(forKey: Self.kSamples)
        isAutoLearned = d.bool(forKey: Self.kAuto)
        lastLearnedOffset = learnedOffsetPercent
    }

    private mutating func persist() {
        let d = UserDefaults.standard
        d.set(learnedOffsetPercent, forKey: Self.kOffset)
        d.set(sampleCount, forKey: Self.kSamples)
        d.set(isAutoLearned, forKey: Self.kAuto)
    }

    // MARK: - 采样与学习

    /// 每次同时拿到「车机上报电量 + 电压估算」时喂入。
    /// 静止 + 低载时自动采集偏差样本；样本足够且一致时学习偏移。
    mutating func feed(reportedPercent: Int,
                       estimate: BatteryEstimate,
                       speedKmh: Double,
                       powerWatts: Double,
                       config: BatterySettingsConfig,
                       uptime: Double) -> BatteryCalibrationStatus {
        let drift = estimate.exactPercent - Double(reportedPercent)
        let ocv = Int(estimate.exactPercent.rounded())

        // 自动采样条件：静止、低载（充电/放电大电流都不采，电压失真）
        if speedKmh < 1.0,
           abs(powerWatts) < config.lowLoadThresholdWatts,
           uptime - lastCaptureUptime >= Self.minCaptureInterval {
            samples.append((uptime, drift))
            lastCaptureUptime = uptime
            if samples.count > Self.maxSamples { samples.removeFirst() }
        }

        var note: String? = nil
        // 学习条件：≥3 样本且极差 ≤6%（电池平台电压平坦段天然满足）
        if samples.count >= Self.minSamplesToLearn {
            let drifts = samples.map { $0.drift }
            let spread = (drifts.max() ?? 0) - (drifts.min() ?? 0)
            if spread <= Self.maxSpreadPercent {
                let mean = drifts.reduce(0, +) / Double(drifts.count)
                let candidate = Int(mean.rounded())
                let clamped = min(max(candidate, -Self.offsetClamp), Self.offsetClamp)
                if clamped != learnedOffsetPercent {
                    learnedOffsetPercent = clamped
                    sampleCount = samples.count
                    isAutoLearned = true
                    persist()
                    note = "电量自动校准：学习到偏移 \(clamped >= 0 ? "+" : "")\(clamped)%（\(samples.count) 个一致样本，极差 \(Int(spread))%）"
                } else {
                    sampleCount = samples.count
                }
            }
        }

        var status = makeStatus(reported: reportedPercent, ocv: ocv)
        status.lastNote = note
        return status
    }

    /// 手动一键校准：以「当前 OCV 估算」为真值，立即设定偏移并持久化。
    mutating func manualCalibrate(reportedPercent: Int,
                                  estimate: BatteryEstimate) -> BatteryCalibrationStatus {
        let target = Int(estimate.exactPercent.rounded())
        let candidate = target - reportedPercent
        learnedOffsetPercent = min(max(candidate, -Self.offsetClamp), Self.offsetClamp)
        isAutoLearned = false
        sampleCount = max(sampleCount, 1)
        samples.removeAll()
        persist()
        var status = makeStatus(reported: reportedPercent, ocv: target)
        status.lastNote = "手动校准完成：偏移 \(learnedOffsetPercent >= 0 ? "+" : "")\(learnedOffsetPercent)%（OCV \(target)% vs 上报 \(reportedPercent)%）"
        return status
    }

    /// 清除校准数据，恢复车机原始上报值。
    mutating func reset() -> BatteryCalibrationStatus {
        samples.removeAll()
        learnedOffsetPercent = 0
        sampleCount = 0
        isAutoLearned = false
        lastCaptureUptime = -999
        persist()
        var status = BatteryCalibrationStatus()
        status.lastNote = "校准数据已清除"
        return status
    }

    // MARK: - 私有

    private func makeStatus(reported: Int, ocv: Int) -> BatteryCalibrationStatus {
        var s = BatteryCalibrationStatus()
        s.reportedPercent = reported
        s.ocvPercent = ocv
        s.driftPercent = ocv - reported
        s.learnedOffsetPercent = learnedOffsetPercent
        s.sampleCount = sampleCount
        s.isAutoLearned = isAutoLearned
        if learnedOffsetPercent != 0 {
            s.calibratedPercent = min(max(reported + learnedOffsetPercent, 0), 100)
        } else {
            s.calibratedPercent = reported
        }
        return s
    }
}

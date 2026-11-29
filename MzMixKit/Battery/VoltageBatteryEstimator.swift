import Foundation

/// 电池化学体系。对应 IPA `VoltageBatteryEstimator.Chemistry` 枚举 0/1/2。
/// 映射依据：chem0 断点 3.2–4.2V = 三元锂(NMC)；chem1 2.85–3.5V = 磷酸铁锂；
/// chem2 10.5–13.2V = 铅酸。（IPA 枚举 rawValue 与语义的对应为推断，值和顺序为实证）
enum BatteryChemistry: String, Codable, CaseIterable {
    case lithiumIon = "liion"     // chem0：3.20 – 4.20 V/节
    case lifepo4 = "lifepo4"      // chem1：2.85 – 3.50 V/节
    case leadAcid = "leadacid"    // chem2：10.5 – 13.2 V/块
}

/// 电池平台：标称电压档位。IPA 实证 platform = 标称电压整数 48/60/72。
enum BatteryPlatform: Int, Codable, CaseIterable {
    case v48 = 48
    case v60 = 60
    case v72 = 72
}

struct BatterySettingsConfig: Codable {
    /// IPA BatterySettingsConfig.default @0x100046fb0 实证：scanInterval=20.0, capacityAh=32.0
    var scanInterval: Double = 20.0
    var capacityAh: Double = 32.0

    /// 以下为 App 配置层字段（IPA 中 nominalVoltage/internalResistance 归属
    /// VoltageBatteryEstimator，不在此结构），保留便于 UI 配置。
    var nominalVoltage: Int = 60
    var seriesCount: Int = 17
    var chemistry: BatteryChemistry = .lithiumIon
    var smoothingAlpha: Double = 0.15
    var lowLoadThresholdWatts: Double = 200
}

struct BatteryEstimate {
    var percent: Int
    var exactPercent: Double
    var filteredVoltage: Double
    var compensatedVoltage: Double
    var nominalVoltage: Int
    var chemistry: BatteryChemistry
    var platform: BatteryPlatform
    var isEstimated: Bool
}

/// 用电压反推 SOC：11 点 OCV 断点表 + 内阻补偿。
/// 算法与常量来自 IPA v1.4.1 `VoltageBatteryEstimator`（反编译实证）：
/// - 断点池：chem0 @0x100259690 / chem1 @0x100259710 / chem2 @0x100259790（各 11 个 double）
/// - SOC 锚点 = index * 10（0,10,...,100），插值 @0x10004bd10
/// - soc = base + 10 * (V - Vlow) / (Vhigh - Vlow)，下限钳 0.0001
struct VoltageBatteryEstimator {
    private var filteredVoltage: Double? = nil
    private var lastUpdateUptime: Double = 0
    private var lockedAutoNominal: Int? = nil

    /// 11 点 OCV 断点表（IPA 常量池实证原始值）。
    /// 注意：这些是"单节/单块"电压量级，查表前需把整包电压归一化到同量级
    /// （见 `normalizedVoltage`）——归一化除数是需实车校准的点。
    static func voltageBreakpoints(chemistry: BatteryChemistry) -> [Double] {
        switch chemistry {
        case .lithiumIon:
            return [3.20, 3.48, 3.58, 3.63, 3.67, 3.72, 3.78, 3.86, 3.95, 4.06, 4.20]
        case .lifepo4:
            return [2.85, 3.12, 3.20, 3.23, 3.25, 3.27, 3.29, 3.31, 3.33, 3.36, 3.50]
        case .leadAcid:
            return [10.5, 11.4, 11.75, 11.98, 12.16, 12.32, 12.48, 12.64, 12.80, 12.98, 13.2]
        }
    }

    /// SOC 锚点：index * 10，从 0 到 100（IPA 实证，非 16/33/50/66/83）。
    static let socAnchorPercents: [Double] = (0...10).map { Double($0 * 10) }

    mutating func reset() {
        filteredVoltage = nil
        lastUpdateUptime = 0
        lockedAutoNominal = nil
    }

    mutating func update(voltageVolts: Double,
                         powerWatts: Double,
                         config: BatterySettingsConfig,
                         uptime: Double) -> BatteryEstimate {
        // EMA 低通；超过 scanInterval 未更新则重置滤波
        if uptime - lastUpdateUptime > config.scanInterval {
            filteredVoltage = nil
        }
        let alpha = min(max(config.smoothingAlpha, 0), 1)
        let filtered = filteredVoltage.map { $0 * (1 - alpha) + voltageVolts * alpha } ?? voltageVolts
        filteredVoltage = filtered
        lastUpdateUptime = uptime

        let nominal = config.nominalVoltage > 0 ? config.nominalVoltage : detectNominal(voltage: filtered)
        let platform = BatteryPlatform(rawValue: nominal) ?? .v60
        let chemistry = config.chemistry

        // 内阻补偿：轻载以上按 I=P/V 估算压降
        let rInternal = estimatedInternalResistanceOhms(capacityAh: config.capacityAh,
                                                         chemistry: chemistry)
        let isLowLoad = abs(powerWatts) < config.lowLoadThresholdWatts
        let current = isLowLoad ? 0 : abs(powerWatts) / max(filtered, 1)
        let compensated = filtered + current * rInternal

        let perCell = normalizedVoltage(compensated, chemistry: chemistry,
                                        seriesCount: config.seriesCount, nominal: nominal)
        let exact = Self.lookupOCVSocPercent(perCellVoltage: perCell, chemistry: chemistry)
        let percent = Int(exact.rounded())

        return BatteryEstimate(percent: percent,
                               exactPercent: exact,
                               filteredVoltage: filtered,
                               compensatedVoltage: compensated,
                               nominalVoltage: nominal,
                               chemistry: chemistry,
                               platform: platform,
                               isEstimated: true)
    }

    private func detectNominal(voltage: Double) -> Int {
        if voltage > 66 { return 72 }
        if voltage > 54 { return 60 }
        return 48
    }

    /// 把整包电压归一化到 OCV 表的量级。
    /// 锂电/铁锂按 seriesCount 求每节电压；铅酸按 (nominal/12) 求每块电压。
    /// 该归一化除数是 IPA 未逐指令确认的部分，需实车校准。
    private func normalizedVoltage(_ voltage: Double,
                                   chemistry: BatteryChemistry,
                                   seriesCount: Int,
                                   nominal: Int) -> Double {
        switch chemistry {
        case .lithiumIon, .lifepo4:
            return voltage / Double(max(1, seriesCount))
        case .leadAcid:
            return voltage / Double(max(1, nominal / 12))
        }
    }

    private func estimatedInternalResistanceOhms(capacityAh: Double,
                                                  chemistry: BatteryChemistry) -> Double {
        // 典型 20Ah 包 ~30mΩ，容量越大内阻越小（系数待 IPA 展开确认）
        let base = 0.030 * (20.0 / max(1, capacityAh))
        switch chemistry {
        case .lifepo4: return base * 0.7
        case .leadAcid: return base * 1.6
        case .lithiumIon: return base
        }
    }

    /// 11 点线性插值查表。IPA @0x10004bd10 实证：soc = base + 10*(V-Vlow)/(Vhigh-Vlow)。
    static func lookupOCVSocPercent(perCellVoltage: Double,
                                    chemistry: BatteryChemistry) -> Double {
        let table = voltageBreakpoints(chemistry: chemistry)
        guard table.count == socAnchorPercents.count else { return 0 }
        if perCellVoltage <= table.first! { return 0 }
        if perCellVoltage >= table.last! { return 100 }

        for i in 0..<(table.count - 1) {
            let v0 = table[i], v1 = table[i + 1]
            if perCellVoltage >= v0 && perCellVoltage <= v1 {
                let denom = max(v1 - v0, 0.0001)   // IPA 下限钳 0.0001
                return socAnchorPercents[i] + 10.0 * (perCellVoltage - v0) / denom
            }
        }
        return 0
    }
}

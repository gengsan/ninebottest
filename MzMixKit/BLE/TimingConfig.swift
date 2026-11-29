import Foundation

/// 协议时序参数。对齐 IPA 的 `TimingConfig.standard`（实例 @0x1002658e0，
/// init @0x1000215a8，逐 getter 偏移验证）。
///
/// 注意 v1.3.8 的旧值已被 v1.4.1 修正：
/// - registerCooldown: 2 → **15.0**
/// - maxConsecutiveMACErrors: 15 → **2**
/// - reconnectBase: 1.5 → **2.0**
/// - 新增 tftCommandTimeout / tftRetryDelay
struct TimingConfig {
    var authTimeout: Double = 5.0
    var requestTimeout: Double = 0.45
    var pollInterval: Double = 0.04
    var registerCooldown: Double = 15.0
    var maxRegisterCooldown: Double = 300.0
    var maxConsecutiveTimeouts: Int = 4
    var maxConsecutiveMACErrors: Int = 2
    var reconnectBase: Double = 2.0
    var reconnectMax: Double = 15.0
    var tftCommandTimeout: Double = 1.5
    var tftRetryDelay: Double = 1.5
    var tftMaxStartAttempts: Int = 3

    static let standard = TimingConfig()
}

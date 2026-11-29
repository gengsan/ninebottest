import Foundation

/// RTT 自适应心跳节奏器。对齐 IPA 的 `NinebotHeartbeatPacer`（22 个方法，版本间未变）。
///
/// 固定间隔心跳在车机 5013 接收队列积压时会让测得 RTT 卡在 1050–2050ms，
/// 自适应流控锁死在 L3 降画质。这里按 RTT 动态调节发包间隔，并提供跳拍排空。
struct HeartbeatPacer {
    /// v1.4.1 IPA 实证默认（@0x100006a70）：
    /// minSend=0.85s / backlogRtt=850ms / cleanRtt=736ms /
    /// drainTrigger=3 / maxSkip=2(clamp3) / drainCooldown=12s。
    var baseIntervalMs: Int = 850
    var minIntervalMs: Int = 200
    var maxIntervalMs: Int = 2000
    var rttGoodMs: Double = 736     // cleanRtt
    var rttBadMs: Double = 850      // backlogRtt
    var skipAfterConsecutiveStalls: Int = 3   // drainTrigger
    var maxSkipPerBurst: Int = 2             // maxSkip（clamp 3）
    var drainCooldownSec: Double = 12

    private var consecutiveStalls = 0
    private var currentIntervalMs: Int = 850
    private var lastSendAt: Date? = nil
    private var lastSkipAt: Date? = nil

    mutating func reset() {
        consecutiveStalls = 0
        currentIntervalMs = baseIntervalMs
        lastSendAt = nil
    }

    /// 本拍是否应该发包。返回 false 表示跳过这一拍让队列排空。
    @discardableResult
    mutating func shouldSend(now: Date = Date(), rttMs: Double?) -> Bool {
        if consecutiveStalls >= skipAfterConsecutiveStalls,
           let lastSkip = lastSkipAt,
           now.timeIntervalSince(lastSkip) >= drainCooldownSec {
            consecutiveStalls = 0
            lastSkipAt = now
            return false  // 跳一拍排空 5013 积压队列
        }
        if let last = lastSendAt,
           now.timeIntervalSince(last) * 1000 < Double(currentIntervalMs) {
            return false
        }
        lastSendAt = now
        if let rtt = rttMs {
            observe(rttMs: rtt)
        }
        return true
    }

    mutating func observe(rttMs: Double) {
        if rttMs > rttBadMs {
            consecutiveStalls += 1
            currentIntervalMs = min(maxIntervalMs, currentIntervalMs + 150)
        } else if rttMs < rttGoodMs {
            consecutiveStalls = 0
            currentIntervalMs = max(minIntervalMs, currentIntervalMs - 100)
        }
    }

    mutating func markSkip() {
        consecutiveStalls = min(consecutiveStalls + 1, maxSkipPerBurst)
        lastSkipAt = Date()
    }
}

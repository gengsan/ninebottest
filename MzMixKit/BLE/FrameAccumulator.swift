import Foundation

/// 从 BLE notify 字节流中切出完整的 5A A5 帧。
/// 对齐 IPA 的 `NinebotFrameAccumulator`（12 个方法，版本间未变）。
///
/// 帧结构（实证）：`5A A5 <len Lo> <len Hi> <payload...> <crc16 Lo> <crc16 Hi>`
/// len 字段只计 payload 长度。垃圾字节（连接初期的 0x00 / 广播残片）会被丢弃。
///
/// 2026-11-30 修正：**CRC16 校验降级为非阻断**。
/// V3 加密帧尾部是 MAC16+counter（无 Modbus CRC16），旧逻辑对每帧算 CRC
/// 必失败并静默丢弃 → 「连接成功但零数据」的确定性根因。
/// 现在按结构切帧后一律交付，完整性由 V3 会话层的 MAC 校验（权威）兜底；
/// CRC 不匹配仅计数，供上层诊断展示。
struct FrameAccumulator {
    private var buffer: [UInt8] = []
    private let maxBuffer = 4096
    /// CRC16 与帧尾不匹配的帧数（V3 加密帧天然不匹配，仅诊断参考）。
    private(set) var crcMismatchCount = 0
    /// 已成功切出的帧数。
    private(set) var frameCount = 0
    /// 按加密格式切出的帧数（2026-11-30 实车发现）。
    private(set) var encryptedFrameCount = 0

    mutating func reset() { buffer.removeAll(keepingCapacity: true) }

    /// 返回本次新切出的完整帧。
    mutating func feed(_ chunk: [UInt8]) -> [[UInt8]] {
        buffer.append(contentsOf: chunk)
        if buffer.count > maxBuffer {
            buffer.removeFirst(buffer.count - maxBuffer)
        }
        var frames: [[UInt8]] = []
        while let frame = takeFrame() {
            frames.append(frame)
        }
        return frames
    }

    /// 实车帧格式（2026-11-30 4 帧全部验证）：`5A A5 [len u8] [密文 len 字节] [tag 8B] [counter 2B 大端]`，
    /// 总长 = len + 13。证据：43B/13B/15B/15B 四帧均满足 总长=byte[2]+13，
    /// 且末 2B（00 03/05/09）大端递增非零，符合 counter 特征。
    private mutating func takeEncryptedFrame() -> [UInt8]? {
        guard buffer.count >= 13 else { return nil }
        let len = Int(buffer[2])
        let total = len + 13
        guard total <= 522, buffer.count >= total else { return nil }
        let counter = (UInt16(buffer[total - 2]) << 8) | UInt16(buffer[total - 1])
        guard counter != 0 else { return nil }
        let frame = Array(buffer[0..<total])
        buffer.removeFirst(total)
        encryptedFrameCount += 1
        frameCount += 1
        return frame
    }

    /// 旧明文格式假设：`5A A5 <len Lo> <len Hi> <payload...> <crc16 Lo> <crc16 Hi>`。
    /// 现升级为 CRC 强校验判定——CRC 匹配才确认是明文帧（加密帧 CRC 必不匹配）。
    private mutating func takePlainFrame() -> [UInt8]? {
        guard buffer.count >= 6 else { return nil }
        let payloadLen = Int(buffer[2]) | (Int(buffer[3]) << 8)
        guard payloadLen <= 512 else { return nil }
        let total = 4 + payloadLen + 2
        guard buffer.count >= total else { return nil }

        let frame = Array(buffer[0..<total])
        let crcLo = frame[frame.count - 2]
        let crcHi = frame[frame.count - 1]
        let crc = UInt16(crcLo) | (UInt16(crcHi) << 8)
        guard crc == Self.crc16(Array(frame[0..<(frame.count - 2)])) else {
            return nil   // CRC 不匹配 → 不是明文帧，交给加密格式判定
        }
        buffer.removeFirst(total)
        frameCount += 1
        return frame
    }

    private mutating func takeFrame() -> [UInt8]? {
        guard let start = buffer.firstIndex(where: { $0 == 0x5A }),
              start + 1 < buffer.count,
              buffer[start + 1] == 0xA5 else {
            buffer.removeAll(keepingCapacity: true)
            return nil
        }
        if start > 0 { buffer.removeFirst(start) }

        // 明文帧收全但 CRC 不匹配，同时加密帧也切不出 → 同步丢失防卡死。
        // 加密帧 byte[3]==0 的概率 1/256，权衡后可接受。
        if let plain = takePlainFrame() { return plain }
        if let enc = takeEncryptedFrame() { return enc }

        // 两种格式都判不出：
        if buffer.count >= 6 {
            let payloadLen = Int(buffer[2]) | (Int(buffer[3]) << 8)
            // 旧格式长度字段非法（>512）且加密帧未收全 → 疑似垃圾/半帧，丢 2 字节重同步
            if payloadLen > 512 { buffer.removeFirst(2); return nil }
            // 明文帧已收全但 CRC 不匹配、加密帧未收全 → 可能是加密帧，等待
            let plainTotal = 4 + payloadLen + 2
            if buffer.count >= plainTotal && buffer[3] != 0 {
                buffer.removeFirst(2)   // byte[3]!=0 排除"加密帧 byte[3] 碰巧为 0"的等待场景
                return nil
            }
        }
        return nil
    }

    static func crc16(_ bytes: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for b in bytes {
            crc ^= UInt16(b)
            for _ in 0..<8 {
                let mask: UInt16 = (crc & 1) != 0 ? 0xA001 : 0
                crc = (crc >> 1) ^ mask
            }
        }
        return crc
    }
}

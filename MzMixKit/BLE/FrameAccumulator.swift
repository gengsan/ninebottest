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

    private mutating func takeFrame() -> [UInt8]? {
        guard let start = buffer.firstIndex(where: { $0 == 0x5A }),
              start + 1 < buffer.count,
              buffer[start + 1] == 0xA5 else {
            buffer.removeAll(keepingCapacity: true)
            return nil
        }
        if start > 0 { buffer.removeFirst(start) }
        guard buffer.count >= 6 else { return nil }

        let payloadLen = Int(buffer[2]) | (Int(buffer[3]) << 8)
        // 合理的寄存器读应答 payload 不会超过 512 字节；过大视为同步失败
        guard payloadLen <= 512 else {
            buffer.removeFirst(2)
            return nil
        }

        let total = 4 + payloadLen + 2
        guard buffer.count >= total else { return nil }

        let frame = Array(buffer[0..<total])
        buffer.removeFirst(total)
        frameCount += 1

        let crcLo = frame[frame.count - 2]
        let crcHi = frame[frame.count - 1]
        let crc = UInt16(crcLo) | (UInt16(crcHi) << 8)
        let calculated = Self.crc16(Array(frame[0..<(frame.count - 2)]))
        if crc != calculated { crcMismatchCount += 1 }
        // CRC 不匹配不再丢帧：V3 加密帧以 MAC16 兜底，交付给会话层判定
        return frame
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

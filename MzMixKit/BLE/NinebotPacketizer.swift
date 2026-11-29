import Foundation

/// 把一帧按 MTU 拆成多个 BLE write（NUS 分包），并给每片加序号。
/// 对齐 IPA 的 `NinebotPacketizer`（19 个方法，版本间未变）。
struct NinebotPacketizer {
    let mtu: Int

    init(mtu: Int = NinebotNUSConstants.mtuDefault) {
        self.mtu = max(20, mtu)
    }

    /// 每片负载 = mtu - 2（1 字节序号 + 1 字节分片标志）。
    /// 但九号车机 NUS 通常直接吃完整帧，只有超过 MTU 才拆。
    func packets(for frame: [UInt8]) -> [[UInt8]] {
        let payloadCapacity = mtu - 2
        if frame.count <= mtu {
            return [frame]
        }
        var out: [[UInt8]] = []
        var offset = 0
        var seq: UInt8 = 0
        while offset < frame.count {
            let end = min(offset + payloadCapacity, frame.count)
            let chunk = Array(frame[offset..<end])
            let isLast = end == frame.count
            let header: UInt8 = (seq & 0x0F) | (isLast ? 0x80 : 0x00)
            out.append([header] + chunk)
            offset = end
            seq &+= 1
        }
        return out
    }
}

/// 接收端分片重组（车机下行 > MTU 时用）。
struct NinebotDefragmenter {
    private var parts: [UInt8: [UInt8]] = [:]
    private var lastSeq: UInt8? = nil

    mutating func reset() {
        parts.removeAll()
        lastSeq = nil
    }

    mutating func feed(_ packet: [UInt8]) -> [UInt8]? {
        guard packet.count >= 2 else { return nil }
        let header = packet[0]
        let seq = header & 0x0F
        let isLast = (header & 0x80) != 0

        if parts.isEmpty, lastSeq == nil {
            // 首片：如果看起来就是完整帧（5A A5 开头），直接返回
            if packet.count >= 2, packet[0] == 0x5A, packet[1] == 0xA5 { return packet }
        }
        parts[seq] = Array(packet[1...])
        if isLast {
            let sorted = parts.keys.sorted().flatMap { parts[$0] ?? [] }
            parts.removeAll()
            lastSeq = nil
            return sorted
        }
        lastSeq = seq
        return nil
    }
}

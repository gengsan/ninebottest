import Foundation
import Darwin

/// 极简 UDP socket（BSD）。对齐 1.4.1 的 NinebotUDPSocket（dispatch_source 读）。
/// 投屏是单向推流：本端只 send，收 ACK 用带超时的 select 轮询（简化，避免 GCD 源生命周期复杂度）。
final class UDPStreamSocket {
    private var fd: Int32 = -1
    private var isBound = false
    let queue = DispatchQueue(label: "mzmix.tft.udp", qos: .userInitiated)

    var onPacket: (([UInt8]) -> Void)?

    deinit { close() }

    /// 创建 socket 并绑定本地端口（0 = 系统分配）。
    func bind(localPort: UInt16) -> Bool {
        fd = socket(AF_INET, Int32(SOCK_DGRAM), Int32(IPPROTO_UDP))
        guard fd >= 0 else { return false }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = localPort.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else { close(); return false }
        isBound = true
        startReading()
        return true
    }

    private func startReading() {
        queue.async { [weak self] in
            guard let self, self.fd >= 0 else { return }
            var buf = [UInt8](repeating: 0, count: 65535)
            while true {
                let n = buf.withUnsafeMutableBytes { raw in
                    recv(self.fd, raw.baseAddress, raw.count, 0)
                }
                if n <= 0 { break }
                let packet = Array(buf[0..<Int(n)])
                self.onPacket?(packet)
            }
        }
    }

    /// 发包到目标地址。
    func send(_ bytes: [UInt8], host: String, port: UInt16) -> Bool {
        guard fd >= 0 else { return false }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        if inet_pton(AF_INET, host, &addr.sin_addr) != 1 { return false }
        return bytes.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, raw.baseAddress, raw.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size)) == raw.count
                }
            }
        }
    }

    func close() {
        if fd >= 0 {
            _ = Darwin.shutdown(fd, Int32(SHUT_RDWR))  // 唤醒阻塞中的 recv
            Darwin.close(fd); fd = -1
        }
        isBound = false
    }
}

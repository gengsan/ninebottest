import Foundation

/// TFT 投屏配置。所有参数均为 1.4.1 反汇编实证值或「待实车校准」的推测值，
/// 全部可在设置页修改——投屏协议（KCP 包头/conv/H.264 封装）无法在电脑侧验证，
/// 必须靠实车诊断日志逐项校准，故不写死任何一项。
struct TFTProjectionConfig: Codable {
    /// 车机 WiFi 的 IP。1.4.1 靠 DetectedDashboardWiFi 自动探测，本 App 需手动填。
    var targetIP: String = "192.168.4.1"
    /// 视频流 UDP 端口（1.4.1 实证 5012/5013）。
    var videoPort: UInt16 = 5012
    /// 控制/keepalive UDP 端口。
    var controlPort: UInt16 = 5013
    /// KCP 会话 conv。1.4.1 Streamer 里有 0x0050445534363268（小端 ASCII "h264UDP"），
    /// 取低 32 位 0x34363268 作标准 KCP conv；是否如此需实车校准。
    var kcpConv: UInt32 = 0x34363268
    /// 画布逻辑分辨率（1.4.1 实证 848×480）。
    var width: Int = 848
    var height: Int = 480
    /// 编码帧率（1.4.1 支持 5/10/12/15/20/25/30）。
    var fps: Int = 15
    /// 码率 kbps（1.4.1 有实时 kbps 上报，典型 800~2000）。
    var bitrateKbps: Int = 1200
    /// 开屏命令的 board（1.4.1 帧头第 5 字节固定 0x3E，board 参数随车）。
    var tftBoard: UInt8 = 0x3E
    /// BLE 开屏命令码（1.4.1 实证 0x71）。
    var openCommand: UInt8 = 1
    /// 退出命令码（idx=0xFF 对应 command==4）。
    var exitCommand: UInt8 = 4

    enum CodingKeys: String, CodingKey {
        case targetIP, videoPort, controlPort, kcpConv, width, height
        case fps, bitrateKbps, tftBoard, openCommand, exitCommand
    }

    static func load() -> TFTProjectionConfig {
        guard let data = UserDefaults.standard.data(forKey: "tftProjectionConfig"),
              let c = try? JSONDecoder().decode(TFTProjectionConfig.self, from: data) else {
            return TFTProjectionConfig()
        }
        return c
    }
    func save() {
        if let d = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(d, forKey: "tftProjectionConfig")
        }
    }
}

/// 投屏状态。
enum TFTProjectionState: String {
    case idle = "未投屏"
    case openingBLE = "BLE 开屏中"
    case connecting = "连接车机中"
    case streaming = "投屏中"
    case failed = "失败"

    var displayName: String { rawValue }
}

/// KCP 精简包头（标准 KCP 24 字节格式）。1.4.1 的 NinebotKCP 字段与标准 KCP 一致
/// （sndNxt/sndUna/rcvNxt/rto/wnd/fastResend），但逐字节包头未逐指令确认——
/// 这里用标准 KCP 布局，实车日志里会 dump 实际收发包 hex 供校准。
struct KCPSegment {
    var conv: UInt32
    var cmd: UInt8      // 0=ACK, 1=DATA, 2=WINASK, 3=PING, 4=PONG
    var frg: UInt8      // 分片序号（0 = 最后一片）
    var wnd: UInt16
    var ts: UInt32
    var sn: UInt32      // 序号
    var una: UInt32     // 已确认
    var len: UInt32
    var data: [UInt8]

    static let headerSize = 24

    func serialized() -> [UInt8] {
        var out: [UInt8] = []
        out += [
            UInt8((conv >> 0) & 0xFF), UInt8((conv >> 8) & 0xFF),
            UInt8((conv >> 16) & 0xFF), UInt8((conv >> 24) & 0xFF),
        ]
        out += [cmd, frg]
        out += [UInt8((wnd >> 0) & 0xFF), UInt8((wnd >> 8) & 0xFF)]
        out += [
            UInt8((ts >> 0) & 0xFF), UInt8((ts >> 8) & 0xFF),
            UInt8((ts >> 16) & 0xFF), UInt8((ts >> 24) & 0xFF),
        ]
        out += [
            UInt8((sn >> 0) & 0xFF), UInt8((sn >> 8) & 0xFF),
            UInt8((sn >> 16) & 0xFF), UInt8((sn >> 24) & 0xFF),
        ]
        out += [
            UInt8((una >> 0) & 0xFF), UInt8((una >> 8) & 0xFF),
            UInt8((una >> 16) & 0xFF), UInt8((una >> 24) & 0xFF),
        ]
        out += [
            UInt8((len >> 0) & 0xFF), UInt8((len >> 8) & 0xFF),
            UInt8((len >> 16) & 0xFF), UInt8((len >> 24) & 0xFF),
        ]
        out += data
        return out
    }

    static func parse(_ bytes: [UInt8]) -> KCPSegment? {
        guard bytes.count >= headerSize else { return nil }
        let conv = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) |
                   (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
        let cmd = bytes[4], frg = bytes[5]
        let wnd = UInt16(bytes[6]) | (UInt16(bytes[7]) << 8)
        let ts = UInt32(bytes[8]) | (UInt32(bytes[9]) << 8) |
                 (UInt32(bytes[10]) << 16) | (UInt32(bytes[11]) << 24)
        let sn = UInt32(bytes[12]) | (UInt32(bytes[13]) << 8) |
                 (UInt32(bytes[14]) << 16) | (UInt32(bytes[15]) << 24)
        let una = UInt32(bytes[16]) | (UInt32(bytes[17]) << 8) |
                  (UInt32(bytes[18]) << 16) | (UInt32(bytes[19]) << 24)
        let len = UInt32(bytes[20]) | (UInt32(bytes[21]) << 8) |
                  (UInt32(bytes[22]) << 16) | (UInt32(bytes[23]) << 24)
        let dataLen = Int(min(len, UInt32(max(0, bytes.count - headerSize))))
        return KCPSegment(conv: conv, cmd: cmd, frg: frg, wnd: wnd, ts: ts,
                          sn: sn, una: una, len: UInt32(dataLen),
                          data: Array(bytes[headerSize..<(headerSize + dataLen)]))
    }
}

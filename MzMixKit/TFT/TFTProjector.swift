import Foundation
import CoreVideo
import QuartzCore

/// TFT 投屏总控。协调 BLE 开屏 → H.264 编码 → KCP 分片 → UDP 推流。
///
/// 证据等级：
/// - BLE 帧、H.264 profile/分辨率、UDP 端口 = 1.4.1 反汇编实证；
/// - KCP 包头布局、conv、分片阈值、帧封装 = 标准 KCP 推测，需实车日志校准。
/// 因此每一步都通过 log 回调输出，实车一跑即可逐项对照修正。
@MainActor
final class TFTProjector: ObservableObject {
    @Published private(set) var state: TFTProjectionState = .idle
    @Published private(set) var stats: String = ""
    @Published var config = TFTProjectionConfig.load()

    /// BLE 开屏帧发送闭包（由 DashboardController 注入，走 V3SessionCipher.encryptTFTProjectionCommand）。
    var sendBLEFrame: (([UInt8]) -> Void)?
    /// 当前仪表画面 → CVPixelBuffer（由画布渲染层注入）。
    var renderFrame: (() -> CVPixelBuffer?)?
    /// 诊断日志（镜像到远程日志服务）。
    var log: ((String) -> Void)?

    private var encoder: H264Encoder?
    private let videoSocket = UDPStreamSocket()
    private var controlSocket = UDPStreamSocket()
    private var encodeTimer: Timer?
    private var kcpSN: UInt32 = 0
    private var ackUna: UInt32 = 0
    private var frameCount: Int = 0
    private var bytesSent: Int = 0
    private var displayLink: CADisplayLink?

    // KCP 精简状态：未确认分片 + 重传计时
    private struct Pending {
        var segment: KCPSegment
        var lastSent: CFTimeInterval
        var retries: Int
    }
    private var pending: [UInt32: Pending] = [:]

    // MARK: - 生命周期

    func start() {
        log?("TFT 投屏启动：目标 \(config.targetIP):\(config.videoPort) conv=0x\(String(format: "%08X", config.kcpConv))")
        state = .openingBLE

        // 1) BLE 开屏命令（1.4.1: 0x71 idx=0x00）
        if let frame = buildOpenFrame() {
            log?("BLE 开屏帧 hex: \(hex(frame))")
            sendBLEFrame?(frame)
        } else {
            log?("BLE 开屏帧构造失败：未注入凭证/加密会话")
        }

        // 2) UDP socket（不依赖 BLE ACK，先建链；BLE 不通则车机不会解码，但不阻塞调试）
        state = .connecting
        guard videoSocket.bind(localPort: 0) else {
            log?("UDP 视频 socket 绑定失败")
            fail("UDP 绑定失败")
            return
        }
        videoSocket.onPacket = { [weak self] packet in
            Task { @MainActor in self?.handleUDP(packet) }
        }
        _ = controlSocket.bind(localPort: 0)

        // 3) H.264 编码器
        let enc = H264Encoder(width: config.width, height: config.height)
        guard enc.setup(fps: config.fps, bitrateKbps: config.bitrateKbps) else {
            log?("H.264 编码器初始化失败")
            fail("编码器失败")
            return
        }
        enc.onFrame = { [weak self] annexb, isKeyframe in
            Task { @MainActor in self?.onEncodedFrame(annexb, keyframe: isKeyframe) }
        }
        self.encoder = enc

        state = .streaming
        startEncodeLoop()
        log?("投屏链路已建立，开始 \(config.fps)FPS 编码推流")
    }

    func stop() {
        encodeTimer?.invalidate(); encodeTimer = nil
        displayLink?.invalidate(); displayLink = nil
        // 退出命令（idx=0xFF）
        if let frame = buildExitFrame() {
            log?("BLE 退出帧 hex: \(hex(frame))")
            sendBLEFrame?(frame)
        }
        videoSocket.close(); controlSocket.close()
        encoder = nil
        pending.removeAll()
        state = .idle
        log?("TFT 投屏已停止")
    }

    private func fail(_ reason: String) {
        state = .failed
        stats = reason
        log?("投屏失败：\(reason)")
    }

    // MARK: - BLE 开屏帧

    private var cipher: V3SessionCipher?
    func attach(cipher: V3SessionCipher) { self.cipher = cipher }

    private func buildOpenFrame() -> [UInt8]? {
        guard let cipher else { return nil }
        return cipher.encryptTFTProjectionCommand(
            board: config.tftBoard, command: config.openCommand,
            payload: [UInt8(config.fps), UInt8(config.bitrateKbps & 0xFF), UInt8(config.bitrateKbps >> 8)]
        ).wire
    }

    private func buildExitFrame() -> [UInt8]? {
        guard let cipher else { return nil }
        return cipher.encryptTFTProjectionCommand(
            board: config.tftBoard, command: config.exitCommand
        ).wire
    }

    // MARK: - 编码循环

    private func startEncodeLoop() {
        encodeTimer?.invalidate()
        encodeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / Double(config.fps), repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .streaming else { return }
                guard let pb = self.renderFrame?() else { return }
                self.encoder?.encode(pixelBuffer: pb, forceKeyframe: self.frameCount % (self.config.fps * 2) == 0)
            }
        }
    }

    private func onEncodedFrame(_ annexb: [UInt8], keyframe: Bool) {
        frameCount += 1
        if frameCount <= 3 {
            log?("H.264 帧#\(frameCount) \(annexb.count)B key=\(keyframe) head=\(hex(Array(annexb.prefix(16))))")
        }
        // KCP 分片：MTU 1400，每片 24B 头 + 数据
        let mtu = 1400
        let chunkSize = mtu - KCPSegment.headerSize
        let chunks = stride(from: 0, to: annexb.count, by: chunkSize).map {
            Array(annexb[$0..<min($0 + chunkSize, annexb.count)])
        }
        let totalFrags = UInt8(max(0, chunks.count - 1))
        for (i, chunk) in chunks.enumerated() {
            kcpSN &+= 1
            let seg = KCPSegment(
                conv: config.kcpConv, cmd: 1, frg: totalFrags - UInt8(i),
                wnd: 128, ts: UInt32(CACurrentMediaTime() * 1000),
                sn: kcpSN, una: ackUna, len: UInt32(chunk.count), data: chunk)
            pending[kcpSN] = Pending(segment: seg, lastSent: CACurrentMediaTime(), retries: 0)
            sendSegment(seg)
        }
        bytesSent += annexb.count
        stats = "帧 \(frameCount) · \(bytesSent / 1024)KB · 待确认 \(pending.count)"
        // 每 30 帧采样一次包 hex，供实车校准 KCP 头
        if frameCount % 30 == 0, let first = chunks.first {
            let head = KCPSegment(conv: config.kcpConv, cmd: 1, frg: totalFrags,
                                  wnd: 128, ts: 0, sn: kcpSN, una: ackUna,
                                  len: UInt32(first.count), data: Array(first.prefix(8)))
            log?("KCP 包样本 hex: \(hex(Array(head.serialized().prefix(40))))")
        }
        // 重传扫描（简单 ARQ）
        retransmit()
    }

    private func sendSegment(_ seg: KCPSegment) {
        let wire = seg.serialized()
        _ = videoSocket.send(wire, host: config.targetIP, port: config.videoPort)
    }

    private func retransmit() {
        let now = CACurrentMediaTime()
        var retryCount = 0
        for (sn, var p) in pending {
            if now - p.lastSent > 0.2 && p.retries < 3 {
                p.lastSent = now; p.retries += 1
                pending[sn] = p
                sendSegment(p.segment)
                retryCount += 1
                if p.retries == 1 && retryCount <= 2 {
                    log?("KCP 重传 sn=\(sn)（未收到 ACK，头格式可能需校准）")
                }
            }
        }
        // 超过 3 次重传的丢弃，防无限堆积
        pending = pending.filter { $0.value.retries < 3 }
    }

    private func handleUDP(_ packet: [UInt8]) {
        guard let seg = KCPSegment.parse(packet) else {
            log?("UDP 收包解析失败 \(packet.count)B head=\(hex(Array(packet.prefix(16))))")
            return
        }
        if seg.cmd == 0 { // ACK
            ackUna = max(ackUna, seg.una)
            let acked = pending.keys.filter { $0 <= seg.una }
            acked.forEach { pending.removeValue(forKey: $0) }
            if frameCount % 30 == 0 {
                log?("KCP ACK una=\(seg.una) 已确认\(acked.count)片 待确认\(pending.count)")
            }
        } else {
            log?("UDP 收包 cmd=\(seg.cmd) len=\(seg.data.count)（非 ACK，可能是车机探测包）")
        }
    }

    func configure(targetIP: String, videoPort: UInt16, fps: Int, bitrate: Int) {
        config.targetIP = targetIP
        config.videoPort = videoPort
        config.fps = max(5, min(30, fps))
        config.bitrateKbps = max(200, min(4000, bitrate))
        config.save()
        log?("投屏参数已更新：\(targetIP):\(videoPort) \(config.fps)FPS \(config.bitrateKbps)kbps")
    }

    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

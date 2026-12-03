import Foundation
import Combine
import UIKit

/// 自动配对期间的界面提示。v1.2.2：按车机电源键这类需要用户配合的动作，
/// 必须在界面显眼位置、且只在真正需要时提示，而不是只写进诊断日志。
struct PairingUserPrompt: Equatable {
    enum Tone: Equatable {
        case info, action, success, error
    }

    let title: String
    let detail: String
    let tone: Tone
}

/// 主控制器。对齐 IPA 的 `DashboardController`（v1.4.1 新增
/// `@Published navSimpleModeEnabled`，带 didSet 触发静态切换即时刷新）。
@MainActor
final class DashboardController: ObservableObject {
    @Published var connectionState: NinebotBLEConnectionState = .idle
    @Published var snapshot = TelemetrySnapshot()
    @Published var theme: DashboardTheme = .aeroNav
    /// 仪表信息密度（预览可切 极简/标准/丰富）。
    @Published var dashboardDensity: DashboardDensity = .full {
        didSet { UserDefaults.standard.set(dashboardDensity.rawValue, forKey: "dashboardDensity") }
    }
    @Published var navSimpleModeEnabled: Bool = false {
        didSet {
            // 简易模式切换时立即重绘当前帧（静止也刷新车机画面）
            refreshNavHUD()
        }
    }
    @Published var batteryConfig = BatterySettingsConfig()
    /// 电量校准状态（设置页「电量校准」区展示）。
    @Published var batteryCalibration = BatteryCalibrationStatus()
    @Published var amapKey: String = ""
    @Published var diagnostics: [String] = []
    /// 自动配对的用户操作提示（如「请按一次车机电源键」）；nil 表示无需提示。
    @Published var pairingPrompt: PairingUserPrompt?
    @Published var navDestination: String = ""
    @Published var demoMode: Bool = false
    /// v1.2.10/b55：被动抓包模式——连接车机后只订阅 notify 不发任何帧，
    /// 用于在用户打开九号官方 App 操作时记录车机返回的真实帧（应答方向），
    /// 供离线校准 2024 款的协议格式（V3/老协议判定、密钥派生试解）。
    @Published var sniffMode: Bool = false {
        didSet { UserDefaults.standard.set(sniffMode, forKey: "sniffMode") }
    }
    @Published var navHUD: NavigationHUDState? {
        didSet { refreshNavHUD() }
    }

    let transport = CoreBluetoothTransport()
    /// 调试日志实时上传（可在设置页开关/改地址）。
    let uploader = DiagnosticUploader()
    /// TFT 投屏（实验性，参数全可配、全日志，需实车校准）。
    let projector = TFTProjector()
    private var frameAccumulator = FrameAccumulator()
    private var vehicleProfile = NinebotVehicleProfile.mzMix2024
    private var estimator = VoltageBatteryEstimator()
    /// SOC 校准器：静止时用 OCV 估算修正车机上报电量的漂移（对齐 IPA estimatedSoc）。
    private var socCalibrator = SOCCalibrator()
    private var latestEstimate: BatteryEstimate? = nil
    private var heartbeat = HeartbeatPacer()
    private var navEngine = CyclingNavigationEngine()
    private var amapClient: AmapWebServiceClient?
    private var session: V3ReadOnlySession?
    /// 老协议自动配对（v1.1.8）：无凭证时软件自生成 appKey，走 0x5B→0x5C→0x5D 让车机记住，
    /// 用户无需从官方 App 导出凭证。配对成功后复用 V3 会话读遥测。
    private var pairing: LegacyPairingSession?
    /// 凭证自动发现（v1.1.5）：连接后从 GATT 名 + 自发加密帧自动推导凭证并存 Keychain。
    private var discovery = CredentialAutoDiscovery()
    private var discoveryObservation = CredentialAutoDiscovery.Observation()
    /// 是否处于「等凭证、自动发现中」状态（此时不建会话，只喂帧给发现器）。
    private var awaitingCredentialDiscovery = false
    private var pollTimer: Timer?
    private var uptime: Double = 0
    /// 诊断采样：前几次 RX 块与前几帧打 hex 日志，供实车抓包校准（防刷屏限量）。
    private var rxChunkCount = 0
    private var rxFrameCount = 0
    /// 轮询字段序列：一轮读完速度/电量/功率/电压/续航。
    private let pollFields: [NinebotTelemetryField] = [
        .speedKmh, .batteryPercent, .powerWatts, .busVoltage, .estimatedRangeKm,
    ]
    private var pollIndex = 0

    // MARK: 寄存器探测与写测（车机容量修正）

    /// 最近解密明文缓存："板:寄" -> (data, 时间)。
    private var lastPlainText: [String: ([UInt8], Date)] = [:]
    /// 只读探测队列 [(board, register)]，tick 时优先于常规轮询发送。
    private var probeQueue: [(board: UInt8, register: UInt8)] = []
    /// 探测/写入期间明文解码日志的截止时间（避免常规轮询刷屏）。
    private var plainLogUntil = Date.distantPast

    // 凭证探测（v1.1.3）：发送已知格式明文帧，抓车机原始应答
    private var probeActive = false
    private var probeStep = 0
    private var probeTimer: Timer?

    /// 只读候选寄存器：优先 BMS 板（0x05/06/07）与 VCU/板1 的容量类寄存器段。
    private static let probeCandidates: [(UInt8, UInt8)] = {
        var list: [(UInt8, UInt8)] = []
        for b: UInt8 in [0x01, 0x03] {
            for r: UInt8 in [0x31, 0x32, 0x33, 0x20, 0x21, 0xB1] { list.append((b, r)) }
        }
        for b: UInt8 in [0x05, 0x06, 0x07] {
            for r: UInt8 in [0x1A, 0x1B, 0x1C, 0x20, 0x21, 0x22, 0x23] { list.append((b, r)) }
        }
        return list
    }()

    init() {
        transport.delegate = self
        transport.eventLog = { [weak self] message in
            Task { @MainActor in self?.log(message) }
        }
        transport.onVehicleAdvertisement = { [weak self] name, mfg in
            Task { @MainActor in
                guard let self else { return }
                if let name, !name.isEmpty { self.discoveryObservation.gattName = name }
                if let mfg { self.discoveryObservation.manufacturerData = Array(mfg) }
            }
        }
        discovery.eventLog = { [weak self] message in
            Task { @MainActor in self?.log("[凭证自动发现] \(message)") }
        }
        if let creds = KeychainCredentialStore.loadValid() {
            amapKey = UserDefaults.standard.string(forKey: "amapKey") ?? ""
            log(creds.redactedSummary)
        } else if KeychainCredentialStore.load() != nil {
            log("检测到历史空凭证（SN/appEnc 未填），已忽略：请到设置页填入真凭证")
        }
        amapKey = UserDefaults.standard.string(forKey: "amapKey") ?? ""
        sniffMode = UserDefaults.standard.bool(forKey: "sniffMode")
        navSimpleModeEnabled = UserDefaults.standard.bool(forKey: "navSimpleModeEnabled")
        if let raw = UserDefaults.standard.string(forKey: "dashboardDensity"),
           let saved = DashboardDensity(rawValue: raw) { dashboardDensity = saved }
        log("App 启动：设备ID \(uploader.deviceIDForDisplay) · v\(UpdateChecker.currentVersion()) b\(UpdateChecker.currentBuild())")

        // TFT 投屏闭包注入（画面 = 手机所见，BLE 帧走现有传输层，日志镜像到远程）
        projector.sendBLEFrame = { [weak self] bytes in self?.transport.send(bytes) }
        projector.renderFrame = { [weak self] in
            guard let self else { return nil }
            return DashboardCanvasView.renderOffscreen(
                controller: self,
                width: self.projector.config.width,
                height: self.projector.config.height)
        }
        projector.log = { [weak self] message in
            Task { @MainActor in self?.log("[投屏] \(message)") }
        }

        // v1.2.8/b53：App 回到前台立刻补发一条 READ。
        // b52 实车日志显示 READ 只发 2 条就空窗 20s（Timer 在后台暂停），
        // 回前台主动补发可避免长时间无数据，也让目标板轮询继续推进。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resumeTelemetryAfterForeground() }
        }
    }

    /// 回前台补发：重置心跳节流并立即发一条 READ（仅老协议遥测阶段）。
    private func resumeTelemetryAfterForeground() {
        guard connectionState == .ready, let pairing, pairing.phase == .telemetry else { return }
        heartbeat.reset()
        if let request = pairing.nextRead() {
            transport.send(request)
            log("回到前台：立即补发一条遥测 READ（心跳节流已重置）")
        }
    }

    // MARK: - b62 请求格式探针（单帧长等待 + 断链自动重连续扫）

    /// b59~b61 已把板号/寄存器/长度、counter、密钥链全部扫遍且零 ACK；b61 Signal -33~-37、
    /// 20s 长等待、每连接单帧仍零 ACK → 软件层变量只剩**请求帧格式**本身。
    /// b62 固定板 0x04（INIT 实证地址）+ 寄 0x65，扫描 cmd 字 / index 宽度 / data 段，
    /// 并回滚 5D 01 后强制切 k2（车机 5D 01 用 k1，应全程 k1）+ 恢复自然 counter。
    private struct ProbeFormatVariant {
        let label: String
        let command: UInt8
        let register: UInt8
        let indexWide: Bool
        let data: [UInt8]?
    }
    private static let k2ProbeVariants: [ProbeFormatVariant] = [
        ProbeFormatVariant(label: "cmd01/1B/[02]", command: 0x01, register: 0x65, indexWide: false, data: nil),
        ProbeFormatVariant(label: "cmd02/1B/[02]", command: 0x02, register: 0x65, indexWide: false, data: nil),
        ProbeFormatVariant(label: "cmd03/1B/[02]", command: 0x03, register: 0x65, indexWide: false, data: nil),
        ProbeFormatVariant(label: "cmd04/1B/[02]", command: 0x04, register: 0x65, indexWide: false, data: nil),
        ProbeFormatVariant(label: "cmd01/2B/[]", command: 0x01, register: 0x65, indexWide: true, data: []),
        ProbeFormatVariant(label: "cmd01/2B/[02]", command: 0x01, register: 0x65, indexWide: true, data: [0x02]),
        ProbeFormatVariant(label: "cmd01/1B/[]", command: 0x01, register: 0x65, indexWide: false, data: []),
        ProbeFormatVariant(label: "cmd01/1B/[02,00]", command: 0x01, register: 0x65, indexWide: false, data: [0x02, 0x00]),
        ProbeFormatVariant(label: "cmd01/1B/[00,02]", command: 0x01, register: 0x65, indexWide: false, data: [0x00, 0x02]),
        ProbeFormatVariant(label: "cmd01/1B/[00]", command: 0x01, register: 0x65, indexWide: false, data: [0x00]),
        ProbeFormatVariant(label: "cmd01/1B/[01]", command: 0x01, register: 0x65, indexWide: false, data: [0x01]),
        ProbeFormatVariant(label: "cmd02/1B/[]", command: 0x02, register: 0x65, indexWide: false, data: []),
    ]
    private var k2ProbeIndex = 0
    private var k2ProbeActive = true
    private var k2ProbeDeadline = Date.distantPast
    /// b61：每个连接只发 1 帧，发后进入 20s 长等待窗（覆盖官方慢响应）。
    /// true=本连接已发过探针帧，等待 ACK 或 20s 超时；false=可发下一帧。
    private var k2ProbeAwaiting = false
    /// b61：自动重连重试计数（连续崩溃后车机可能暂时不可连接，需退避重试）。
    private var k2ProbeReconnectAttempts = 0
    private static let k2ProbeMaxReconnectAttempts = 6

    /// 遥测就绪后进入（或继续）请求格式探针阶段。跨重连保持进度（k2ProbeIndex 不随会话重建）。
    private func beginK2ProbePhase() {
        guard k2ProbeActive else { return }
        if k2ProbeIndex >= Self.k2ProbeVariants.count {
            k2ProbeActive = false
            log("请求格式探针已全部完成（\(Self.k2ProbeVariants.count) 项），转入常规轮询")
            return
        }
        k2ProbeDeadline = Date().addingTimeInterval(1)
        k2ProbeAwaiting = false
        k2ProbeReconnectAttempts = 0   // 连接成功即清零重试计数
        log("请求格式探针阶段开始/继续：剩余 \(Self.k2ProbeVariants.count - k2ProbeIndex) 项（b62 全程 k1 + 自然 counter，每连接仅发 1 帧，发后静默等 20s；无 ACK 或断链则自动重连发下一项）")
    }

    /// b61：单帧长等待探针——每个连接只发 1 帧，随后静默 20s 观察是否有迟到 ACK。
    /// b62：不再强制 counter（forceCounter 有 off-by-one bug），恢复自然递增；
    /// 变体维度由板号/寄存器/长度改为请求格式（cmd / index 宽度 / data 段）。
    private func k2ProbeTick(pairing: LegacyPairingSession) {
        if k2ProbeAwaiting {
            // 已发帧：本连接内不再发第二帧，等 20s 窗口结束。
            guard Date() >= k2ProbeDeadline else { return }
            log("格式探针 #\(k2ProbeIndex)/\(Self.k2ProbeVariants.count) 静默 20s 无 ACK：主动断链，重连后发下一项")
            // 保持 awaiting=true 并推远兜底 deadline：disconnect() 异步生效前，
            // 防止下一轮 tick 抢跑重发同一帧（重连成功后 beginK2ProbePhase 会重置）。
            k2ProbeDeadline = Date().addingTimeInterval(60)
            transport.disconnect()   // 触发 didDisconnect → 自动重连流程
            return
        }
        guard Date() >= k2ProbeDeadline else { return }
        let v = Self.k2ProbeVariants[k2ProbeIndex]
        k2ProbeIndex += 1
        k2ProbeAwaiting = true
        k2ProbeDeadline = Date().addingTimeInterval(20)
        if let request = pairing.buildRead(board: 0x04, register: v.register,
                                           command: v.command, indexWide: v.indexWide,
                                           dataOverride: v.data) {
            transport.send(request)
            // 从实际 wire 尾巴解析 counter，不再声称预期值（b60/b61 off-by-one 教训）。
            let it = (UInt32(request[request.count - 2]) << 8) | UInt32(request[request.count - 1])
            log("格式探针 #\(k2ProbeIndex)/\(Self.k2ProbeVariants.count)：\(v.label) 板0x04 寄0x\(LegacyPairingSession.hexByte(v.register)) 实际it=\(it)（已发，静默 20s 等 ACK；期间不发任何帧）")
        }
    }

    // MARK: - TFT 投屏

    /// 启动投屏。投屏 BLE 帧用独立 cipher（counter 链独立），凭证来自 Keychain。
    func startProjection() {
        guard let creds = KeychainCredentialStore.loadValid() else {
            log("[投屏] 无有效凭证：请先在设置页填 SN/appEnc（空凭证无效）")
            return
        }
        let cipher = V3SessionCipher(serialNumber: creds.serialNumber, appEnc: creds.appEncInput,
                                     rawAESKeyHex: creds.rawAESKeyHex)
        projector.attach(cipher: cipher)
        projector.start()
    }

    func stopProjection() {
        projector.stop()
    }

    // MARK: - 连接控制

    func connect(deviceName: String? = nil) {
        transport.connect(name: deviceName)
    }

    // MARK: 手选设备连接（v1.1.2）

    func startDeviceScan(onDevice: @escaping (DiscoveredDevice) -> Void) {
        transport.onDeviceDiscovered = onDevice
        transport.startDeviceScan()
    }

    func stopDeviceScan() {
        transport.stopDeviceScan()
    }

    func connect(device: DiscoveredDevice) {
        log("已选择设备 \(device.name.isEmpty ? "(未命名)" : device.name)，连接中…")
        transport.connect(identifier: device.id)
    }

    func connectLastDevice() {
        guard let id = transport.lastDeviceIdentifier else {
            log("暂无上次连接的设备记录")
            return
        }
        log("重连上次设备…")
        transport.connect(identifier: id)
    }

    var lastDeviceIdentifier: UUID? { transport.lastDeviceIdentifier }

    func disconnect() {
        pairingPrompt = nil
        stopPolling()
        stopCredentialProbe()
        transport.disconnect()
    }

    // MARK: - 凭证探测（v1.1.3）

    /// 依次发送 4 种已知格式的明文探测帧，间隔 1.2 秒；探测期间所有 RX 通知原样打印。
    /// 历史依据：T1 实车证据；T2 记录中 ACK_PING 原样帧；T3/T4 为 v2.41 探路寻址（dst 0x21→0x04, src 0x3D→0x3E）。
    func runCredentialProbe() {
        guard transport.isReady else {
            log("凭证探测失败：请先手选连接车机")
            return
        }
        probeActive = true
        probeStep = 0
        transport.txDiagnostics = true   // 逐帧记录 TX 写入类型/送达状态（探测量小，不刷屏）
        log("=== 凭证探测开始：依次发 4 种明文帧，TX 写入状态与所有应答原样记录（请确认仪表已点亮）===")
        sendNextProbe()
    }

    func stopCredentialProbe() {
        probeActive = false
        transport.txDiagnostics = false
        probeTimer?.invalidate()
        probeTimer = nil
    }

    private func sendNextProbe() {
        let probes: [(String, [UInt8])] = [
            ("T1·V3 INIT（实车证据格式）",
             [0x5A, 0xA5, 0x04, 0x00, 0x01, 0x5B, 0x00, 0x00, 0x00, 0x00]),
            ("T2·老协议 PING 原样帧",
             [0x5A, 0xA5, 0x00, 0x21, 0x3D, 0x5C, 0x01]),
            ("T3·老协议 INIT（寻址 04→3E）",
             [0x5A, 0xA5, 0x00, 0x04, 0x3E, 0x5B, 0x00]),
            ("T4·老协议 PING（寻址 04→3E）",
             [0x5A, 0xA5, 0x00, 0x04, 0x3E, 0x5C, 0x01]),
        ]
        guard probeActive, probeStep < probes.count else {
            probeActive = false
            transport.txDiagnostics = false
            log("=== 探测发送完毕；请把上面所有 RX 原始行发回（或说「分析日志」），我来解码 ===")
            return
        }
        let (name, bytes) = probes[probeStep]
        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        log("探测\(name)：TX \(bytes.count)B \(hex)")
        transport.send(bytes)
        probeStep += 1
        probeTimer?.invalidate()
        probeTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            self?.sendNextProbe()
        }
    }

    func saveCredentials(_ credentials: NinebotBLECredentials) {
        // v1.1.7：拒绝空凭证。实车日志曾出现 SN/appEnc 都 0 字节仍被保存，
        // 握手拿空 key 跑完 A~E 全零应答——必须在保存入口就拦截并说清楚。
        guard credentials.isValid else {
            log("凭证未保存：SN 与 appEnc 都为空（且无原始 AES key）。请填入从九号 App 导出的 SN/appEnc 后再保存；空凭证会导致握手零应答。")
            return
        }
        KeychainCredentialStore.save(credentials)
        // v1.1.6：打脱敏指纹，便于确认填错/填漏（只含长度+哈希，不泄明文）
        log("凭证已安全存储（Keychain）[\(credentials.fingerprint)]")
    }

    // MARK: - 凭证自动发现（v1.1.5）

    /// 用已存凭证建立 V3 会话并握手。抽成方法以便自动发现命中后立即复用。
    private func startSessionWithStoredCredentials() {
        guard let creds = KeychainCredentialStore.loadValid() else { return }
        let s = V3ReadOnlySession(credentials: creds)
        s.attach { [weak self] bytes in self?.transport.send(bytes) }
        s.eventLog = { [weak self] message in
            Task { @MainActor in self?.log(message) }
        }
        s.onPlainText = { [weak self] board, register, data in
            Task { @MainActor in self?.handlePlainText(board, register, data) }
        }
        session = s
        connectionState = .handshaking
        s.startHandshake()
    }

    // MARK: - 老协议重连（v1.2.4，不再走 V3 0x6005）

    /// 有有效凭证时走老协议：INIT 取当次 bleKey → 沿用 k1 链直接读寄存器。
    /// V3 0x6005 路径实车全程零应答（无实证），已被本路径取代。
    private func startLegacyReconnect(credentials creds: NinebotBLECredentials) {
        let name = transport.connectedDeviceName ?? creds.deviceName
        let p = LegacyPairingSession()
        p.eventLog = { [weak self] message in
            Task { @MainActor in self?.log(message) }
        }
        p.onPhaseChange = { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .registering:
                // v1.2.6：重连也要走 5C/5D 握手同步 counter。已配对时车机秒回、无需按键；
                // 若 Keychain 的 appKey 已失效，车机不会应答——此时明确提示用户按一次电源键。
                self.pairingPrompt = PairingUserPrompt(
                    title: "正在与车机重新同步…",
                    detail: "已配对通常无需操作；若长时间无数据，请按一次车机电源键点亮仪表。",
                    tone: .info)
            case .failed:
                self.pairingPrompt = PairingUserPrompt(
                    title: "重连未完成",
                    detail: "请按一次车机电源键后重试；若仍失败，到设置页重新自动配对。",
                    tone: .error)
            case .telemetry:
                self.pairingPrompt = nil
                self.connectionState = .ready
                self.startPolling()
                self.snapshot.bleConnected = true
                self.log("老协议重连成功，开始遥测轮询")
                // b62：进入请求格式探针阶段（跨重连保持进度）。
                self.beginK2ProbePhase()
            default:
                break
            }
        }
        p.onPlainText = { [weak self] board, register, data in
            Task { @MainActor in self?.handlePlainText(board, register, data) }
        }
        p.onTelemetry = { [weak self] updates in
            Task { @MainActor in self?.apply(updates) }
        }
        p.onSendFrame = { [weak self] bytes in
            self?.transport.send(bytes)
        }
        p.onSuccess = { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                // 当次 bleKey 刷新（会话密钥每次 INIT 都变），回写 Keychain 供下次复用。
                let updated = NinebotBLECredentials(
                    deviceName: name, appEncInput: result.appKeyHex,
                    serialNumber: result.serial, scooterKey: result.bleKeyHex)
                KeychainCredentialStore.save(updated)
                self.log("老协议重连：当次 bleKey 已刷新并写回 Keychain")
            }
        }
        p.onFailure = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.log("老协议重连失败：INIT 无应答，请点亮仪表后重连或设置页重新自动配对")
            }
        }
        pairing = p
        session = nil
        connectionState = .handshaking
        log("老协议重连：复用已存 appKey + SN \(creds.serialNumber)，INIT 取当次 bleKey 后直接读寄存器（免 V3 握手）")
        p.start(deviceName: name, storedAppKeyHex: creds.appEncInput)
    }

    // MARK: - 自动配对（v1.1.8，凭证全自动获取）

    /// 无凭证时启动老协议配对：软件自生成 appKey → 车机记住 → 存 Keychain。
    /// 用户唯一可能的动作是注册时按一次车机电源键（一车可绑多机，无需解绑官方 App）。
    func startAutoPairing() {
        guard transport.isReady else {
            let message = "请先手选连接车机，再开始自动配对"
            log("自动配对失败：\(message)")
            pairingPrompt = PairingUserPrompt(
                title: "请先连接车机",
                detail: message,
                tone: .error)
            return
        }
        let name = transport.connectedDeviceName ?? ""
        guard !name.isEmpty else {
            let message = "拿不到车机 GATT 名（SN 来源），请重连后重试"
            log("自动配对失败：\(message)")
            pairingPrompt = PairingUserPrompt(
                title: "无法获取车机信息",
                detail: message,
                tone: .error)
            return
        }
        let p = LegacyPairingSession()
        p.eventLog = { [weak self] message in
            Task { @MainActor in self?.log(message) }
        }
        // v1.2.2：阶段驱动 UI 提示，确保「按一次车机电源键」出现在真正需要按键的注册阶段，
        // 而不是只在诊断日志里写一行，用户看不到。
        p.onPhaseChange = { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .idle:
                self.pairingPrompt = nil
            case .initial:
                self.pairingPrompt = PairingUserPrompt(
                    title: "正在自动获取凭证…",
                    detail: "正在与车机建立配对握手，请保持车机在旁边。",
                    tone: .info)
            case .registering:
                self.pairingPrompt = PairingUserPrompt(
                    title: "请按一次车机电源键",
                    detail: "点亮仪表并在车机确认提示时按一次电源键（只需这一次）。一车可绑多机，无需解绑官方 App。",
                    tone: .action)
                self.log("[自动配对] 界面已提示：请按一次车机电源键以确认配对")
            case .confirming:
                self.pairingPrompt = PairingUserPrompt(
                    title: "车机已确认，正在保存凭证…",
                    detail: "配对已被接受，正在写入 Keychain 并建立遥测连接，请稍候。",
                    tone: .info)
            case .done:
                self.pairingPrompt = PairingUserPrompt(
                    title: "配对成功，凭证已保存",
                    detail: "正在建立遥测连接…",
                    tone: .success)
            case .failed:
                self.pairingPrompt = PairingUserPrompt(
                    title: "自动配对未完成",
                    detail: "请按一次车机电源键点亮仪表后，点「重试」或在设置页重新自动配对。日志已上传供分析。",
                    tone: .error)
            case .telemetry:
                // v1.2.4：配对成功后进入老协议遥测，提示收起并立刻开始轮询。
                self.pairingPrompt = nil
                self.connectionState = .ready
                self.startPolling()
                self.snapshot.bleConnected = true
                self.log("自动配对成功，老协议遥测链路就绪，开始逐字段读寄存器")
                // b62：进入请求格式探针阶段（跨重连保持进度）。
                self.beginK2ProbePhase()
            }
        }
        p.onSendFrame = { [weak self] bytes in
            self?.transport.send(bytes)
        }
        // v1.2.4：老协议 READ_ACK 明文 → 探测日志；遥测字段 → 直接喂给 apply()。
        p.onPlainText = { [weak self] board, register, data in
            Task { @MainActor in self?.handlePlainText(board, register, data) }
        }
        p.onTelemetry = { [weak self] updates in
            Task { @MainActor in self?.apply(updates) }
        }
        p.onFailure = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.pairing = nil
                self.transport.txDiagnostics = false
                self.log("自动配对未成功：已回退到自发帧分析（点亮仪表/拧电门后再试，或设置页点「自动配对」重试）")
            }
        }
        p.onSuccess = { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                // 车机已记住我们生成的 appKey：以 appKey 作为 appEnc 存 Keychain，
                // SN 用 INIT 回包解出的真实值，下次连接直接复用，不再配对。
                let creds = NinebotBLECredentials(
                    deviceName: name,
                    appEncInput: result.appKeyHex,
                    serialNumber: result.serial,
                    scooterKey: result.bleKeyHex)
                KeychainCredentialStore.save(creds)
                self.log("凭证已自动获取并写入 Keychain（用户无需导出）：SN=\(result.serial) · appKey=\(Self.maskHex(result.appKeyHex)) · bleKey=\(Self.maskHex(result.bleKeyHex))")
                // v1.2.4：不再切 V3 会话（0x6005 实车零应答），保留老协议会话继续读寄存器。
                self.transport.txDiagnostics = false
                self.awaitingCredentialDiscovery = false
            }
        }
        pairing = p
        transport.txDiagnostics = true   // 配对期逐帧看写入类型/canSend，结束在成功/失败回调里关
        p.start(deviceName: name)
    }

    private static func maskHex(_ s: String) -> String {
        guard s.count > 4 else { return "****" }
        return String(s.prefix(2)) + "…" + String(s.suffix(2))
    }

    /// 设置页手动触发：用已缓存的车机自发帧重新分析凭证。
    func runAutoCredentialDiscovery() {
        discoveryObservation.gattName = transport.connectedDeviceName ?? discoveryObservation.gattName
        discoveryObservation.bleIdentifier = transport.connectedIdentifier?.uuidString ?? ""
        guard transport.isReady else {
            log("凭证自动发现失败：请先手选连接车机，并点亮仪表等自发加密帧")
            return
        }
        log("手动触发凭证自动分析…")
        if let hit = discovery.discover(observation: discoveryObservation) {
            applyDiscovered(hit)
        }
    }

    /// 命中处理：持久化凭证 + 锁定派生候选 + 立刻用它建会话握手。
    private func applyDiscovered(_ hit: CredentialAutoDiscovery.Result) {
        KeychainCredentialStore.save(hit.credentials)
        V3KeyDerivation.savedCandidateIndex = hit.keyCandidateIndex
        awaitingCredentialDiscovery = false
        log("凭证自动分析命中并写入 Keychain（下次连接直接复用）：\(hit.method)")
        startSessionWithStoredCredentials()
    }

    func saveAmapKey(_ key: String) {
        amapKey = key
        UserDefaults.standard.set(key, forKey: "amapKey")
        amapClient = AmapWebServiceClient(key: key)
    }

    func setNavSimpleMode(_ enabled: Bool) {
        navSimpleModeEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "navSimpleModeEnabled")
    }

    // MARK: - 导航

    func planNavigation(destination: String, near: GeoCoordMath.GeoPoint?) async {
        guard !amapKey.isEmpty else {
            log("请先配置高德 Web 服务 key")
            return
        }
        let client = AmapWebServiceClient(key: amapKey)
        do {
            let pois = try await client.searchInputTips(keywords: destination, near: near)
            guard let poi = pois.first else {
                log("未找到目的地：\(destination)")
                return
            }
            let origin = near ?? GeoCoordMath.GeoPoint(latitude: 39.9, longitude: 116.4)
            let target = GeoCoordMath.GeoPoint(latitude: poi.latitude, longitude: poi.longitude)
            let route = try await client.planCyclingRoute(from: origin, to: target,
                                                          destinationName: poi.name)
            navEngine.setRoute(route)
            navDestination = poi.name
            log("路线已规划：\(poi.name) \(Int(route.totalDistanceMeters))m")
            refreshNavHUD()
        } catch {
            log("导航规划失败：\(error.localizedDescription)")
        }
    }

    func updateLocation(_ point: GeoCoordMath.GeoPoint,
                        accuracy: Double,
                        heading: Double,
                        speedKmh: Double) {
        let output = navEngine.update(wgs84Point: point,
                                      gpsAccuracyMeters: accuracy,
                                      headingDegrees: heading,
                                      speedKmh: speedKmh,
                                      uptime: uptime,
                                      simpleMode: navSimpleModeEnabled)
        navHUD = output.hudState
        if output.shouldRequestReroute {
            log("偏航，请求重新规划路线")
        }
    }

    func startDemoRide() {
        demoMode = true
        var elapsed = 0.0
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            Task { @MainActor in
                elapsed += 1
                if elapsed > 120 {
                    timer.invalidate()
                    self.demoMode = false
                    return
                }
                self.navHUD = self.navEngine.makeDemoHUDState(
                    elapsedSec: elapsed, speedKmh: 18, headingDegrees: 45,
                    simpleMode: self.navSimpleModeEnabled)
                self.snapshot.speedKmh = 18
                self.snapshot.telemetrySource = .simulated
                self.snapshot.isSimulated = true
            }
        }
    }

    private func refreshNavHUD() {
        // @Published 属性变化会自动触发 SwiftUI 重绘，无需手动 send。
        // 这里保留钩子是为了将来接真正的车机投屏刷新（0x3E 0x71 帧）。
    }

    // MARK: - 遥测轮询

    private func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func tick() {
        uptime += 0.1
        // 行程累计（供 TRIP / AVG HUD 元素显示）
        if snapshot.speedKmh > 0.5 {
            snapshot.tripDistanceKm += snapshot.speedKmh * (0.1 / 3600)
            snapshot.tripDurationSec += 0.1
        }
        guard connectionState == .ready else { return }
        guard heartbeat.shouldSend(rttMs: nil) else { return }

        // v1.2.4：老协议遥测优先——配对/重连成功后逐字段读寄存器。
        if let pairing, pairing.phase == .telemetry {
            // b62：请求格式探针阶段——逐变体探测 (cmd, index 宽度, data 段)，断链由 disconnected 处理自动重连续扫。
            if k2ProbeActive {
                k2ProbeTick(pairing: pairing)
                return
            }
            // v1.2.5：探测队列优先（只读扫描车机容量寄存器），其次常规遥测轮询。
            if !probeQueue.isEmpty {
                let (board, register) = probeQueue.removeFirst()
                if let request = pairing.buildRead(board: board, register: register) {
                    transport.send(request)
                }
            } else if let request = pairing.nextRead() {
                transport.send(request)
            }
            return
        }

        guard let session, session.isReady else { return }
        // 探测队列优先：只读扫描候选寄存器
        if !probeQueue.isEmpty {
            let (board, register) = probeQueue.removeFirst()
            if let request = session.buildRead(board: board, register: register) {
                transport.send(request)
            }
            return
        }

        let field = pollFields[pollIndex % pollFields.count]
        pollIndex += 1
        if let request = session.nextRead(for: field) {
            transport.send(request)
        }
    }

    // MARK: - 寄存器探测（只读）

    /// 启动只读扫描：结果经 onPlainText 打进诊断日志（同步远程上传），
    /// 拿日志回来定位「车机配置容量（Ah）」所在寄存器后才考虑写入。
    func startRegisterProbe() {
        guard connectionState == .ready, let pairing, pairing.phase == .telemetry else {
            log("寄存器探测失败：请先连接车机并完成老协议配对（读到电量/电压数据后重试）")
            return
        }
        probeQueue = Self.probeCandidates
        plainLogUntil = Date().addingTimeInterval(120)
        log("开始老协议只读探测 \(probeQueue.count) 个候选寄存器（~30 秒），解码结果见下方/远程日志")
    }

    /// 明文解码记录（探测期/写入验证期才打日志）。
    private func handlePlainText(_ board: UInt8, _ register: UInt8, _ data: [UInt8]) {
        lastPlainText[String(format: "%02X:%02X", board, register)] = (data, Date())
        // b61：扫描期收到任意 READ_ACK → 该变体有效，立即锁定并终止扫描转入常规遥测。
        if k2ProbeActive {
            k2ProbeActive = false
            k2ProbeAwaiting = false
            log("格式探针命中 ACK！板0x\(LegacyPairingSession.hexByte(board)) 寄0x\(LegacyPairingSession.hexByte(register)) data=\(data.prefix(8).map { String(format: "%02X", $0) }.joined())——终止扫描，转入常规遥测轮询")
        }
        guard Date() < plainLogUntil, data.count >= 2 else { return }
        let le = Int(data[0]) | (Int(data[1]) << 8)
        let be = (Int(data[0]) << 8) | Int(data[1])
        let hex = data.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
        log(String(format: "解码 板0x%02X 寄0x%02X：[%@] LE=%d BE=%d", board, register, hex, le, be))
    }

    // MARK: - 写寄存器（带回读验证，谨慎使用）

    /// 读取某寄存器在指定时间之后的新解密明文（写回读验证用）。
    private func plainAfter(_ key: String, _ after: Date) -> [UInt8]? {
        if let (data, date) = lastPlainText[key], date > after { return data }
        return nil
    }

    /// 打日志后短暂让出（保持步骤日志顺序）。
    private func delayedLog(_ message: String) async {
        log(message)
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    /// 写入并验证：读原值 → 写入 → 等 1.2s → 回读比对。任一步失败即中止。
    func writeRegisterAndVerify(board: UInt8, register: UInt8, valueLE: UInt16) {
        guard connectionState == .ready, let pairing, pairing.phase == .telemetry else {
            log("写入失败：车机未进入老协议遥测（请先连接并完成配对）")
            return
        }
        let key = String(format: "%02X:%02X", board, register)
        plainLogUntil = Date().addingTimeInterval(20)
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 1) 读原值
            let t0 = Date()
            guard let rd = pairing.buildRead(board: board, register: register) else { return }
            self.transport.send(rd)
            var before: [UInt8]? = nil
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let d = self.plainAfter(key, t0) { before = d; break }
            }
            guard let before, before.count >= 2 else {
                await self.delayedLog("写入中止：回读原值超时（寄存器可能不可读或板号不对）")
                return
            }
            let beforeLE = Int(before[0]) | (Int(before[1]) << 8)
            await self.delayedLog(String(format: "原值 LE=%d（0x%04X），准备写入 %d（0x%04X）", beforeLE, beforeLE, valueLE, valueLE))
            // 2) 写入
            guard let wr = pairing.buildWrite(board: board, register: register,
                                              data: [UInt8(valueLE & 0xFF), UInt8(valueLE >> 8)]) else { return }
            self.transport.send(wr)
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            // 3) 回读验证
            let t1 = Date()
            guard let rd2 = pairing.buildRead(board: board, register: register) else { return }
            self.transport.send(rd2)
            var after: [UInt8]? = nil
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let d = self.plainAfter(key, t1) { after = d; break }
            }
            guard let after, after.count >= 2 else {
                await self.delayedLog("写入验证失败：回读超时，请重连后人工核对")
                return
            }
            let afterLE = Int(after[0]) | (Int(after[1]) << 8)
            if afterLE == Int(valueLE) {
                self.log("写入验证通过：0x\(key) = \(afterLE)（0x\(String(format: "%04X", afterLE))）")
            } else {
                self.log("写入验证不一致：期望 \(valueLE)，回读 \(afterLE)（寄存器可能只读或写入被拒绝）")
            }
        }
    }

    private func log(_ message: String) {
        diagnostics.append(message)
        if diagnostics.count > 200 { diagnostics.removeFirst() }
        // 同步给远程日志上传器（电脑浏览器可实时查看）
        uploader.enqueue(message)
    }

    /// v1.2.10/b55：抓包用本地毫秒时间戳，便于与九号 App 操作时序对齐。
    private static func sniffTimestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: Date())
    }
}

// MARK: - BLETransportDelegate

extension DashboardController: BLETransportDelegate {
    func transport(_ transport: CoreBluetoothTransport, didChangeState state: NinebotBLEConnectionState) {
        connectionState = state
        if state == .ready {
            rxChunkCount = 0
            rxFrameCount = 0
            frameAccumulator = FrameAccumulator()
            discovery.resetFrames()
            // 观测数据：已连接设备名即 SN 来源，BLE identifier 作 appEnc 派生候选。
            discoveryObservation.gattName = transport.connectedDeviceName ?? discoveryObservation.gattName
            discoveryObservation.bleIdentifier = transport.connectedIdentifier?.uuidString ?? ""

            // v1.1.7：用 loadValid() 而非 load()。历史空凭证记录（SN/appEnc 都空）
            // 必须视为无凭证，否则会拿空 key 跑完 A~E、跳过自动发现。
            if sniffMode {
                // v1.2.10/b55：抓包模式——只订阅 notify，不发任何帧（不握手/不配对），
                // 让九号官方 App 与车机建立它自己的会话，我们原样记录车机返回的所有帧。
                awaitingCredentialDiscovery = false
                session = nil
                pairing = nil
                connectionState = .ready
                log("抓包模式已连接车机：仅监听不发送任何帧。请立即打开九号官方 App 连接车辆并进入仪表/车辆页，车机返回的每一帧都会被本软件记录上传（原样密文，用于协议校准）。")
                return
            }
            if let creds = KeychainCredentialStore.loadValid() {
                awaitingCredentialDiscovery = false
                // v1.2.4：改走老协议重连（V3 0x6005 实车零应答）。
                startLegacyReconnect(credentials: creds)
                log("GATT 已连接（特征值就绪），读到有效凭证，走老协议重连 [\(creds.fingerprint)]")
            } else {
                // 无有效凭证（含空凭证坏记录）：v1.1.8 先走老协议自动配对，
                // 软件自己生成 appKey 让车机记住，用户完全不用导出凭证。
                awaitingCredentialDiscovery = true
                session = nil
                connectionState = .handshaking
                let hadBadRecord = KeychainCredentialStore.load() != nil
                log(hadBadRecord
                    ? "GATT 已连接，但 Keychain 里是空凭证 → 已跳过无效握手，启动自动配对获取凭证"
                    : "GATT 已连接，Keychain 无凭证 → 启动自动配对（软件自生成凭证，无需用户导出）")
                startAutoPairing()
            }
        }
        if state == .disconnected || state == .failed {
            pairingPrompt = nil
            stopPolling()
            session = nil
            pairing = nil
            awaitingCredentialDiscovery = false
            snapshot.bleConnected = false
            // b61/b62：格式探针期间断链 → 退避后自动重连续扫。
            // 车机连续对探针崩溃后可能暂时不可连接（b60 曾停摆 16 分钟），故加次数上限 + 退避。
            if k2ProbeActive, k2ProbeIndex < Self.k2ProbeVariants.count,
               (state == .disconnected || state == .failed) {
                k2ProbeReconnectAttempts += 1
                if k2ProbeReconnectAttempts > Self.k2ProbeMaxReconnectAttempts {
                    k2ProbeActive = false
                    log("自动重连连续失败 \(Self.k2ProbeMaxReconnectAttempts) 次，停止格式探针（可手动重连再试）")
                } else {
                    let delay = min(2 * k2ProbeReconnectAttempts, 10)   // 2/4/6/8/10/10s 退避
                    log("格式探针中断（\(state == .failed ? "重连失败" : "车机断链")），\(delay)s 后自动重连继续第 \(k2ProbeIndex + 1) 项（第 \(k2ProbeReconnectAttempts)/\(Self.k2ProbeMaxReconnectAttempts) 次重试）")
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(delay)) { [weak self] in
                        guard let self, self.k2ProbeActive,
                              self.k2ProbeIndex < Self.k2ProbeVariants.count else { return }
                        if self.transport.reconnectToRemembered() {
                            self.log("自动重连中…（连上后会自动重跑握手并继续格式探针）")
                        } else {
                            self.log("自动重连失败：没有已记住的车机标识，请手动重新连接")
                            self.k2ProbeActive = false
                        }
                    }
                }
            }
        }
    }

    func transport(_ transport: CoreBluetoothTransport, didReceiveData data: Data) {
        rxChunkCount += 1
        if sniffMode {
            // v1.2.10/b55：抓包模式——每条通知原样记录（完整 hex + 本地毫秒时间戳），
            // 不进任何解析/累帧，保证抓到的 wire 与车机发出的字节序完全一致。
            let hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
            let ts = Self.sniffTimestamp()
            log("抓包 RX#\(rxChunkCount) \(data.count)B @\(ts): \(hex)")
            return
        }
        if rxChunkCount <= 3 || probeActive {
            let hex = data.prefix(28).map { String(format: "%02X", $0) }.joined(separator: " ")
            log("RX#\(rxChunkCount) \(data.count)B: \(hex)")
        }
        // v1.1.8：配对期间车机回的是老协议加密帧，交给配对会话解密切帧，
        // 不走 V3 FrameAccumulator（帧长公式虽同为 len+13，尾部结构不同）。
        // v1.2.4：遥测阶段（.telemetry）老协议 READ_ACK 也走这里，不再进 V3。
        if let pairing, pairing.phase != .failed {
            pairing.feed(Array(data))
            return
        }
        let frames = frameAccumulator.feed(Array(data))
        for frame in frames {
            rxFrameCount += 1
            if rxFrameCount <= 6 || probeActive {
                let hex = frame.prefix(28).map { String(format: "%02X", $0) }.joined(separator: " ")
                log("帧#\(rxFrameCount) \(frame.count)B: \(hex)")
            }
            // 车机自发帧始终喂给自动发现器缓冲（手动重分析也依赖它）；
            // 只有"等凭证"阶段才自动触发分析。
            discovery.observe(frame: frame)
            if awaitingCredentialDiscovery {
                if let hit = discovery.discoverIfNeeded(observation: discoveryObservation) {
                    applyDiscovered(hit)
                }
                continue
            }
            guard let session else { continue }
            let wasReady = session.isReady
            apply(session.handle(frame: frame))
            if !wasReady && session.isReady {
                pairingPrompt = nil
                connectionState = .ready
                startPolling()
                snapshot.bleConnected = true
                log("V3 握手通过，开始遥测轮询")
            }
        }
        // 车机有字节进来但始终切不出帧 → 提示格式待校准
        if rxChunkCount == 5 && rxFrameCount == 0 {
            let hex = data.prefix(28).map { String(format: "%02X", $0) }.joined(separator: " ")
            log("已收到 \(rxChunkCount) 个通知但切出 0 帧（样例 \(hex)）：车机帧格式与两种已知假设均不符，请把本行发回")
        }
    }

    private func apply(_ updates: [TelemetryFieldUpdate]) {
        for update in updates {
            switch update {
            case let .speedKmh(v):
                snapshot.speedKmh = v
                snapshot.telemetrySource = .ble
                snapshot.isSimulated = false
                snapshot.speedHistory.append(v)
                if snapshot.speedHistory.count > 32 { snapshot.speedHistory.removeFirst() }
                snapshot.maxSpeedKmh = max(snapshot.maxSpeedKmh, v)
                snapshot.avgSpeedKmh = snapshot.speedHistory.reduce(0, +) / Double(snapshot.speedHistory.count)
            case let .batteryPercent(v):
                snapshot.rawReportedBatteryPercent = v
                fuseCalibration(reported: v)
            case let .powerWatts(v):
                snapshot.vehiclePowerWatts = v
                snapshot.peakPowerWatts = max(snapshot.peakPowerWatts, v)
                snapshot.peakRegenWatts = min(snapshot.peakRegenWatts, v)
            case let .voltage(v):
                snapshot.vehicleBatteryVoltage = v
                let estimate = estimator.update(voltageVolts: v,
                                                powerWatts: snapshot.vehiclePowerWatts ?? 0,
                                                config: batteryConfig,
                                                uptime: uptime)
                latestEstimate = estimate
                snapshot.batteryNominalVoltage = estimate.nominalVoltage
                fuseCalibration(reported: snapshot.rawReportedBatteryPercent)
            case let .rangeKm(v):
                snapshot.vehicleRangeKm = v
            }
        }
    }

    /// 校准融合：上报值 + 学习偏移 = 校准显示值；无偏移时保持原逻辑。
    private func fuseCalibration(reported: Int?) {
        if let reported, let est = latestEstimate {
            let status = socCalibrator.feed(reportedPercent: reported,
                                            estimate: est,
                                            speedKmh: snapshot.speedKmh,
                                            powerWatts: snapshot.vehiclePowerWatts ?? 0,
                                            config: batteryConfig,
                                            uptime: uptime)
            batteryCalibration = status
            if let note = status.lastNote {
                log(note)
            }
            if let calibrated = status.calibratedPercent {
                snapshot.vehicleBatteryPercent = calibrated
                snapshot.batterySourceKind = .blePercent
                snapshot.batteryIsEstimated = status.learnedOffsetPercent != 0
                return
            }
        }
        // 无上报值时回退纯电压估算（1.4.1 estimatedSoc 行为）
        if snapshot.vehicleBatteryPercent == nil, let est = latestEstimate {
            snapshot.vehicleBatteryPercent = est.percent
            snapshot.batterySourceKind = .voltageEstimated
            snapshot.batteryIsEstimated = true
        }
    }

    // MARK: - 电量校准（设置页入口）

    /// 一键校准：以当前 OCV 电压估算为真值。
    func manualCalibrateNow() {
        guard let est = latestEstimate, let reported = snapshot.rawReportedBatteryPercent else {
            log("电量校准失败：需要车机上报电量与电压数据，请先连接车机并等数据就绪")
            return
        }
        batteryCalibration = socCalibrator.manualCalibrate(reportedPercent: reported, estimate: est)
        let off = batteryCalibration.learnedOffsetPercent
        if let calibrated = batteryCalibration.calibratedPercent {
            snapshot.vehicleBatteryPercent = calibrated
            snapshot.batterySourceKind = .blePercent
            snapshot.batteryIsEstimated = off != 0
        }
        log("手动校准完成：上报 \(reported)% → 显示 \(batteryCalibration.calibratedPercent.map(String.init) ?? "--")%（偏移 \(off >= 0 ? "+" : "")\(off)%）")
    }

    /// 清除校准数据。
    func resetCalibration() {
        batteryCalibration = socCalibrator.reset()
        if let raw = snapshot.rawReportedBatteryPercent {
            snapshot.vehicleBatteryPercent = raw
        }
        snapshot.batteryIsEstimated = false
        snapshot.batterySourceKind = .blePercent
        log("校准数据已清除，恢复车机原始上报值")
    }

    func transport(_ transport: CoreBluetoothTransport, didFail error: Error) {
        log("BLE 错误：\(error.localizedDescription)")
    }
}

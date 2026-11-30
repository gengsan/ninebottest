import Foundation
import Combine

/// 主控制器。对齐 IPA 的 `DashboardController`（v1.4.1 新增
/// `@Published navSimpleModeEnabled`，带 didSet 触发静态切换即时刷新）。
@MainActor
final class DashboardController: ObservableObject {
    @Published var connectionState: NinebotBLEConnectionState = .idle
    @Published var snapshot = TelemetrySnapshot()
    @Published var theme: DashboardTheme = .aeroNav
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
    @Published var navDestination: String = ""
    @Published var demoMode: Bool = false
    @Published var navHUD: NavigationHUDState? {
        didSet { refreshNavHUD() }
    }

    let transport = CoreBluetoothTransport()
    /// 调试日志实时上传（可在设置页开关/改地址）。
    let uploader = DiagnosticUploader()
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

    init() {
        transport.delegate = self
        transport.eventLog = { [weak self] message in
            Task { @MainActor in self?.log(message) }
        }
        if let creds = KeychainCredentialStore.load() {
            amapKey = UserDefaults.standard.string(forKey: "amapKey") ?? ""
            log(creds.redactedSummary)
        }
        amapKey = UserDefaults.standard.string(forKey: "amapKey") ?? ""
        navSimpleModeEnabled = UserDefaults.standard.bool(forKey: "navSimpleModeEnabled")
        log("App 启动：设备ID \(uploader.deviceIDForDisplay) · v\(UpdateChecker.currentVersion()) b\(UpdateChecker.currentBuild())")
    }

    // MARK: - 连接控制

    func connect(deviceName: String? = nil) {
        transport.connect(name: deviceName)
    }

    func disconnect() {
        stopPolling()
        transport.disconnect()
    }

    func saveCredentials(_ credentials: NinebotBLECredentials) {
        KeychainCredentialStore.save(credentials)
        log("凭证已安全存储（Keychain）")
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
        guard connectionState == .ready else { return }
        guard let session, session.isReady else { return }
        guard heartbeat.shouldSend(rttMs: nil) else { return }

        let field = pollFields[pollIndex % pollFields.count]
        pollIndex += 1
        if let request = session.nextRead(for: field) {
            transport.send(request)
        }
    }

    private func log(_ message: String) {
        diagnostics.append(message)
        if diagnostics.count > 200 { diagnostics.removeFirst() }
        // 同步给远程日志上传器（电脑浏览器可实时查看）
        uploader.enqueue(message)
    }
}

// MARK: - BLETransportDelegate

extension DashboardController: BLETransportDelegate {
    func transport(_ transport: CoreBluetoothTransport, didChangeState state: NinebotBLEConnectionState) {
        connectionState = state
        if state == .ready {
            // GATT 就绪 ≠ 握手完成：先跑 V3 三段式，成功后才开始轮询
            let s = V3ReadOnlySession(credentials: KeychainCredentialStore.load())
            s.attach { [weak self] bytes in self?.transport.send(bytes) }
            s.eventLog = { [weak self] message in
                Task { @MainActor in self?.log(message) }
            }
            session = s
            rxChunkCount = 0
            rxFrameCount = 0
            frameAccumulator = FrameAccumulator()
            connectionState = .handshaking
            s.startHandshake()
            log("GATT 已连接（特征值就绪），开始 V3 握手；若 5 秒后仍无数据，看下方握手诊断")
        }
        if state == .disconnected || state == .failed {
            stopPolling()
            session = nil
            snapshot.bleConnected = false
        }
    }

    func transport(_ transport: CoreBluetoothTransport, didReceiveData data: Data) {
        rxChunkCount += 1
        if rxChunkCount <= 3 {
            let hex = data.prefix(28).map { String(format: "%02X", $0) }.joined(separator: " ")
            log("RX#\(rxChunkCount) \(data.count)B: \(hex)")
        }
        let frames = frameAccumulator.feed(Array(data))
        for frame in frames {
            rxFrameCount += 1
            if rxFrameCount <= 6 {
                let hex = frame.prefix(28).map { String(format: "%02X", $0) }.joined(separator: " ")
                log("帧#\(rxFrameCount) \(frame.count)B: \(hex)")
            }
            guard let session else { continue }
            let wasReady = session.isReady
            apply(session.handle(frame: frame))
            if !wasReady && session.isReady {
                connectionState = .ready
                startPolling()
                snapshot.bleConnected = true
                log("V3 握手通过，开始遥测轮询")
            }
        }
        // 车机有字节进来但始终切不出帧 → 提示格式待校准
        if rxChunkCount == 5 && rxFrameCount == 0 {
            let hex = data.prefix(28).map { String(format: "%02X", $0) }.joined(separator: " ")
            log("已收到 \(rxChunkCount) 个通知但切出 0 帧（样例 \(hex)）：车机帧格式与 5A A5+len 假设不符，请把本行发回")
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

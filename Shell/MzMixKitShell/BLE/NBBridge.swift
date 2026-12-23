import Foundation
import CoreBluetooth
import WebKit

/// JS Bridge：WKWebView ↔ CoreBluetoothTransport。
/// 契约见 BRIDGE_CONTRACT.md。网页侧由 webble-polyfill.js 模拟 navigator.bluetooth。
final class NBBridge: NSObject, WKScriptMessageHandler {

    private weak var webView: WKWebView?
    private let transport = CoreBluetoothTransport()
    /// 扫描期间发现的设备（id → 广播信息），scan 命令 4s 后汇总回 JS。
    private var scanDevices: [String: ScanEntry] = [:]
    private var scanCallbackId: Int?
    private var scanTimer: Timer?
    /// 连接完成后发现到的服务/特征，供 getAdv 与 connect 回调使用。
    private var discoveredServices: [[String: Any]] = []
    private var connectedAdv: [String: Any] = [:]

    private struct ScanEntry {
        let id: String
        let name: String
        let rssi: Int
    }

    init(webView: WKWebView) {
        self.webView = webView
        super.init()
        transport.delegate = self
        transport.eventLog = { [weak self] text in
            self?.emit(["type": "state", "state": text])
        }
        transport.onPoweredOn = { [weak self] in
            self?.flushPendingScanIfNeeded()
        }
        transport.onDeviceDiscovered = { [weak self] dev in
            guard let self else { return }
            let id = dev.id.uuidString
            self.scanDevices[id] = ScanEntry(id: id, name: dev.name, rssi: dev.rssi)
            // web-b143：扫到一台就立刻推给网页（选择器逐台显示），不再等 4 秒整轮汇总。
            self.emit(["type": "device", "device": ["id": id, "name": dev.name, "rssi": dev.rssi]])
        }
        transport.onVehicleAdvertisement = { [weak self] name, mfg in
            guard let self, let mfg else { return }
            if let info = NBAdvInfo.parse(mfg) {
                self.connectedAdv = [
                    "name": name ?? "",
                    "mfg": Array(mfg),
                    "modelCode": info.modelCode.map { Int($0) } as Any,
                    "snLen": info.snLength as Any
                ]
                self.emit(["type": "adv", "data": self.connectedAdv])
            }
        }
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "nbBridge",
              let body = message.body as? [String: Any],
              let cmd = body["cmd"] as? String else { return }
        // JS Number 经 WKWebView 桥接后可能是 NSNumber/Double，直接 as? Int 会失败成 -1
        // 导致 callback 静默丢弃（cb>=0 守卫）——这正是「点扫描没反应」的根因之一。
        let cb: Int
        if let n = body["cb"] as? NSNumber { cb = n.intValue }
        else if let d = body["cb"] as? Double { cb = Int(d) }
        else { cb = body["cb"] as? Int ?? -1 }
        switch cmd {
        case "scan":
            let ninebotOnly = body["ninebotOnly"] as? Bool ?? true
            handleScan(cb: cb, ninebotOnly: ninebotOnly)
        case "diag":
            // v1.0.2：扫描诊断——把原生侧状态回传网页，供「扫描诊断」按钮打印。
            callback(cb, ok: true, data: [
                "poweredOn": transport.isPoweredOn,
                "scanning": scanCallbackId != nil,
                "lastScanAt": lastScanAt,
                "lastScanCount": lastScanCount,
                "lastScanMs": lastScanMs,
                "lastError": lastScanError,
                "deviceCount": scanDevices.count
            ])
        case "connect":
            let id = body["id"] as? String ?? ""
            handleConnect(cb: cb, id: id)
        case "write":
            let data = (body["data"] as? [NSNumber])?.map { $0.uint8Value } ?? []
            transport.send(data)
            callback(cb, ok: true, data: [:])
        case "read":
            // 只读 Device Name(0x2A00)，连接时已缓存；其余特征按空返回。
            callback(cb, ok: true, data: ["data": connectedAdv["nameBytes"] ?? []])
        case "disconnect":
            transport.disconnect()
            callback(cb, ok: true, data: [:])
        case "notify":
            // 订阅在 connect 阶段由 CoreBluetoothTransport 自动完成；这里只确认。
            callback(cb, ok: true, data: [:])
        case "getAdv":
            callback(cb, ok: true, data: connectedAdv.isEmpty ? ["name": transport.advertisedName ?? ""] : connectedAdv)
        case "setKeepAlive":
            // 后台保活由 UIBackgroundModes=bluetooth-central 提供，连接态天然保活。
            callback(cb, ok: true, data: [:])
        case "sysNotify":
            // v1.1.4 / web-b150：网页通知中心投递 iOS 系统级本地通知（锁屏/后台可见）。
            let title = body["title"] as? String ?? "MzMixKit"
            let text = body["body"] as? String ?? ""
            let sound = body["sound"] as? Bool ?? true
            NBNotification.shared.post(title: title, body: text, sound: sound)
            callback(cb, ok: true, data: [:])
        default:
            callback(cb, ok: false, data: ["message": "unknown cmd \(cmd)"])
        }
    }

    // MARK: - 命令处理

    private func handleScan(cb: Int, ninebotOnly: Bool) {
        // web-b142：上一轮 scan 仍挂起（连点/换模式并发）时先回包，否则旧 cb 被覆盖后永不回调，
        // 网页只能干等 12s 超时。网页侧已用 supersede token 规避，这里再兜一层。
        if let oldCb = scanCallbackId {
            scanCallbackId = nil
            pendingScan = nil
            scanTimer?.invalidate()
            callback(oldCb, ok: true, data: ["devices": [], "superseded": true])
        }
        scanTimer?.invalidate()
        scanDevices.removeAll()
        lastScanError = ""
        lastScanAt = ISO8601DateFormatter().string(from: Date())

        // v1.0.2：蓝牙未就绪（App 刚启动 CBCentralManager 尚未 poweredOn）时，
        // 旧代码 startDeviceScan 直接 return，扫描被静默吞掉，4 秒后只回空列表——
        // 用户看到的就是「点了没反应」。这里登记待办，等 poweredOn 回调再自动开扫。
        guard transport.isPoweredOn else {
            pendingScan = (cb, ninebotOnly)
            scanCallbackId = cb
            emit(["type": "state", "state": "蓝牙初始化中，就绪后自动开始扫描…"])
            // 兜底：8 秒仍未就绪则明确报错，不再无限等待。
            scanTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: false) { [weak self] _ in
                guard let self, self.pendingScan != nil else { return }
                self.pendingScan = nil
                self.scanCallbackId = nil
                self.lastScanError = "蓝牙未就绪（未授权或未开启）"
                self.callback(cb, ok: false, data: ["message": "蓝牙未就绪：请打开手机蓝牙，并在 iOS 设置中允许本 App 使用蓝牙"])
            }
            return
        }
        startScanNow(cb: cb, ninebotOnly: ninebotOnly)
    }

    /// CBCentralManager 变为 poweredOn 后，若之前有排队的手选扫描则立即补做。
    func flushPendingScanIfNeeded() {
        guard let p = pendingScan, transport.isPoweredOn else { return }
        pendingScan = nil
        scanTimer?.invalidate()
        startScanNow(cb: p.cb, ninebotOnly: p.ninebotOnly)
    }

    private func startScanNow(cb: Int, ninebotOnly: Bool) {
        scanCallbackId = cb
        scanStartedAt = Date()
        emit(["type": "state", "state": ninebotOnly ? "正在扫描附近九号车机…" : "正在全量扫描附近设备…"])
        transport.startDeviceScan(ninebotOnly: ninebotOnly)
        // 4 秒汇总：足够发现附近车机，又不让 UI 等太久。
        scanTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            guard let self, let cb = self.scanCallbackId else { return }
            self.scanCallbackId = nil
            self.transport.stopDeviceScan()
            self.lastScanMs = Int(Date().timeIntervalSince(self.scanStartedAt ?? Date()) * 1000)
            let list = self.scanDevices.values.map { ["id": $0.id, "name": $0.name, "rssi": $0.rssi] as [String: Any] }
            self.lastScanCount = list.count
            self.callback(cb, ok: true, data: ["devices": list])
        }
    }

    private func handleConnect(cb: Int, id: String) {
        guard let uuid = UUID(uuidString: id) else {
            callback(cb, ok: false, data: ["message": "invalid device id"])
            return
        }
        pendingConnectCallback = cb
        // v1.1.3：连接/握手阶段打开 TX 诊断（写类型/队列/写出帧/通知订阅），过程日志经 state 事件
        // 上传到网页运行记录（/logs），用于排查「GATT 连上但车机不应答 PRE_COMM」；15 秒后自动关。
        transport.txDiagnostics = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.transport.txDiagnostics = false
        }
        transport.connect(identifier: uuid)
        // 连接超时 20s
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.pendingConnectCallback == cb else { return }
            self.pendingConnectCallback = nil
            self.callback(cb, ok: false, data: ["message": "连接超时，请确认车机通电且靠近"])
        }
    }

    private var pendingConnectCallback: Int?

    // v1.0.2：扫描诊断状态（供 diag 命令回传）
    private var lastScanAt: String = ""
    private var lastScanCount: Int = 0
    private var lastScanMs: Int = 0
    private var lastScanError: String = ""
    private var scanStartedAt: Date?
    private var pendingScan: (cb: Int, ninebotOnly: Bool)?

    // MARK: - JS 回调 / 事件

    private func callback(_ cb: Int, ok: Bool, data: [String: Any]) {
        guard cb >= 0 else { return }
        // web-b142：JS 约定第三参就是 data（polyfill `__nbCallback(id, ok, data)`）。
        // 此前把 {ok, data} 整个 payload 当第三参传下去，网页取 res.devices/res.poweredOn/res.services
        // 全是 undefined —— 「扫描永远 0 台、diag 全 undefined、错误文案 undefined」的根因。
        // 网页侧 b142 已做兼容解包；这里改为只传 data，新 IPA 起两端都干净。
        var payload = data
        if !ok && payload["message"] == nil { payload["message"] = "BLE 操作失败" }
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let s = String(data: json, encoding: .utf8) else { return }
        evaluate("window.__nbCallback(\(cb), \(ok ? "true" : "false"), \(s));")
    }

    private func emit(_ ev: [String: Any]) {
        guard let json = try? JSONSerialization.data(withJSONObject: ev),
              let s = String(data: json, encoding: .utf8) else { return }
        evaluate("window.__nbBLEEvent(\(s));")
    }

    private func evaluate(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js) { _, _ in }
        }
    }

    deinit {
        scanTimer?.invalidate()
        transport.disconnect()
    }
}

// MARK: - BLETransportDelegate → JS 事件

extension NBBridge: BLETransportDelegate {
    func transport(_ transport: CoreBluetoothTransport, didChangeState state: NinebotBLEConnectionState) {
        if state == .ready {
            buildServicesSnapshot()
            if let cb = pendingConnectCallback {
                pendingConnectCallback = nil
                // v1.1.3：把真实广播名（LocalName 优先）随 connect 回包给网页——PRE_COMM 初始掩码的
                // 密钥材料。此前网页只拿扫描列表的平台名（GATT 名），两者不同时掩码必错、车机静默。
                callback(cb, ok: true, data: ["services": discoveredServices,
                                              "name": transport.advertisedName ?? ""])
            }
        }
        emit(["type": "state", "state": state.rawValue])
    }

    func transport(_ transport: CoreBluetoothTransport, didReceiveData data: Data) {
        emit(["type": "notification", "data": Array(data)])
    }

    func transport(_ transport: CoreBluetoothTransport, didFail error: Error) {
        if let cb = pendingConnectCallback {
            pendingConnectCallback = nil
            callback(cb, ok: false, data: ["message": error.localizedDescription])
        }
        emit(["type": "error", "message": error.localizedDescription])
        if stateIsDisconnectedLike(error) { emit(["type": "disconnected"]); }
    }

    private func stateIsDisconnectedLike(_ error: Error) -> Bool {
        // 断链由 didChangeState(.disconnected) 处理，这里仅错误路径兜底不重复发。
        false
    }

    /// 把发现到的服务/特征序列化给 JS，让 polyfill 能按 UUID 匹配（含 Nordic/九号双档位）。
    private func buildServicesSnapshot() {
        var result: [[String: Any]] = []
        guard let p = transport.currentPeripheral else { return }
        for service in p.services ?? [] {
            var chars: [[String: Any]] = []
            for c in service.characteristics ?? [] {
                var entry: [String: Any] = ["uuid": c.uuid.uuidString]
                // Device Name(0x2A00)：把 GATT 名回填，供网页 rebindName 用真实广播名重建加密上下文。
                if c.uuid.uuidString == "00002A00-0000-1000-8000-00805F9B34FB",
                   let name = transport.advertisedName {
                    entry["value"] = Array(name.utf8)
                    connectedAdv["nameBytes"] = Array(name.utf8)
                }
                chars.append(entry)
            }
            result.append(["uuid": service.uuid.uuidString, "chars": chars])
        }
        discoveredServices = result
    }
}

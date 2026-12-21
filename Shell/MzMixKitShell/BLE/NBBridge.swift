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
        transport.onDeviceDiscovered = { [weak self] dev in
            guard let self else { return }
            let id = dev.id.uuidString
            self.scanDevices[id] = ScanEntry(id: id, name: dev.name, rssi: dev.rssi)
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
        let cb = body["cb"] as? Int ?? -1
        switch cmd {
        case "scan":
            let ninebotOnly = body["ninebotOnly"] as? Bool ?? true
            handleScan(cb: cb, ninebotOnly: ninebotOnly)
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
        default:
            callback(cb, ok: false, data: ["message": "unknown cmd \(cmd)"])
        }
    }

    // MARK: - 命令处理

    private func handleScan(cb: Int, ninebotOnly: Bool) {
        scanTimer?.invalidate()
        scanDevices.removeAll()
        scanCallbackId = cb
        transport.startDeviceScan(ninebotOnly: ninebotOnly)
        // 4 秒汇总：足够发现附近车机，又不让 UI 等太久。
        scanTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            guard let self, let cb = self.scanCallbackId else { return }
            self.scanCallbackId = nil
            self.transport.stopDeviceScan()
            let list = self.scanDevices.values.map { ["id": $0.id, "name": $0.name, "rssi": $0.rssi] as [String: Any] }
            self.callback(cb, ok: true, data: ["devices": list])
        }
    }

    private func handleConnect(cb: Int, id: String) {
        guard let uuid = UUID(uuidString: id) else {
            callback(cb, ok: false, data: ["message": "invalid device id"])
            return
        }
        pendingConnectCallback = cb
        transport.connect(identifier: uuid)
        // 连接超时 20s
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.pendingConnectCallback == cb else { return }
            self.pendingConnectCallback = nil
            self.callback(cb, ok: false, data: ["message": "连接超时，请确认车机通电且靠近"])
        }
    }

    private var pendingConnectCallback: Int?

    // MARK: - JS 回调 / 事件

    private func callback(_ cb: Int, ok: Bool, data: [String: Any]) {
        guard cb >= 0 else { return }
        let payload: [String: Any] = ["ok": ok, "data": data]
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
                callback(cb, ok: true, data: ["services": discoveredServices])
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

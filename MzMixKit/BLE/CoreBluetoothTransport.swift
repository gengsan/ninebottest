import Foundation
import CoreBluetooth

/// 传输层回调。对齐 IPA 的 `CoreBluetoothTransport` 职责边界：
/// 只负责 GATT 连接 / 服务发现 / 订阅 / 收发字节，不懂九号协议。
protocol BLETransportDelegate: AnyObject {
    func transport(_ transport: CoreBluetoothTransport, didChangeState state: NinebotBLEConnectionState)
    func transport(_ transport: CoreBluetoothTransport, didReceiveData data: Data)
    func transport(_ transport: CoreBluetoothTransport, didFail error: Error)
}

/// 扫描发现的一台 BLE 设备（手选连接列表行）。
struct DiscoveredDevice: Identifiable, Equatable {
    let id: UUID
    var name: String      // 可能为空（无名广播）
    var rssi: Int
}

final class CoreBluetoothTransport: NSObject {
    weak var delegate: BLETransportDelegate?
    /// 过程日志（扫描回退、设备名等），供 UI 直接展示，避免"点了没反应"。
    var eventLog: ((String) -> Void)?
    /// 手选模式：每发现一台设备回调一次（RSSI 变化会重复回调同 id）。
    var onDeviceDiscovered: ((DiscoveredDevice) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var targetName: String?
    private var connectTimeoutTimer: Timer?
    private var fallbackScanTimer: Timer?
    /// false = 按车机 NUS 服务过滤扫描；true = 无过滤全量扫描（广播不带 NUS 时的兜底）。
    private var unfilteredScan = false
    /// 用户是否点了「连接」。避免启动时 poweredOn 回调就自动扫描。
    private var wantsConnection = false
    /// 手选模式：正在展示设备列表，didDiscover 只上报不自动连接。
    private var pickerMode = false
    /// 手选扫描期间发现的设备（id → peripheral），点选后直接发起 GATT 连接。
    private var discovered: [UUID: CBPeripheral] = [:]

    /// 复用系统已连接设备（iOS 13+）。对齐 v1.3.4「免广播复用已连蓝牙」。
    /// 持久化到 UserDefaults：跨启动可用「重连上次设备」。
    private var rememberedPeripheralIdentifier: UUID? {
        didSet {
            if let id = rememberedPeripheralIdentifier {
                UserDefaults.standard.set(id.uuidString, forKey: "lastDeviceIdentifier")
            }
        }
    }

    /// 上次成功连接的设备 id（供 UI「重连上次设备」）。
    var lastDeviceIdentifier: UUID? {
        UserDefaults.standard.string(forKey: "lastDeviceIdentifier").flatMap(UUID.init(uuidString:))
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var isReady: Bool {
        writeCharacteristic != nil && notifyCharacteristic != nil
    }

    func connect(name: String? = nil) {
        targetName = name
        unfilteredScan = false
        wantsConnection = true
        delegate?.transport(self, didChangeState: .scanning)
        switch central.state {
        case .poweredOn:
            startScan()
        case .unauthorized:
            eventLog?("蓝牙权限被拒绝：请到 iOS 设置 → MzMixKit → 打开「蓝牙」")
            delegate?.transport(self, didChangeState: .failed)
        case .poweredOff:
            eventLog?("手机蓝牙未开启：请在控制中心打开蓝牙后重试")
            delegate?.transport(self, didChangeState: .failed)
        case .unsupported:
            eventLog?("本机蓝牙硬件不支持 BLE")
            delegate?.transport(self, didChangeState: .failed)
        default:
            // 仍在初始化：poweredOn 回调里会自动开始扫描
            eventLog?("蓝牙模块初始化中…")
        }
    }

    // MARK: 手选连接（v1.1.2：用户从设备列表里挑）

    /// 打开设备列表扫描：全量无过滤，发现即回调（不自动连接）。
    func startDeviceScan() {
        guard central.state == .poweredOn else {
            eventLog?("蓝牙未就绪，稍后再试")
            return
        }
        pickerMode = true
        unfilteredScan = false
        discovered.removeAll()
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        eventLog?("设备列表扫描中…（车机请通电唤醒）")
    }

    func stopDeviceScan() {
        pickerMode = false
        if central.isScanning { central.stopScan() }
    }

    /// 用户点选了一台设备（来自列表或「重连上次」）。
    func connect(identifier: UUID) {
        wantsConnection = true
        stopDeviceScan()
        discovered.removeAll()
        let p = central.retrievePeripherals(withIdentifiers: [identifier]).first
        guard let target = p else {
            eventLog?("设备已不可用（可能已断开广播），请重新扫描")
            delegate?.transport(self, didChangeState: .failed)
            return
        }
        connect(to: target)
        // 手选连接超时兜底（自动模式由 startScan 设置计时器）
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            guard let self, self.peripheral != nil, !self.isReady else { return }
            self.eventLog?("连接 15 秒未完成：设备可能离开范围，重试")
            self.delegate?.transport(self, didChangeState: .failed)
        }
    }

    func disconnect() {
        wantsConnection = false
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        fallbackScanTimer?.invalidate()
        fallbackScanTimer = nil
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        delegate?.transport(self, didChangeState: .disconnected)
    }

    func send(_ bytes: [UInt8]) {
        guard let characteristic = writeCharacteristic, let p = peripheral else { return }
        let data = Data(bytes)
        p.writeValue(data, for: characteristic, type: .withResponse)
    }

    private func startScan() {
        let Services = [NinebotNUSConstants.serviceUUID]
        // 优先复用已记住的设备
        if let identifier = rememberedPeripheralIdentifier,
           let found = central.retrievePeripherals(withIdentifiers: [identifier]).first {
            connect(to: found)
            return
        }
        let connected = central.retrieveConnectedPeripherals(withServices: Services)
        if let match = connected.first(where: { nameMatches($0.name) }) {
            connect(to: match)
            return
        }
        unfilteredScan = false
        central.scanForPeripherals(withServices: Services, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        eventLog?("开始扫描车机（NUS 服务过滤）…")
        // 8 秒无果则回退全量扫描：兼容广播不带 NUS UUID 的固件/休眠唤醒瞬间
        fallbackScanTimer?.invalidate()
        fallbackScanTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            guard let self, self.peripheral == nil, !self.unfilteredScan else { return }
            self.unfilteredScan = true
            self.central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            self.eventLog?("NUS 过滤未命中，已回退为全量扫描（按车机名匹配）")
        }
        connectTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.central.stopScan()
            self.eventLog?("30 秒未扫到车机：请确认车已通电（拧电门/按键唤醒）且靠近手机")
            self.delegate?.transport(self, didChangeState: .failed)
        }
    }

    private func nameMatches(_ name: String?) -> Bool {
        guard let target = targetName else { return true }
        guard let name else { return false }
        return name == target || name.hasPrefix(target)
    }

    private func connect(to p: CBPeripheral) {
        central.stopScan()
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        fallbackScanTimer?.invalidate()
        fallbackScanTimer = nil
        peripheral = p
        rememberedPeripheralIdentifier = p.identifier
        p.delegate = self
        eventLog?("发现车机 \(p.name ?? "(无名)")，连接中…")
        delegate?.transport(self, didChangeState: .connecting)
        central.connect(p, options: nil)
    }
}

extension CoreBluetoothTransport: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if wantsConnection && peripheral == nil { startScan() }
        case .unauthorized, .unsupported, .poweredOff:
            delegate?.transport(self, didFail: NSError(domain: "BLE", code: central.state.rawValue,
                                                        userInfo: [NSLocalizedDescriptionKey: "蓝牙不可用"]))
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // peripheral.name 可能在广告解析前为 nil，回退到广播里的 LocalName
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
        if pickerMode {
            discovered[peripheral.identifier] = peripheral
            onDeviceDiscovered?(DiscoveredDevice(id: peripheral.identifier,
                                                 name: name ?? "", rssi: RSSI.intValue))
            return
        }
        guard nameMatches(name) else { return }
        connect(to: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        delegate?.transport(self, didChangeState: .discovering)
        // 不过滤服务：手选的任意设备都能做服务发现，NUS 特征在 didDiscoverServices 里匹配
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        delegate?.transport(self, didFail: error ?? NSError(domain: "BLE", code: -1))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        delegate?.transport(self, didChangeState: .disconnected)
    }
}

extension CoreBluetoothTransport: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else {
            delegate?.transport(self, didFail: error ?? NSError(domain: "BLE", code: -2))
            return
        }
        for service in services where service.uuid == NinebotNUSConstants.serviceUUID {
            peripheral.discoverCharacteristics(
                [NinebotNUSConstants.writeUUID, NinebotNUSConstants.notifyUUID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else {
            delegate?.transport(self, didFail: error ?? NSError(domain: "BLE", code: -3))
            return
        }
        for c in chars {
            switch c.uuid {
            case NinebotNUSConstants.writeUUID: writeCharacteristic = c
            case NinebotNUSConstants.notifyUUID:
                notifyCharacteristic = c
                peripheral.setNotifyValue(true, for: c)
            default: break
            }
        }
        if isReady {
            rememberedPeripheralIdentifier = peripheral.identifier
            delegate?.transport(self, didChangeState: .ready)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        delegate?.transport(self, didReceiveData: data)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { delegate?.transport(self, didFail: error) }
    }
}

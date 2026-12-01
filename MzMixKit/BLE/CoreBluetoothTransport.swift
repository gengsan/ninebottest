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
    /// 凭证自动发现：把匹配车机的广播 manufacturer data 透传给上层（SN/默认密钥材料来源）。
    var onVehicleAdvertisement: ((_ name: String?, _ manufacturerData: Data?) -> Void)?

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
    /// 已记录过广播摘要的车机 id（防刷屏；每次开扫清空）。
    private var loggedAdvDevices: Set<UUID> = []
    /// TX 写入诊断开关：仅凭证探测期开启，避免常规轮询每 0.1s 刷屏。
    var txDiagnostics = false
    /// v1.1.6：canSendWriteWithoutResponse=false 时 iOS 会静默丢弃 writeWithoutResponse。
    /// 未发出的帧先入队，等 peripheralIsReady(toSendWriteWithoutResponse:) 回调再补发。
    private var pendingWrites: [[UInt8]] = []
    private static let maxPendingWrites = 32
    /// v1.2.0：定时兜底 flush。iOS 的 peripheralIsReady 回调在写队列打满后可能不再触发
    /// （实车 b44：canSend 从某刻起持续 false、回调再也不来、队列涨到 32 溢出）。
    /// 每 0.3s 主动检查一次 canSend，恢复 true 时立即补发，避免永久卡死。
    private var flushTimer: Timer?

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

    /// 当前已连接车机的标识，供凭证自动发现用（GATT 名 = 14B SN）。
    var connectedDeviceName: String? { peripheral?.name }
    var connectedIdentifier: UUID? { peripheral?.identifier }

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
        loggedAdvDevices.removeAll()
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
        stopFlushTimer()
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        clearPendingWrites(reason: "连接断开")
        delegate?.transport(self, didChangeState: .disconnected)
    }

    /// v1.2.0：集中清队列，跨会话复用通道时不让上一会话残留帧污染新连接（b44 二次会话 INIT 全丢的根因）。
    private func clearPendingWrites(reason: String) {
        if !pendingWrites.isEmpty {
            eventLog?("\(reason)：清空 \(pendingWrites.count) 帧未发出的 TX 队列")
            pendingWrites.removeAll()
        }
    }

    /// v1.2.0：定时兜底 flush 的生命周期。GATT ready 后启动，断开/失败时停止。
    private func startFlushTimer() {
        flushTimer?.invalidate()
        flushTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            self?.flushPendingWrites()
        }
    }

    private func stopFlushTimer() {
        flushTimer?.invalidate()
        flushTimer = nil
    }

    func send(_ bytes: [UInt8]) {
        guard let characteristic = writeCharacteristic, let p = peripheral else {
            if txDiagnostics { eventLog?("TX 未发出：写特征值未就绪") }
            return
        }
        // NUS 写特征通常只声明 writeWithoutResponse：强行 .withResponse 会被 iOS 静默拒绝
        // （didWriteValueFor 收到 "Writing is not permitted" 或根本无回调）。按属性选类型。
        let props = characteristic.properties
        let writeType: CBCharacteristicWriteType = props.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        if txDiagnostics {
            let hex = bytes.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
            eventLog?("TX \(bytes.count)B type=\(writeType == .withoutResponse ? "withoutResponse" : "withResponse") canSend=\(p.canSendWriteWithoutResponse) [\(hex)]")
        }
        // v1.1.6：canSend=false 时 writeWithoutResponse 会被静默丢弃（实车 b40 探测 4 帧全丢）。
        // 入队等 peripheralIsReady 回调补发，队列满则丢弃最旧帧并告警。
        if writeType == .withoutResponse && !p.canSendWriteWithoutResponse {
            if pendingWrites.count >= Self.maxPendingWrites {
                pendingWrites.removeFirst()
                eventLog?("TX 队列已满，丢弃最旧帧（canSend=false 持续）")
            }
            pendingWrites.append(bytes)
            eventLog?("TX \(bytes.count)B 入队等待（canSend=false），当前队列 \(pendingWrites.count) 帧")
            return
        }
        p.writeValue(Data(bytes), for: characteristic, type: writeType)
    }

    /// 系统通知可再次 writeWithoutResponse 时补发排队帧。
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        flushPendingWrites(tag: "就绪回调")
    }

    /// v1.2.0：逐帧补发。每写一帧都重新检查 canSend，iOS 缓冲再次打满时立即停手，
    /// 剩余帧留在队列等下一次回调/定时兜底——避免旧实现「一次性全写又打满 → 回调再也不来」的死锁。
    private func flushPendingWrites(tag: String = "定时兜底") {
        guard !pendingWrites.isEmpty else { return }
        guard let characteristic = writeCharacteristic, let p = peripheral else { return }
        // 只补发 withoutResponse 帧（withResponse 从不入队）；withResponse 特征下走直接写。
        let props = characteristic.properties
        let writeType: CBCharacteristicWriteType = props.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        if writeType == .withResponse {
            let queued = pendingWrites
            pendingWrites.removeAll()
            for bytes in queued { p.writeValue(Data(bytes), for: characteristic, type: .withResponse) }
            return
        }
        var sent = 0
        while !pendingWrites.isEmpty {
            guard p.canSendWriteWithoutResponse else { break }
            let bytes = pendingWrites.removeFirst()
            p.writeValue(Data(bytes), for: characteristic, type: .withoutResponse)
            sent += 1
        }
        if sent > 0 {
            if txDiagnostics {
                eventLog?("TX \(tag)：补发 \(sent) 帧，队列剩 \(pendingWrites.count) 帧（canSend=\(p.canSendWriteWithoutResponse)）")
            } else if !pendingWrites.isEmpty {
                eventLog?("TX \(tag)：补发 \(sent) 帧，队列仍积压 \(pendingWrites.count) 帧")
            }
        }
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

        // 车机广播记录：每台只记一次，供判断仪表休眠/唤醒状态（广播里的 service/manufacturer data 会变）
        let looksLikeVehicle = (name?.hasPrefix("0WDAB") == true)
            || (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.contains(
                NinebotNUSConstants.serviceUUID) == true
        if looksLikeVehicle && !loggedAdvDevices.contains(peripheral.identifier) {
            loggedAdvDevices.insert(peripheral.identifier)
            var parts: [String] = []
            if let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
                for (uuid, data) in serviceData {
                    let hex = data.prefix(24).map { String(format: "%02X", $0) }.joined(separator: " ")
                    parts.append("sd[\(uuid.uuidString)]=\(hex)")
                }
            }
            if let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
                let hex = mfg.prefix(24).map { String(format: "%02X", $0) }.joined(separator: " ")
                parts.append("mfg=\(hex)")
            }
            if let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] {
                parts.append("svc=\(uuids.map { $0.uuidString }.joined(separator: ","))")
            }
            eventLog?("车机广播 \(name ?? "(无名)") RSSI=\(RSSI.intValue) \(parts.isEmpty ? "无 service/mfg data" : parts.joined(separator: " "))")
            onVehicleAdvertisement?(name, advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
        }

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
        stopFlushTimer()
        clearPendingWrites(reason: "车机断开")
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
            // v1.2.0：新连接特征就绪 → 清掉上一会话残留 TX + 启动定时兜底 flush
            clearPendingWrites(reason: "GATT 就绪")
            startFlushTimer()
            delegate?.transport(self, didChangeState: .ready)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        delegate?.transport(self, didReceiveData: data)
    }

    /// 通知订阅结果：之前无日志，订阅失败会静默表现为「连上但零 RX」。
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            eventLog?("通知订阅失败(\(characteristic.uuid.uuidString))：\(error.localizedDescription)")
            delegate?.transport(self, didFail: error)
        } else {
            eventLog?("通知订阅\(characteristic.isNotifying ? "成功" : "未开启")(\(characteristic.uuid.uuidString)) isNotifying=\(characteristic.isNotifying)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            // withResponse 写入失败会走这里；withoutResponse 不走（无确认）
            eventLog?("TX 写入失败：\(error.localizedDescription)")
            delegate?.transport(self, didFail: error)
        } else if txDiagnostics {
            eventLog?("TX withResponse 已确认（写入回调无错误）")
        }
    }
}

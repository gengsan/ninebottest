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

/// 九号车机 BLE 名称前缀（对齐网页 nbprotocol.js 的 MODEL_ENTRIES）。
/// 「九号专用」扫描按这 19 种前缀过滤；「全部设备」扫描不过滤（对齐网页 nbBtnScan / nbBtnScanAll）。
/// 用户车机 0WDAB2416J4314 的前缀 0WDA 在列表中。
let ninebotNamePrefixes: [String] = [
    "2PDE", "2PDA", "0WDA", "2PDD", "2VDA", "1RDA", "1RDF", "N4DE", "N4DI",
    "1PDB", "0KDK", "0MDA", "26DA", "36DC", "36DB", "3QDB", "4LDA", "4LDB", "2HDC"
]

/// 设备名是否像九号车机：前 4 位命中已知车型前缀（大小写不敏感）。
/// 对齐网页 Web Bluetooth 的 `namePrefix` filters 语义。
func isNinebotName(_ name: String?) -> Bool {
    guard let name, name.count >= 4 else { return false }
    let prefix = String(name.prefix(4)).uppercased()
    return ninebotNamePrefixes.contains(prefix)
}

final class CoreBluetoothTransport: NSObject {
    weak var delegate: BLETransportDelegate?
    /// 过程日志（扫描回退、设备名等），供 UI 直接展示，避免"点了没反应"。
    var eventLog: ((String) -> Void)?
    /// 手选模式：每发现一台设备回调一次（RSSI 变化会重复回调同 id）。
    var onDeviceDiscovered: ((DiscoveredDevice) -> Void)?
    /// v1.0.2：CBCentralManager 变为 poweredOn 时回调，供 Shell 补做排队中的手选扫描。
    var onPoweredOn: (() -> Void)?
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
    /// 手选扫描过滤：true=仅上报九号车型前缀设备（对齐网页 nbBtnScan），false=全量（nbBtnScanAll）。
    private var pickerNinebotOnly = false
    /// 手选扫描期间发现的设备（id → peripheral），点选后直接发起 GATT 连接。
    private var discovered: [UUID: CBPeripheral] = [:]
    /// 已记录过广播摘要的车机 id（防刷屏；每次开扫清空）。
    private var loggedAdvDevices: Set<UUID> = []
    /// b131：扫描期缓存的广播名与厂商广播信息。
    /// 广播名是 PRE_COMM 初始掩码的密钥材料——必须用真实广播 LocalName，而非写死的车机名。
    private var advNames: [UUID: String] = [:]
    private var advInfos: [UUID: NBAdvInfo] = [:]
    /// TX 写入诊断开关：仅凭证探测期开启，避免常规轮询每 0.1s 刷屏。
    var txDiagnostics = false
    /// v1.1.6：canSendWriteWithoutResponse=false 时 iOS 会静默丢弃 writeWithoutResponse。
    /// 未发出的帧先入队，等定时节流逐帧补发。
    private var pendingWrites: [[UInt8]] = []
    private static let maxPendingWrites = 32
    /// v1.2.1：彻底放弃 canSend 门槛。实车 b44/b45 证明该标志会在数帧后永久 false，
    /// 且底层 peripheralIsReady 回调不再触发；v1.2.0 的「检查 canSend 才发」兜底因此形同虚设。
    /// 新模型：所有 withoutResponse 帧一律入队，定时器每 0.15s 固定发一帧，靠自身节流
    /// 给 iOS 写缓冲排空时间，不再依赖任何系统回调或 canSend 状态。
    private var flushTimer: Timer?
    /// b58：连接期间每 5s 采样一次 RSSI——弱信号（-87~-93）是否为断链主因的直接证据。
    private var rssiTimer: Timer?
    private static let flushInterval: TimeInterval = 0.15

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

    /// Shell bridge 用：只读访问已连接 peripheral，用于序列化服务/特征快照给 JS。
    var currentPeripheral: CBPeripheral? { peripheral }

    /// b74：冷启动自动恢复用——CBCentralManager 异步就绪，重连前必须等 poweredOn。
    var isPoweredOn: Bool { central?.state == .poweredOn }

    /// 当前已连接车机的标识，供凭证自动发现用（GATT 名 = 14B SN）。
    var connectedDeviceName: String? { peripheral?.name }
    var connectedIdentifier: UUID? { peripheral?.identifier }

    /// b131：已连接车机的真实广播名（LocalName 优先，回退 GATT 缓存名）。
    /// 掩码密钥材料必须用这个值——换车型时写死的名字会让 PRE_COMM 必败。
    var advertisedName: String? {
        guard let p = peripheral else { return nil }
        if let n = advNames[p.identifier], !n.isEmpty { return n }
        return p.name
    }

    /// v1.1.3：按设备 id 取广播 LocalName（未连接设备也适用，供 scan 结果回传给网页当密钥材料）。
    func advName(for identifier: UUID) -> String? {
        if let n = advNames[identifier], !n.isEmpty { return n }
        return nil
    }

    /// b131：已连接车机的厂商广播信息（协议版本/型号码/SN 长度/通电状态）
    var advertisedInfo: NBAdvInfo? {
        guard let p = peripheral else { return nil }
        return advInfos[p.identifier]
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

    /// 打开设备列表扫描。ninebotOnly=true 只显示九号车机（按车型前缀过滤，
    /// 对齐网页 nbBtnScan）；false 全量不过滤（对齐网页 nbBtnScanAll）。发现即回调，不自动连接。
    func startDeviceScan(ninebotOnly: Bool = false) {
        guard central.state == .poweredOn else {
            eventLog?("蓝牙未就绪，稍后再试")
            return
        }
        pickerMode = true
        pickerNinebotOnly = ninebotOnly
        unfilteredScan = false
        discovered.removeAll()
        loggedAdvDevices.removeAll()
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        eventLog?(ninebotOnly
                  ? "九号专用扫描中…（仅列出 \(ninebotNamePrefixes.count) 种已知车型，车机请通电）"
                  : "全量扫描中…（列出所有 BLE 广播设备）")
    }

    func stopDeviceScan() {
        pickerMode = false
        if central.isScanning { central.stopScan() }
    }

    /// b59：诊断自动重连——直接连回已记住的车机（不走设备列表扫描）。
    /// 返回 false 表示没有可复用的 remembered 标识（需用户手动重连）。
    func reconnectToRemembered() -> Bool {
        guard let id = rememberedPeripheralIdentifier,
              let found = central.retrievePeripherals(withIdentifiers: [id]).first else {
            return false
        }
        wantsConnection = true
        stopDeviceScan()
        connect(to: found)
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            guard let self, self.peripheral != nil, !self.isReady else { return }
            self.eventLog?("自动重连 15 秒未完成：设备可能离开范围")
            self.delegate?.transport(self, didChangeState: .failed)
        }
        return true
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
        stopRssiTimer()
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
        flushTimer = Timer.scheduledTimer(withTimeInterval: Self.flushInterval, repeats: true) { [weak self] _ in
            self?.flushPendingWrites(tag: "节流")
        }
    }

    private func stopFlushTimer() {
        flushTimer?.invalidate()
        flushTimer = nil
    }

    /// b58：RSSI 周期采样定时器（GATT 就绪后启动，断开时停止）。
    private func startRssiTimer() {
        rssiTimer?.invalidate()
        rssiTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, let p = self.peripheral else { return }
            p.readRSSI()
        }
    }

    private func stopRssiTimer() {
        rssiTimer?.invalidate()
        rssiTimer = nil
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if let error {
            eventLog?("RSSI 采样失败：\(error.localizedDescription)")
        } else {
            eventLog?("RSSI 采样：\(RSSI.intValue) dBm")
        }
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
        // v1.2.1：完全绕开 canSend。所有 withoutResponse 帧一律入队，由 0.15s 节流定时器
        // 逐帧写出——既避免瞬时连发打满 iOS 写缓冲，又不依赖持续 false 的 canSend 和不来的就绪回调。
        // withResponse 特征不受此限制（本身有 didWriteValueFor 确认，不会丢帧）。
        if writeType == .withoutResponse {
            if pendingWrites.count >= Self.maxPendingWrites {
                pendingWrites.removeFirst()
                eventLog?("TX 队列已满，丢弃最旧帧")
            }
            pendingWrites.append(bytes)
            if txDiagnostics { eventLog?("TX \(bytes.count)B 入队（节流发送），当前队列 \(pendingWrites.count) 帧") }
            return
        }
        p.writeValue(Data(bytes), for: characteristic, type: writeType)
    }

    /// 系统通知可再次 writeWithoutResponse 时补发排队帧。
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        flushPendingWrites(tag: "就绪回调")
    }

    /// v1.2.1：定时节流写出——每次 tick 只写一帧，彻底不查 canSend。
    /// b44/b45 实证 canSend 会永久 false 且就绪回调不来，v1.2.0 的 `guard canSend else break`
    /// 让兜底定时器每 0.3s 直接退出、队列永远排不空。本版靠 0.15s 固定节流给写缓冲排空时间，
    /// 用「时间」而非「系统状态」决定何时发下一帧，从根上消除死锁。
    private func flushPendingWrites(tag: String = "节流") {
        guard !pendingWrites.isEmpty else { return }
        guard let characteristic = writeCharacteristic, let p = peripheral else { return }
        let props = characteristic.properties
        let writeType: CBCharacteristicWriteType = props.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        // withResponse 帧从不入队（send 里直接写）；这里每次只写一帧 withoutResponse。
        let bytes = pendingWrites.removeFirst()
        p.writeValue(Data(bytes), for: characteristic, type: writeType)
        if txDiagnostics {
            eventLog?("TX \(tag)：写出 1 帧，队列剩 \(pendingWrites.count) 帧（canSend=\(p.canSendWriteWithoutResponse)，已忽略该状态）")
        } else if pendingWrites.count > 4 {
            eventLog?("TX \(tag)：队列仍积压 \(pendingWrites.count) 帧")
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
        if let match = connected.first(where: { matchTarget(name: $0.name, id: $0.identifier) }) {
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
        guard let target = targetName, !target.isEmpty else { return true }
        guard let name else { return false }
        return name == target || name.hasPrefix(target)
    }

    /// b131：目标匹配——指定了目标名就按名匹配；未指定（冷启动自动恢复）时只接受
    /// 九号族设备（已知车型前缀 或 厂商广播可识别），避免连上无关 BLE 设备。
    private func matchTarget(name: String?, id: UUID) -> Bool {
        guard let target = targetName, !target.isEmpty else {
            return isNinebotName(name) || advInfos[id] != nil
        }
        return nameMatches(name)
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
            onPoweredOn?()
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

        // b131：缓存真实广播名与厂商广播信息。
        // 广播名 = PRE_COMM 初始掩码的密钥材料；厂商广播 = 协议版本/型号码/SN 长度/通电状态。
        if let n = advertisementData[CBAdvertisementDataLocalNameKey] as? String, !n.isEmpty {
            advNames[peripheral.identifier] = n
        } else if let n = peripheral.name, !n.isEmpty {
            advNames[peripheral.identifier] = n
        }
        var advInfo: NBAdvInfo?
        if let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            advInfo = NBAdvInfo.parse(mfg)
            if let advInfo { advInfos[peripheral.identifier] = advInfo }
        }
        // 九号族判定：已知车型前缀 或 厂商广播可解析（老车型不在前缀表里，靠广播识别）
        // 注意用 flatMap 展开——`advInfo?.modelCode != nil` 是双层 Optional，
        // 在 modelCode 为 nil 但广播可解析时会被误判为真。
        let isNinebotFamily = isNinebotName(name) || advInfo.flatMap { $0.modelCode } != nil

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
            // 九号专用模式：只上报命中已知车型前缀 **或** 厂商广播可识别的设备
            // （机械式二代等老车型不在前缀白名单里，靠厂商广播的型号码识别）。
            // 全量模式：所有 BLE 广播设备都上报。
            if pickerNinebotOnly && !isNinebotFamily { return }
            discovered[peripheral.identifier] = peripheral
            onDeviceDiscovered?(DiscoveredDevice(id: peripheral.identifier,
                                                 name: name ?? "", rssi: RSSI.intValue))
            return
        }
        guard matchTarget(name: name, id: peripheral.identifier) else { return }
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
        // v1.2.12/b57：无条件记录断链（此前断链完全静默，无法区分「车机不应答」与
        // 「车机主动断链」——b56 实车日志显示扫描帧发完后 21s 内零日志、12s 兜底从未触发，
        // 疑似车机收到 READ 后主动断链导致会话销毁）。error 有值即 iOS 上报的断开原因。
        if let error {
            eventLog?("GATT 已断开（车机侧断链）：\(error.localizedDescription)")
        } else {
            eventLog?("GATT 已断开（车机侧断链或信号丢失，iOS 未上报错误）")
        }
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
        // v1.1.3：双档位只激活一个——车机同时暴露 Nordic NUS 与九号定制服务时，此前两个服务
        // 都会 discoverCharacteristics 并互相覆盖 writeCharacteristic/notifyCharacteristic
        // （后到者胜），网页却按「优先 NUS」拿到逻辑通道 → 写到了另一档特征、通知订阅错位 →
        // GATT 连上但车机永远不回 PRE_COMM。对齐网页连接逻辑：有 NUS 只用 NUS，没有才用定制档。
        let hasNUS = services.contains { $0.uuid == NinebotNUSConstants.serviceUUID }
        for service in services {
            if service.uuid == NinebotNUSConstants.serviceUUID {
                peripheral.discoverCharacteristics(
                    [NinebotNUSConstants.writeUUID, NinebotNUSConstants.notifyUUID], for: service)
            } else if !hasNUS && service.uuid == NinebotNUSConstants.ninebotServiceUUID {
                // b131：九号定制档位——通知特征 6e400004 优先，0x400003 作为兼容兜底
                peripheral.discoverCharacteristics(
                    [NinebotNUSConstants.ninebotWriteUUID,
                     NinebotNUSConstants.ninebotNotifyUUID,
                     NinebotNUSConstants.ninebotNotifyLegacyUUID], for: service)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else {
            delegate?.transport(self, didFail: error ?? NSError(domain: "BLE", code: -3))
            return
        }
        var notifyCandidates: [CBCharacteristic] = []
        for c in chars {
            switch c.uuid {
            case NinebotNUSConstants.writeUUID, NinebotNUSConstants.ninebotWriteUUID:
                writeCharacteristic = c
            case NinebotNUSConstants.notifyUUID, NinebotNUSConstants.ninebotNotifyUUID,
                 NinebotNUSConstants.ninebotNotifyLegacyUUID:
                notifyCandidates.append(c)
            default: break
            }
        }
        // b131：优先订阅 6e400004（定制档位的真 notify），其次 Nordic UART 6e400003，
        // 最后才用定制档位的 0x400003（它在部分固件上是 secondary write，订阅会失败）。
        if let pick = notifyCandidates.first(where: { $0.uuid == NinebotNUSConstants.ninebotNotifyUUID })
            ?? notifyCandidates.first(where: { $0.uuid == NinebotNUSConstants.notifyUUID })
            ?? notifyCandidates.first(where: { $0.uuid == NinebotNUSConstants.ninebotNotifyLegacyUUID })
            ?? notifyCandidates.first {
            notifyCharacteristic = pick
            peripheral.setNotifyValue(true, for: pick)
        }
        if isReady {
            rememberedPeripheralIdentifier = peripheral.identifier
            // v1.2.0：新连接特征就绪 → 清掉上一会话残留 TX + 启动定时兜底 flush
            clearPendingWrites(reason: "GATT 就绪")
            startFlushTimer()
            startRssiTimer()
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

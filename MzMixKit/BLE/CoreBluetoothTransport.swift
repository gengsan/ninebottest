import Foundation
import CoreBluetooth

/// 传输层回调。对齐 IPA 的 `CoreBluetoothTransport` 职责边界：
/// 只负责 GATT 连接 / 服务发现 / 订阅 / 收发字节，不懂九号协议。
protocol BLETransportDelegate: AnyObject {
    func transport(_ transport: CoreBluetoothTransport, didChangeState state: NinebotBLEConnectionState)
    func transport(_ transport: CoreBluetoothTransport, didReceiveData data: Data)
    func transport(_ transport: CoreBluetoothTransport, didFail error: Error)
}

final class CoreBluetoothTransport: NSObject {
    weak var delegate: BLETransportDelegate?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var targetName: String?
    private var connectTimeoutTimer: Timer?

    /// 复用系统已连接设备（iOS 13+）。对齐 v1.3.4「免广播复用已连蓝牙」。
    private var rememberedPeripheralIdentifier: UUID?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var isReady: Bool {
        writeCharacteristic != nil && notifyCharacteristic != nil
    }

    func connect(name: String? = nil) {
        targetName = name
        delegate?.transport(self, didChangeState: .scanning)
        if central.state != .poweredOn { return }  // delegate 回调里会重试
        startScan()
    }

    func disconnect() {
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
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
        central.scanForPeripherals(withServices: Services, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        connectTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.central.stopScan()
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
        peripheral = p
        p.delegate = self
        delegate?.transport(self, didChangeState: .connecting)
        central.connect(p, options: nil)
    }
}

extension CoreBluetoothTransport: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if peripheral == nil { startScan() }
        case .unauthorized, .unsupported, .poweredOff:
            delegate?.transport(self, didFail: NSError(domain: "BLE", code: central.state.rawValue,
                                                        userInfo: [NSLocalizedDescriptionKey: "蓝牙不可用"]))
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard nameMatches(peripheral.name) else { return }
        connect(to: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        delegate?.transport(self, didChangeState: .discovering)
        peripheral.discoverServices([NinebotNUSConstants.serviceUUID])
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

import Foundation
import CoreBluetooth

/// Nordic UART Service UUID —— 九号车机的 BLE 透传通道。
enum NinebotNUSConstants {
    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let writeUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let notifyUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    /// 九号帧魔术头
    static let frameHeader: [UInt8] = [0x5A, 0xA5]
    static let v3HeaderTail: [UInt8] = [0x60, 0x06]

    static let mtuDefault = 20
}

/// BLE 连接状态，对齐 IPA 的 `NinebotBLEConnectionState`。
enum NinebotBLEConnectionState: String {
    case idle
    case scanning
    case connecting
    case discovering
    case handshaking
    case ready
    case disconnected
    case failed
}

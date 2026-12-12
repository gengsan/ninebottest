import Foundation
import CoreBluetooth

/// Nordic UART Service UUID —— 九号车机的 BLE 透传通道。
enum NinebotNUSConstants {
    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let writeUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let notifyUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    /// b131：九号定制档位（"Hospitality"）——服务 UUID 后缀 006e-696e65626f74（ASCII \x00ninebot）。
    /// 老车型（含机械式二代）可能只暴露这个档位而不暴露 Nordic UART 兼容档位。
    static let ninebotServiceUUID = CBUUID(string: "6e400001-0000-0000-006e-696e65626f74")
    static let ninebotWriteUUID = CBUUID(string: "6e400002-0000-0000-006e-696e65626f74")
    /// 通知特征是 6e400004——0x0003 在该档位是 secondary write（RCTP），不是 notify。
    /// 原实现只认 Nordic UART 的 6e400003，遇到定制档位的车机会「连上但零 RX」。
    static let ninebotNotifyUUID = CBUUID(string: "6e400004-0000-0000-006e-696e65626f74")
    static let ninebotNotifyLegacyUUID = CBUUID(string: "6e400003-0000-0000-006e-696e65626f74")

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

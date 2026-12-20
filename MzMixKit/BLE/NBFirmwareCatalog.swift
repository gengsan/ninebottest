import Foundation
import CryptoKit
import CommonCrypto

/// NB 固件目录 / 车型目录 / BFG 档位数据 + IAP 工具
/// 移植自 MzMixKitWeb/nbprotocol.js（FIRMWARE_CATALOG / MODEL_ENTRIES）
/// 与 nbdebug.js（BFG_CORE_AH / BFG_VOLTAGES / iapCrc / md5Bytes）
/// v1.4.6：对齐网页端「固件型号 / 车型目录 / BFG 容量档位 / 操作列表」。

// MARK: - 固件目录

struct NBFirmwareMeta {
    let name: String
    let sha256: String
    let size: Int
    let label: String
    let board: String   // "DIS" / "TFT"
}

enum NBFirmwareCatalog {
    /// 固件下载基址（在线按需下载 + IPA 内置兜底；现 15 个）
    static let baseURL = "https://wbapp-k1gn38ysjq7qzqdpcsxy1b.app.workbuddy.host/fw/"
    static let shareCode = "BOOXESOP6L"

    static let profiles = ["MZMIX2024", "未测试固件", "MZ3 30", "Mmax2 110P", "MZ MIX 25"]

    /// 新增两款来自 NinebotDebug v2.9.0 公开资产（作者 老杨不喝汤 / NinebotDebug），
    /// SHA-256 已与官方 assets/README.md 逐字节核对；功率面板 v17 官方标注未经实车验证。
    static let items: [NBFirmwareMeta] = [
        .init(name: "DIS_WMDLB25FKA0960_v601_blueEncrypt.bin", sha256: "7b1fe3e991e46bd17ae0f5bfd817efcaa00b94a4c895b58752c1e3742321e6f5", size: 385024, label: "DIS 原厂 v601", board: "DIS"),
        .init(name: "DIS_WMDLB25FKA0960_v601_speed.bin", sha256: "896707acff852ba2c8902ad6c9b424690130e72b3b2f5094ea0f0b3939b99973", size: 385024, label: "DIS 速度解锁固件", board: "DIS"),
        .init(name: "DIS_WMDLB25FKA0960_v601_time_voltage_v1_blueEncrypt.bin", sha256: "406b2d3bc67ca73159d2308975d3db827d80671427859fbf133c3147034d803a", size: 385024, label: "DIS 原厂 + 时间电压 V1 (0xB1)", board: "DIS"),
        .init(name: "DIS_WMDLB25FKA0960_v601_time_voltage_v2_index33_blueEncrypt.bin", sha256: "9374be930b5c176270a3c2e0001a9fbfe8b1ac5095c890a1db170822beaf23e5", size: 385024, label: "DIS 原厂 + 时间电压 V2 (0x33)", board: "DIS"),
        .init(name: "DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v1_blueEncrypt.bin", sha256: "aa3f4c55aab061a9b5f76fc685369572c4e5a19d352325501c93997c66763260", size: 385024, label: "DIS 显示解锁 + 时间电压 V1 (0xB1)", board: "DIS"),
        .init(name: "DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v2_index33_blueEncrypt.bin", sha256: "eefcb3c7a4a13f295e041a79b0ff09ac0cc434e37a0f8db7102446c5ae1c74dc", size: 385024, label: "DIS 显示解锁 + 时间电压 V2 (0x33)", board: "DIS"),
        .init(name: "DIS_v601_v4_Lighting_BLE_v14_Settings_blueEncrypt.bin", sha256: "17aa57aea3f6c1460d5287d249ea969ec3fc9bc8e2cbdb861e5659959077669a", size: 392968, label: "DIS 灯效 v14 + 设置（旧版 · 不支持车辆设置菜单）", board: "DIS"),
        // b88：NinebotDebug v2.9.1 配套换代固件——v19.4 面板必须配 v14 R4 灯效才能与车辆设置菜单通讯
        .init(name: "DIS_v601_v4_Lighting_BLE_v14_Settings_TFT_R4_blueEncrypt.bin", sha256: "77c36de59ecd2dcea6e660bf70fddbd4611982922536879fa5ba96feeff4fd5c", size: 392968, label: "DIS 灯效 v14 R4 + 设置（配套 v19.4 · 支持车辆设置菜单）", board: "DIS"),
        .init(name: "MZ3_30_original.bin", sha256: "05ce8df3d7e987291254e627da1e5dcac31f27fdbb03bb125ce5d23c099cd1ac", size: 418104, label: "MZ3 30 v2.37.8412 原厂", board: "DIS"),
        .init(name: "MZ3_30_speed.bin", sha256: "120cae28f60ea52fcf0f595800867916f84127822aebfc741eb09438649a6d24", size: 418104, label: "MZ3 30 v2.37.8412 解速（第三方）", board: "DIS"),
        .init(name: "MMAX2_110P_stock.bin", sha256: "412b037f2ddc043316cfb90625535be7cca685c630ff4b65d0d29f38c536d28c", size: 431312, label: "Mmax2 110P v6.4.1 原厂", board: "DIS"),
        .init(name: "MMAX2_110P_speed.bin", sha256: "0e463517e5e06d547525681e459807b21bc81496dd5c38d7d322e5e330a82641", size: 431312, label: "Mmax2 110P v6.4.1 解速（第三方）", board: "DIS"),
        .init(name: "MZMIX25_stock.bin", sha256: "10c06f9fb2fafeeefa9d6b5b5f2a23a571afa5b0392d961de9343c7299b835fe", size: 412736, label: "MZ MIX 25 v3.1.5 原厂", board: "DIS"),
        .init(name: "MZMIX25_speed.bin", sha256: "c0023c8fbddc0ad9cc258203511becc8228633adf437f8a322c0b1369bc519bc", size: 412736, label: "MZ MIX 25 v3.1.5 解速（第三方）", board: "DIS"),
        .init(name: "TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin", sha256: "6610f143cc2c11b0ede7815db923e775f0751aea42653995b7eb063c02583bfa", size: 1791280, label: "TFT 彩屏 v341 原厂", board: "TFT"),
        .init(name: "TFT_Z019CYX25E8C8297_v341_power_panel_v17_blueEncrypt.bin", sha256: "5d0d1864988425474c3e712601915f7e7b07e0c43cdfce8267c58a31862a8310", size: 1796400, label: "TFT 电压/电流/功率面板 v17（旧版 · 未实车验证）", board: "TFT"),
        // b88：v19.4 实用菜单面板，官方要求与 DIS v14 R4 配套刷写；实车通讯仍未验证
        .init(name: "TFT_Z019CYX25E8C8297_v341_practical_v19_4_blueEncrypt.bin", sha256: "f18b363b4e31bec5e6acc3a830b90d7d8941900da47ac7914f30b1b695bedd76", size: 1812784, label: "TFT 实用菜单 v19.4（配套 v14 R4 · 实车通讯未验证）", board: "TFT"),
    ]

    static func find(_ name: String) -> NBFirmwareMeta? { items.first { $0.name == name } }

    /// 固件是否已随 IPA 内置（fw/ 资源目录）
    static func isEmbedded(_ name: String) -> Bool {
        Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "fw") != nil
    }

    static func identify(sha256: String) -> NBFirmwareMeta? {
        let s = sha256.lowercased()
        return items.first { $0.sha256 == s }
    }

    static func downloadURL(_ name: String) -> URL? {
        var c = URLComponents(string: baseURL + name)
        c?.queryItems = [URLQueryItem(name: "sharecode", value: shareCode)]
        return c?.url
    }

    /// 方案关联的固件资源（对齐 profileAssets）
    struct Assets {
        var stock: String?
        var speed: String?
        var voltageStock: String?
        var voltageUnlock: String?
        var tft: String?
        var lighting: String?
        var powerPanel: String?
        var hasTft: Bool = false
    }

    static func assets(for profile: String) -> Assets {
        switch profile {
        case "MZMIX2024":
            return Assets(
                stock: "DIS_WMDLB25FKA0960_v601_blueEncrypt.bin",
                speed: "DIS_WMDLB25FKA0960_v601_speed.bin",
                voltageStock: "DIS_WMDLB25FKA0960_v601_time_voltage_v1_blueEncrypt.bin",
                voltageUnlock: "DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v1_blueEncrypt.bin",
                tft: "TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin",
                lighting: "DIS_v601_v4_Lighting_BLE_v14_Settings_TFT_R4_blueEncrypt.bin",
                powerPanel: "TFT_Z019CYX25E8C8297_v341_practical_v19_4_blueEncrypt.bin", hasTft: true)
        case "未测试固件":
            return Assets(
                stock: "DIS_WMDLB25FKA0960_v601_time_voltage_v2_index33_blueEncrypt.bin",
                speed: "DIS_WMDLB25FKA0960_v601_speed.bin",
                voltageStock: "DIS_WMDLB25FKA0960_v601_time_voltage_v2_index33_blueEncrypt.bin",
                voltageUnlock: "DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v2_index33_blueEncrypt.bin",
                tft: "TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin",
                lighting: "DIS_v601_v4_Lighting_BLE_v14_Settings_TFT_R4_blueEncrypt.bin",
                powerPanel: "TFT_Z019CYX25E8C8297_v341_practical_v19_4_blueEncrypt.bin", hasTft: true)
        case "MZ3 30":
            return Assets(stock: "MZ3_30_original.bin", speed: "MZ3_30_speed.bin")
        case "Mmax2 110P":
            return Assets(stock: "MMAX2_110P_stock.bin", speed: "MMAX2_110P_speed.bin")
        case "MZ MIX 25":
            return Assets(stock: "MZMIX25_stock.bin", speed: "MZMIX25_speed.bin")
        default:
            return Assets()
        }
    }
}

// MARK: - 车型目录

enum NBModelCatalog {
    /// SN 前四位 → 车型（来自 VehicleModelCatalog.java）
    static let entries: [(code: String, name: String)] = [
        ("2PDE", "MzMIX 2025"), ("2PDA", "MzMAX 2025"), ("0WDA", "MzMIX 2024"),
        ("2PDD", "Mz110"), ("2VDA", "MMAX110 Mk2"), ("2PDA", "MMAX2 110P"),
        ("1RDA", "MMAX2 110P"), ("1RDF", "MMAX2 110P EVA"), ("N4DE", "Dz110P"),
        ("N4DI", "Dz110P Mk2"), ("1PDB", "Kz110"), ("0KDK", "F2z110 MAX"),
        ("0MDA", "Cz90"), ("26DA", "Fz1 60"), ("36DC", "Fz3 30"), ("36DB", "Fz3 110"),
        ("3QDB", "Fz5 110"), ("4LDA", "Mz3 30"), ("4LDB", "Mz3 30闪骑"), ("2HDC", "N3 70c"),
    ]

    static func modelNames(for serial: String) -> [String] {
        let s = serial.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard s.count >= 4 else { return [] }
        let code = String(s.prefix(4))
        var names: [String] = []
        for e in entries where e.code == code {
            if !names.contains(e.name) { names.append(e.name) }
        }
        return names
    }

    static func autoProfile(for serial: String) -> String? {
        let s = serial.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let code = String(s.prefix(4))
        switch code {
        case "0WDA": return "未测试固件"
        case "4LDA", "4LDB": return "MZ3 30"
        case "2PDE": return "MZ MIX 25"
        case "1RDA", "1RDF": return "Mmax2 110P"
        default: return nil
        }
    }
}

// MARK: - BFG 容量档位

enum NBBfg {
    /// 容量档 index 0..15 → Ah（对齐 BFG_CORE_AH）
    static let coreAh: [Double] = [20, 10.5, 18, 36, 10.5, 26, 14, 38, 13, 22, 39, 45, 46, 55, 52, 18]
    /// 电压档 code → 标签
    static func voltageLabel(_ code: Int) -> String {
        switch code {
        case 0: return "72V"
        case 1: return "60V"
        case 2: return "48V"
        default: return "未知(\(code))"
        }
    }

    /// Profile 解码：低 4 位电压档，高 4 位容量档
    static func expectedAh(profile: Int) -> Double {
        let v = profile & 0xFF
        let voltageCode = v & 0x0F
        let index = (v >> 4) & 0x0F
        if voltageCode > 2 { return -1 }
        if index == 5 && voltageCode == 2 { return 24.5 }
        return coreAh[index]
    }

    static func voltageLabel(profile: Int) -> String { voltageLabel(profile & 0x0F) }

    static func makeProfile(capacityIndex: Int, voltageCode: Int) -> Int {
        ((capacityIndex & 0x0F) << 4 | (voltageCode & 0x0F)) & 0xFF
    }
}

// MARK: - IAP 工具

enum NBIAP {
    static let protocol2BtId: UInt8 = 0x3E
    static let disBoard: UInt8 = 0x01
    static let tftBoard: UInt8 = 0x23
    static let cmdBegin: UInt8 = 7
    static let cmdWrite: UInt8 = 8
    static let cmdCrc: UInt8 = 9
    static let cmdReset: UInt8 = 10

    /// IAP CRC：sum 所有字节取反（对齐 iapCrc）
    static func crc(_ data: [UInt8]) -> UInt32 {
        var sum: UInt32 = 0
        for b in data { sum += UInt32(b & 0xFF) }
        return ~sum
    }

    /// MD5（TFT OTA BEGIN 载荷），走 CommonCrypto
    static func md5(_ data: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        var input = data
        _ = input.withUnsafeMutableBytes { raw in
            CC_MD5(raw.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest
    }

    static func isIapAckCommand(_ c: UInt8) -> Bool { c >= cmdBegin && c <= 11 }

    static func readU16LE(_ d: [UInt8], _ o: Int) -> Int {
        guard d.count >= o + 2 else { return 0 }
        return Int(d[o]) | (Int(d[o + 1]) << 8)
    }

    static func readIntLE(_ d: [UInt8], _ o: Int) -> Int {
        guard d.count >= o + 4 else { return 0 }
        return Int(d[o]) | (Int(d[o + 1]) << 8) | (Int(d[o + 2]) << 16) | (Int(d[o + 3]) << 24)
    }
}

// MARK: - SHA256 工具

enum NBHash {
    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

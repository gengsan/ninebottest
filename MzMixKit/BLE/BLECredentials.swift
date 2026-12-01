import Foundation

/// 车辆 BLE 凭证。对齐 IPA 的 `NinebotBLECredentials`（50 个方法）。
///
/// 安全约定：这些字段只存在 Keychain 中，绝不写日志、不进导出包。
struct NinebotBLECredentials: Codable, Equatable {
    /// 车机 GATT 名，例：0WDAB2416J4314
    var deviceName: String
    /// 从九号 App 导出的账户密文输入（appEnc 原文或解析后的 payload）
    var appEncInput: String
    /// 车辆序列号，参与 0x60 0x65 认证
    var serialNumber: String
    /// 车机公钥 / 蓝牙密码（若已拥有）
    var scooterKey: String?
    /// 自动发现命中的原始 AES-128 key（32 位 hex）。默认密钥路径不走 SN+appEnc 派生，
    /// 故单独保存；下次连接 V3SessionCipher 优先用它，实现"下次直接复用"。
    var rawAESKeyHex: String? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.deviceName == rhs.deviceName &&
        lhs.serialNumber == rhs.serialNumber &&
        lhs.appEncInput == rhs.appEncInput
    }

    /// 仅用于 UI 展示的脱敏摘要，不含任何密钥或密文片段。
    var redactedSummary: String {
        "设备 \(deviceName.prefix(4))… · SN \(String(serialNumber.prefix(4)))…"
    }

    /// v1.1.6 诊断指纹：只含长度 + 32 位 FNV-1a 哈希前 8 hex，
    /// 用于确认"填入的凭证是否就是上次那份 / 是否填错"，不泄露任何明文片段。
    var fingerprint: String {
        func h(_ s: String) -> String {
            var value: UInt32 = 2166136261
            for b in s.utf8 {
                value ^= UInt32(b)
                value = value &* 16777619
            }
            return String(format: "%08X", value)
        }
        let raw = rawAESKeyHex.map { "rawKey:\($0.count)B/#\(h($0))" }
        return "SN \(serialNumber.count)B/#\(h(serialNumber)) · appEnc \(appEncInput.count)B/#\(h(appEncInput))"
            + (raw.map { " · \($0)" } ?? "")
    }
}

/// Keychain 封装。对齐 IPA 的 `KeychainCredentialStore`。
enum KeychainCredentialStore {
    private static let service = "com.gs.mzmixkit.ble"
    private static let account = "vehicle"

    static func load() -> NinebotBLECredentials? {
        guard let data = query(kSecMatchLimit: kSecMatchLimitOne) else { return nil }
        return try? JSONDecoder().decode(NinebotBLECredentials.self, from: data)
    }

    static func save(_ credentials: NinebotBLECredentials) {
        guard let data = try? JSONEncoder().encode(credentials) else { return }
        delete()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func query(kSecMatchLimit matchLimit: CFString) -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: matchLimit,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }
}

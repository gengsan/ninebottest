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

    /// v1.1.7：凭证是否真正可用。
    /// 实车教训：曾存过一条 SN/appEnc 都为空的记录（指纹 #811C9DC5 = 空串哈希），
    /// 但 App 只看「记录存在」就当有凭证，拿空 key 跑完 A~E 全部候选、车机零应答。
    /// 只有两种有效形态：SN+appEnc 均非空，或自动发现命中的合法 32 位 hex 原始 key。
    var isValid: Bool {
        if let raw = rawAESKeyHex, raw.count == 32,
           raw.unicodeScalars.allSatisfy({ c in
               (c.value >= 48 && c.value <= 57) ||   // 0-9
               (c.value >= 65 && c.value <= 70) ||   // A-F
               (c.value >= 97 && c.value <= 102)     // a-f
           }) {
            return true
        }
        return !serialNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !appEncInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
enum KeychainCredentialStore {    private static let service = "com.gs.mzmixkit.ble"
    private static let account = "vehicle"

    static func load() -> NinebotBLECredentials? {
        guard let data = query(kSecMatchLimit: kSecMatchLimitOne) else { return nil }
        return try? JSONDecoder().decode(NinebotBLECredentials.self, from: data)
    }

    /// v1.1.7：只返回真正可用的凭证。空 SN/appEnc 的历史坏记录视为无凭证，
    /// 避免握手拿空 key 白跑 A~E、跳过自动发现。
    static func loadValid() -> NinebotBLECredentials? {
        guard let creds = load(), creds.isValid else { return nil }
        return creds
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

/// NB Encryption2 配对密钥（16B password16）独立 Keychain 存储（v1.3.1）。
/// 与老协议凭证（account=vehicle）分账户存放，互不影响。
/// 来源三路：① IPA 临时配对成功；② 网页版配对密钥导入（32 位 hex，免按键登录）；③ 历史 UserDefaults 迁移。
enum NBKeyStore {
    private static let service = "com.gs.mzmixkit.ble"
    private static let account = "nbkey16"

    static func load() -> [UInt8]? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 16 else { return nil }
        return [UInt8](data)
    }

    static func loadHex() -> String? { load().map { nbHex($0) } }

    static func save(_ key16: [UInt8]) {
        guard key16.count == 16 else { return }
        delete()
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(key16),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
    }
}

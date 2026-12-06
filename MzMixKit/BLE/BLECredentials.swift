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

/// NB Encryption2 配对密钥（16B password16）Keychain 存储。
/// b84 多车机密钥库：单账户（nbkeys_v1）存 JSON 数组，每条 = 一台车机的配对密钥
/// （SN / 蓝牙广播 GATT 名 / 密钥 hex / 时间）。连接后按蓝牙信号自动匹配：
/// 身份 SN 优先、广播 GATT 名兜底，命中即自动登录——多台车密钥共存互不覆盖。
/// 来源四路：① IPA 临时配对成功；② 网页版配对密钥导入；③ 旧单密钥账户（nbkey16）迁移；④ 历史 UserDefaults 迁移。
struct NBKeyEntry: Codable, Equatable {
    /// 车辆序列号（身份读取后回填；迁移/手动导入时可为空）
    var sn: String
    /// 蓝牙广播 GATT 名，例：0WDAB2416J4314
    var deviceName: String
    /// 32 位大写 hex
    var keyHex: String
    /// 入库时间（epoch ms）
    var addedAt: Double
    /// 最近一次成功使用时间（epoch ms）
    var lastUsedAt: Double?
}

enum NBKeyStore {
    private static let service = "com.gs.mzmixkit.ble"
    private static let legacyAccount = "nbkey16"   // v1.3.1 单密钥账户（只读迁移源）
    private static let account = "nbkeys_v1"       // b84 多密钥库账户

    // MARK: 密钥库主体

    static func entries() -> [NBKeyEntry] {
        migrateLegacy()
        var item: CFTypeRef?
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let list = try? JSONDecoder().decode([NBKeyEntry].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [NBKeyEntry]) {
        deleteVault()
        guard let data = try? JSONEncoder().encode(list) else { return }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(q as CFDictionary, nil)
    }

    /// 配对/登录/导入成功后入库：按密钥或 SN（无 SN 时按 GATT 名）去重，回填 SN 与最近使用时间。
    @discardableResult
    static func upsert(sn: String, deviceName: String, keyHex: String) -> Bool {
        let k = keyHex.uppercased()
        guard k.count == 32, (k.unicodeScalars.allSatisfy { c in
            (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 70) // 0-9 A-F
        }) else { return false }
        var list = entries()
        let now = Date().timeIntervalSince1970 * 1000
        let idx = list.firstIndex {
            $0.keyHex == k
                || (!sn.isEmpty && $0.sn == sn)
                || (sn.isEmpty && !deviceName.isEmpty && $0.deviceName == deviceName)
        }
        if let i = idx {
            list[i].keyHex = k
            if !sn.isEmpty { list[i].sn = sn }
            if !deviceName.isEmpty { list[i].deviceName = deviceName }
            list[i].lastUsedAt = now
        } else {
            list.insert(NBKeyEntry(sn: sn, deviceName: deviceName, keyHex: k,
                                   addedAt: now, lastUsedAt: now), at: 0)
        }
        save(list)
        return true
    }

    /// 按蓝牙信号匹配：身份 SN 精确命中优先，其次 GATT 名；都未命中返回 nil。
    static func find(sn: String, deviceName: String) -> NBKeyEntry? {
        let list = entries()
        if !sn.isEmpty, let a = list.first(where: { $0.sn == sn }) { return a }
        if !deviceName.isEmpty, let b = list.first(where: { $0.deviceName == deviceName }) { return b }
        return nil
    }

    static func remove(keyHex: String) {
        save(entries().filter { $0.keyHex != keyHex.uppercased() })
    }

    static func removeAll() {
        deleteVault()
        let legacyQ: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: legacyAccount,
        ]
        SecItemDelete(legacyQ as CFDictionary)
        UserDefaults.standard.removeObject(forKey: "mzmix.nb.key16")
    }

    // MARK: 兼容旧单密钥语义（load/loadHex/save 保留，供未逐点改造的调用方）

    /// 匹配优先：SN/GATT 名命中 → 唯一条目 → 最近使用的一条。
    static func loadHex(matching sn: String? = nil, name: String? = nil) -> String? {
        if let s = sn, !s.isEmpty, let e = find(sn: s, deviceName: name ?? "") { return e.keyHex }
        let list = entries()
        if list.isEmpty { return nil }
        if list.count == 1 { return list[0].keyHex }
        return list.max { ($0.lastUsedAt ?? 0) < ($1.lastUsedAt ?? 0) }?.keyHex
    }

    static func load() -> [UInt8]? {
        guard let hex = loadHex() else { return nil }
        return nbHexDecode(hex)
    }

    /// 旧签名：无 SN/GATT 名上下文时入库（SN 等身份信息由调用方后续 upsert 回填）。
    static func save(_ key16: [UInt8]) {
        guard key16.count == 16 else { return }
        upsert(sn: "", deviceName: "", keyHex: nbHex(key16))
    }

    // MARK: 迁移（幂等：迁移完即删除旧源）

    private static func migrateLegacy() {
        // ① 旧 Keychain 单密钥账户（raw 16B）
        let legacyQ: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: legacyAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(legacyQ as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data, data.count == 16 {
            let hex = nbHex([UInt8](data))
            if entriesVaultRaw().first(where: { $0.keyHex == hex }) == nil {
                var list = entriesVaultRaw()
                list.insert(NBKeyEntry(sn: "", deviceName: "", keyHex: hex,
                                       addedAt: Date().timeIntervalSince1970 * 1000,
                                       lastUsedAt: nil), at: 0)
                save(list)
            }
            SecItemDelete(legacyQ as CFDictionary)
        }
        // ② 历史 UserDefaults 密钥
        if let u = UserDefaults.standard.string(forKey: "mzmix.nb.key16"), u.count == 32 {
            UserDefaults.standard.removeObject(forKey: "mzmix.nb.key16")
            if entriesVaultRaw().first(where: { $0.keyHex == u.uppercased() }) == nil {
                var list = entriesVaultRaw()
                list.insert(NBKeyEntry(sn: "", deviceName: "", keyHex: u.uppercased(),
                                       addedAt: Date().timeIntervalSince1970 * 1000,
                                       lastUsedAt: nil), at: 0)
                save(list)
            }
        }
    }

    /// 不触发迁移的原始读取（迁移流程内部用，防递归）
    private static func entriesVaultRaw() -> [NBKeyEntry] {
        var item: CFTypeRef?
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let list = try? JSONDecoder().decode([NBKeyEntry].self, from: data) else { return [] }
        return list
    }

    private static func deleteVault() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
    }
}

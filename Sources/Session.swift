import Foundation
import Security

// 登录状态持久化:关键 cookie 存 Keychain（ThisDeviceOnly，不进
// UserDefaults plist/设备备份，提取备份无法冒充登录），下次启动
// 恢复为长期有效。服务端有效期仍由网易云决定，本地 10 年仅防
// cookie 被清，保留以免改变登录时长。
extension NeteaseAPI {
    private static let keepNames = ["MUSIC_U", "__csrf", "NMTID"]
    /// 旧版明文存储 key，仅用于迁移读取与清理，不再写入。
    private static let legacyStoreKey = "netease_session_cookies"
    /// 首装标记（UserDefaults，卸载即消失）：无旧条目、无标记却有
    /// Keychain 条目，说明是卸载重装残留，须清除而非恢复旧账号。
    private static let installedMarkerKey = "bobo_session_keychain_installed_v1"
    private static let keychainService = "bobo-music.netease-session"
    private static let keychainAccount = "netease-cookies"

    func persistSession() {
        let cookies = HTTPCookieStorage.shared.cookies(for: URL(string: "https://music.163.com")!) ?? []
        var dict: [String: String] = [:]
        for c in cookies where Self.keepNames.contains(c.name) && !c.value.isEmpty {
            dict[c.name] = c.value
        }
        guard dict["MUSIC_U"] != nil else { return }
        // 写 Keychain 失败不回退明文 UserDefaults；本次登录靠内存
        // cookie 维持，下次扫码/持久化再重试。
        guard Self.writeKeychain(dict) else { return }
        UserDefaults.standard.removeObject(forKey: Self.legacyStoreKey)
        UserDefaults.standard.set(true, forKey: Self.installedMarkerKey)
    }

    static func restoreSession() {
        let defaults = UserDefaults.standard
        let legacy = defaults.dictionary(forKey: legacyStoreKey) as? [String: String]
        let hasMarker = defaults.bool(forKey: installedMarkerKey)

        if let stored = readKeychain(), stored["MUSIC_U"] != nil {
            if legacy == nil, !hasMarker {
                // 卸载重装残留：清掉旧账号凭证，按未登录启动。
                deleteKeychain()
                defaults.set(true, forKey: installedMarkerKey)
                return
            }
            defaults.removeObject(forKey: legacyStoreKey)
            defaults.set(true, forKey: installedMarkerKey)
            seedCookies(stored)
            return
        }

        if let legacy, legacy["MUSIC_U"] != nil {
            // 旧版明文迁移：写入 Keychain 成功才删旧条目，失败保留
            // 待下次启动重试，避免误登出；本次照常恢复登录。
            if writeKeychain(legacy) {
                defaults.removeObject(forKey: legacyStoreKey)
                defaults.set(true, forKey: installedMarkerKey)
            }
            seedCookies(legacy)
            return
        }

        // 全新安装/已登出：立首装标记，后续 Keychain 条目视为本机登录。
        defaults.set(true, forKey: installedMarkerKey)
    }

    /// 退出登录时同步删除 Keychain 凭证与旧明文条目。
    /// 首装标记一并删除：万一 Keychain 删除失败，下次启动会按
    /// 卸载残留口径清掉，不会把已登出账号恢复回来。
    static func clearSession() {
        deleteKeychain()
        UserDefaults.standard.removeObject(forKey: legacyStoreKey)
        UserDefaults.standard.removeObject(forKey: installedMarkerKey)
    }

    private static func seedCookies(_ dict: [String: String]) {
        let expires = Date().addingTimeInterval(60 * 60 * 24 * 365 * 10)
        for (name, value) in dict where keepNames.contains(name) {
            if let c = HTTPCookie(properties: [
                .domain:  ".music.163.com",
                .path:    "/",
                .name:    name,
                .value:   value,
                .expires: expires,
                .secure:  "TRUE"
            ]) { HTTPCookieStorage.shared.setCookie(c) }
        }
    }

    // MARK: - Keychain（generic password，AfterFirstUnlockThisDeviceOnly）

    private static var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
    }

    private static func writeKeychain(_ dict: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(dict) else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(keychainQuery as CFDictionary,
                                   attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var addQuery = keychainQuery
        for (key, value) in attributes { addQuery[key] = value }
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    private static func readKeychain() -> [String: String]? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }

    private static func deleteKeychain() {
        SecItemDelete(keychainQuery as CFDictionary)
    }
}

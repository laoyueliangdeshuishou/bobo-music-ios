import Foundation
import Security

// 登录状态持久化:关键 cookie 存 Keychain（ThisDeviceOnly，不进
// UserDefaults plist/设备备份，提取备份无法冒充登录），下次启动
// 恢复为长期有效。服务端有效期仍由网易云决定，本地 10 年仅防
// cookie 被清，保留以免改变登录时长。
extension NeteaseAPI {
    /// 域名后缀精确匹配：163.com 本身或其子域（带/不带前导点）。
    /// contains 会误认 evil163.com / 163.com.evil.com。
    static func isNeteaseDomain(_ domain: String) -> Bool {
        var d = domain.lowercased()
        if d.hasPrefix(".") { d.removeFirst() }
        return d == "163.com" || d.hasSuffix(".163.com")
    }

    /// 同名 cookie 确定性择优：域名越具体越优先，其次 path=/、
    /// Secure、过期越晚（服务端轮换胜过本地种子）；过期剔除。
    static func bestNeteaseCookies() -> [String: HTTPCookie] {
        func rank(_ c: HTTPCookie) -> (Int, Int, Int, TimeInterval, String) {
            var d = c.domain.lowercased()
            if d.hasPrefix(".") { d.removeFirst() }
            let specificity = d == "music.163.com" ? 3
                : d.hasSuffix(".music.163.com") ? 2
                : d == "163.com" ? 0 : 1
            return (specificity, c.path == "/" ? 1 : 0,
                    c.isSecure ? 1 : 0,
                    c.expiresDate?.timeIntervalSince1970 ?? 0, c.value)
        }
        var best: [String: HTTPCookie] = [:]
        for c in HTTPCookieStorage.shared.cookies ?? []
        where isNeteaseDomain(c.domain) && !c.value.isEmpty
            && (c.expiresDate.map { $0 > Date() } ?? true) {
            if let cur = best[c.name], rank(cur) >= rank(c) { continue }
            best[c.name] = c
        }
        return best
    }

    private static let keepNames = ["MUSIC_U", "__csrf", "NMTID"]
    /// 旧版明文存储 key，仅用于迁移读取与清理，不再写入。
    private static let legacyStoreKey = "netease_session_cookies"
    /// 首装标记（UserDefaults，卸载即消失）：无旧条目、无标记却有
    /// Keychain 条目，说明是卸载重装残留，须清除而非恢复旧账号。
    private static let installedMarkerKey = "bobo_session_keychain_installed_v1"
    private static let keychainService = "bobo-music.netease-session"
    private static let keychainAccount = "netease-cookies"

    /// 返回是否已把凭证存进 Keychain。false 时本次会话靠内存
    /// cookie 维持登录,调用方应明确提示下次打开可能需重新登录,
    /// 不能静默当作已保存。
    @discardableResult
    func persistSession() -> Bool {
        // 扫全部 cookie:cookies(for:) 按 URL 精确匹配会漏掉
        // .163.com 等形态下发的 MUSIC_U,导致存不下凭证。
        let best = Self.bestNeteaseCookies()
        let dict = Dictionary(uniqueKeysWithValues:
            Self.keepNames.compactMap { name in
                best[name].map { (name, $0.value) }
            })
        // 已确认登录就先立首装标记:之后 Keychain 里出现条目不会
        // 被 restoreSession 误判为卸载重装残留而删掉。
        UserDefaults.standard.set(true, forKey: Self.installedMarkerKey)
        guard dict["MUSIC_U"] != nil else { return false }
        // 写 Keychain 失败不回退明文 UserDefaults(既有安全取舍)。
        guard Self.writeKeychain(dict) else {
            AppLog.session.error("keychain write failed, session not persisted")
            return false
        }
        UserDefaults.standard.removeObject(forKey: Self.legacyStoreKey)
        // 服务端下发的持久凭证 cookie 降级为会话版：真凭证只留
        // Keychain（ThisDeviceOnly），cookie jar 不再长期落盘。
        let storage = HTTPCookieStorage.shared
        for c in storage.cookies ?? []
        where Self.keepNames.contains(c.name) && Self.isNeteaseDomain(c.domain) {
            storage.deleteCookie(c)
        }
        Self.seedCookies(dict)
        return true
    }

    static func restoreSession() {
        let defaults = UserDefaults.standard
        let legacy = defaults.dictionary(forKey: legacyStoreKey) as? [String: String]
        let hasMarker = defaults.bool(forKey: installedMarkerKey)

        if let stored = readKeychain(), stored["MUSIC_U"] != nil {
            // 卸载会同时清掉 UserDefaults 容器:uid 还在说明容器没被
            // 清(覆盖安装/标记丢失),不是卸载残留,不能删刚登录凭证。
            let hasSavedUID = defaults.integer(forKey: "netease_uid") > 0
            if legacy == nil, !hasMarker, !hasSavedUID {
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
        // 会话 cookie（无 expires、不落盘）+ host-only：每次启动
        // 由 restoreSession 从 Keychain 重种，10 年期与全子域
        // 共享都无必要，只扩大凭证暴露面。
        for (name, value) in dict where keepNames.contains(name) {
            if let c = HTTPCookie(properties: [
                .domain:  "music.163.com",
                .path:    "/",
                .name:    name,
                .value:   value,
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
        // 侧载重签后旧条目可能在别的 access group:Update 报非
        // NotFound、Add 报 Duplicate 都会让凭证存不下且静默失败。
        // 统一删掉重加一遍再判成败。
        if status != errSecItemNotFound {
            deleteKeychain()
        }
        var addQuery = keychainQuery
        for (key, value) in attributes { addQuery[key] = value }
        if SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess {
            return true
        }
        deleteKeychain()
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

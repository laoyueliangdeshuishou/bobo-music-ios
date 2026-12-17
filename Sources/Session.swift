import Foundation

// 登录状态持久化:把关键 cookie 存进 UserDefaults,下次启动时恢复为长期有效
extension NeteaseAPI {
    private static let keepNames = ["MUSIC_U", "__csrf", "NMTID"]
    private static let storeKey = "netease_session_cookies"

    func persistSession() {
        let cookies = HTTPCookieStorage.shared.cookies(for: URL(string: "https://music.163.com")!) ?? []
        var dict: [String: String] = [:]
        for c in cookies where Self.keepNames.contains(c.name) && !c.value.isEmpty {
            dict[c.name] = c.value
        }
        guard dict["MUSIC_U"] != nil else { return }
        UserDefaults.standard.set(dict, forKey: Self.storeKey)
    }

    static func restoreSession() {
        guard let dict = UserDefaults.standard.dictionary(forKey: storeKey) as? [String: String],
              dict["MUSIC_U"] != nil else { return }
        let expires = Date().addingTimeInterval(60 * 60 * 24 * 365 * 10)
        for (name, value) in dict {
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
}

import Foundation

extension NeteaseAPI {
    var savedAvatar: String {
        UserDefaults.standard.string(forKey: "netease_avatar") ?? ""
    }

    /// 拉取当前账号头像地址并缓存
    func fetchAvatarURL() async -> String {
        guard let res = try? await post(path: "/nuser/account/get", body: [:]),
              let profile = res["profile"] as? [String: Any],
              let url = profile["avatarUrl"] as? String, !url.isEmpty
        else {
            let saved = savedAvatar
            return saved.hasPrefix("http://") ? "https://" + saved.dropFirst(7) : saved
        }
        let https = url.hasPrefix("http://") ? "https://" + url.dropFirst(7) : url
        UserDefaults.standard.set(https, forKey: "netease_avatar")
        return https
    }
}

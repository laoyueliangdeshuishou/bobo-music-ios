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
        else { return savedAvatar }
        let https = url.replacingOccurrences(of: "http://", with: "https://")
        UserDefaults.standard.set(https, forKey: "netease_avatar")
        return https
    }
}

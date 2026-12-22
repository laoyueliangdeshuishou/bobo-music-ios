import Foundation

/// 服务器下发的远程配置：功能开关、公告、最低版本。
/// 所有字段都可缺省，缺省时按默认值处理，保证旧后端/坏数据不影响 App。
struct RemoteConfig: Codable, Equatable {
    struct Features: Codable, Equatable {
        var borderBeamTrial: Bool?
        var thinkingOrbs: Bool?
        var serverLyrics: Bool?
        var serverCover: Bool?
    }

    var minAppVersion: String?
    var features: Features?
    var announcement: String?

    /// 流光远程开关：服务器没下发时默认开（与本地设置开关取与）。
    var glowEnabledByServer: Bool { features?.borderBeamTrial ?? true }

    static let fallback = RemoteConfig(minAppVersion: nil, features: nil, announcement: nil)
}

/// BOBO-MUSIC 后端（原型运行于 InstaBox，空闲会暂停）。
/// 设计原则：所有请求失败静默，播放永远不依赖后端。
enum BackendService {
    static let baseURL = URL(string: "https://8787-agrjzewqxkuglos75h7emni7o4.instabox.tech")!
    private static let cacheKey = "bobo_remote_config"

    /// 上次成功拉到的配置；从没拉到过时返回默认值。
    static func cachedConfig() -> RemoteConfig {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let config = try? JSONDecoder().decode(RemoteConfig.self, from: data) else {
            return .fallback
        }
        return config
    }

    /// 拉取最新配置（3 秒超时）。成功则写缓存并返回；失败返回 nil，调用方保持现有配置。
    static func fetchConfig() async -> RemoteConfig? {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/v1/config"))
        request.timeoutInterval = 3
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let config = try? JSONDecoder().decode(RemoteConfig.self, from: data) else {
            return nil
        }
        UserDefaults.standard.set(data, forKey: cacheKey)
        return config
    }
}

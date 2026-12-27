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

/// BOBO-MUSIC 后端：主力 Uppcoder Spark（always-on 24 小时在线），
/// 备用 InstaBox（空闲会暂停）。主力拉不到配置时自动切备用。
/// 设计原则：所有请求失败静默，播放永远不依赖后端。
enum BackendService {
    /// 主力后端（Uppcoder Spark 免费档）。
    static let baseURL = URL(string: "https://vyjemfb8-express-my-first-app.apps-5.websson.cloud")!
    /// 备用后端（InstaBox），仅主力失败时使用。
    static let fallbackBaseURL = URL(string: "https://8787-agrjzewqxkuglos75h7emni7o4.instabox.tech")!
    private static let cacheKey = "bobo_remote_config"

    /// 上次成功拉到的配置；从没拉到过时返回默认值。
    static func cachedConfig() -> RemoteConfig {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let config = try? JSONDecoder().decode(RemoteConfig.self, from: data) else {
            return .fallback
        }
        return config
    }

    /// 拉取最新配置（每个后端 3 秒超时）：先主力 Uppcoder，失败再试备用 InstaBox。
    /// 成功则写缓存并返回；都失败返回 nil，调用方保持现有配置。
    static func fetchConfig() async -> RemoteConfig? {
        for base in [baseURL, fallbackBaseURL] {
            var request = URLRequest(url: base.appendingPathComponent("api/v1/config"))
            request.timeoutInterval = 3
            request.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let config = try? JSONDecoder().decode(RemoteConfig.self, from: data) else {
                continue
            }
            UserDefaults.standard.set(data, forKey: cacheKey)
            return config
        }
        return nil
    }
}

import Foundation
import CommonCrypto

enum APIError: Error, LocalizedError {
    case failed(String)
    /// 登录过期（业务 code 301），需引导用户重新登录。
    case sessionExpired
    /// 接口业务错误（业务 code 非 200），不能当作空数据处理。
    case business(code: Int, message: String?)
    var errorDescription: String? {
        switch self {
        case .failed(let m):
            return m
        case .sessionExpired:
            return "登录已过期，请重新登录"
        case .business(let code, _):
            // 服务端 message 是响应原文，不进界面（可能含账号/
            // 风控细节）；只给通用文案+业务码。
            return "接口返回错误（\(code)）"
        }
    }
}

/// 取址结果：除地址外带实际码率与是否试听片段。试听地址可播但
/// 绝不能入整曲缓存；实际码率决定缓存键，避免按请求码率误标。
struct SongPlaybackSource {
    let url: URL
    let bitrate: Int
    let isTrial: Bool
}

final class NeteaseAPI {
    static let shared = NeteaseAPI()

    private let session: GuardedSession

    // weapi 加密常量统一由 NeteaseAPIKeys 管理
    private let nonce     = NeteaseAPIKeys.nonce
    private let secKey    = NeteaseAPIKeys.secKey
    private let aesIV     = NeteaseAPIKeys.aesIV
    private let encSecKey = NeteaseAPIKeys.encSecKey

    private init() {
        let config = URLSessionConfiguration.default
        // 主接口默认 15 秒超时兜底：此前未设时单请求最长可挂约 60 秒，
        // 锁屏自动连播的后台任务窗口（约 30 秒）内等不到地址就会被挂起。
        config.timeoutIntervalForRequest = 15
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies    = true
        config.httpCookieStorage       = .shared
        // 重定向只许同 host（weapi 不该跨域跳）。
        session = GuardedSession(configuration: config) { from, to in
            to.host?.lowercased() == from.host?.lowercased()
        }
        setupDefaultCookies()
    }

    private func setupDefaultCookies() {
        let pairs: [(String, String)] = [
            ("os", "pc"), ("appver", "8.9.60"),
            ("channel", "netease"), ("__remember_me", "true")
        ]
        for (name, value) in pairs {
            if let c = HTTPCookie(properties: [
                .domain: "music.163.com",
                .path:   "/",
                .name:   name,
                .value:  value
            ]) { HTTPCookieStorage.shared.setCookie(c) }
        }
    }

    // MARK: - AES-CBC-128

    private func aesCBC(_ text: String, key: String) -> String {
        guard
            let textData = text.data(using: .utf8),
            let keyBytes  = key.data(using: .utf8),
            let ivBytes   = aesIV.data(using: .utf8)
        else { return "" }

        var out    = [UInt8](repeating: 0, count: textData.count + kCCBlockSizeAES128)
        var outLen = 0

        let status = textData.withUnsafeBytes { tPtr in
            keyBytes.withUnsafeBytes { kPtr in
                ivBytes.withUnsafeBytes { iPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionPKCS7Padding),
                        kPtr.baseAddress, kCCKeySizeAES128,
                        iPtr.baseAddress,
                        tPtr.baseAddress, textData.count,
                        &out, out.count, &outLen
                    )
                }
            }
        }
        guard status == kCCSuccess else { return "" }
        return Data(out.prefix(outLen)).base64EncodedString()
    }

    private func encrypt(_ body: [String: Any]) -> [String: String] {
        guard
            let json = try? JSONSerialization.data(withJSONObject: body),
            let text = String(data: json, encoding: .utf8)
        else { return [:] }
        let params = aesCBC(aesCBC(text, key: nonce), key: secKey)
        return ["params": params, "encSecKey": encSecKey]
    }

    // MARK: - HTTP

    private func csrfToken() -> String {
        Self.bestNeteaseCookies()["__csrf"]?.value ?? ""
    }

    /// - Parameter allowNon200Code: 为 true 时跳过 HTTP 状态与业务 code 校验，
    ///   原样返回响应。仅用于靠 code 区分状态的接口（二维码轮询）与诊断查询（听歌统计）。
    /// - Parameter timeout: 单请求超时（秒），默认 15；取播放地址传更短，
    ///   喜欢列表详情等大/慢请求传更长，避免误杀。
    func post(path: String, body: [String: Any], allowNon200Code: Bool = false,
              timeout: TimeInterval = 15,
              maxBytes: Int = 8 << 20) async throws -> [String: Any] {
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "music.163.com"
        comps.path = "/weapi" + path
        comps.queryItems = [URLQueryItem(name: "csrf_token",
                                         value: csrfToken())]
        guard let url = comps.url else {
            throw APIError.failed("接口地址不合法")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.httpMethod = "POST"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("https://music.163.com",             forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
                     forHTTPHeaderField: "User-Agent")

        let enc = encrypt(body)
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let form = enc.map {
            "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)"
        }.joined(separator: "&")
        req.httpBody = form.data(using: .utf8)

        let (data, response) = try await session.data(for: req, maxBytes: maxBytes)
        // 手动收割 Set-Cookie 入共享存储:扫码 803 的 MUSIC_U 必须
        // 真正落进 HTTPCookieStorage,后续 isLoggedIn/persistSession
        // 才认得到。URLSession 本应自动存,但 cookie 的 domain/path/
        // secure 属性与接受策略任一对不上就可能静默丢弃,导致服务端
        // 已确认登录、本地却一直判未登录,这里兜底再存一遍。
        if let http = response as? HTTPURLResponse {
            var headerFields: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let key = key as? String, let value = value as? String {
                    headerFields[key] = value
                }
            }
            let harvested = HTTPCookie.cookies(
                withResponseHeaderFields: headerFields, for: url)
            if !harvested.isEmpty {
                HTTPCookieStorage.shared.setCookies(
                    harvested, for: url, mainDocumentURL: nil)
            }
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // 响应原文（网关错误页/风控页可能含敏感内容）不进
            // 错误提示、不落日志；只给通用文案。前缀保持
            // 「无法解析响应」，登录瞬时错误判定靠它识别。
            throw APIError.failed("无法解析响应，请稍后再试")
        }
        if !allowNon200Code {
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw APIError.failed("接口返回 HTTP \(http.statusCode)")
            }
            // 仅在 code 存在时校验：登录过期/风控返回的也是可解析 JSON，
            // 若不当错误处理，会被上层误认为空列表并覆盖本地缓存。
            let code = (json["code"] as? Int)
                ?? (json["code"] as? NSNumber)?.intValue
                ?? Int(json["code"] as? String ?? "")
            if let code, code != 200 {
                if code == 301 { throw APIError.sessionExpired }
                let message = (json["message"] as? String) ?? (json["msg"] as? String)
                throw APIError.business(code: code, message: message)
            }
        }
        return json
    }

    // MARK: - 用户信息

    func fetchCurrentUser() async throws -> (uid: Int, name: String) {
        let res = try await post(path: "/nuser/account/get", body: [:])
        let profile = res["profile"] as? [String: Any]
        let account = res["account"] as? [String: Any]
        // userId 形态不固定:Int/NSNumber/字符串都认,profile 缺失时
        // 回退 account.id。解析不到 uid 会让扫码成功也进不了登录态。
        func intValue(_ value: Any?) -> Int {
            (value as? Int)
                ?? (value as? NSNumber)?.intValue
                ?? Int(value as? String ?? "")
                ?? 0
        }
        let profileUID = intValue(profile?["userId"])
        let uid  = profileUID > 0 ? profileUID : intValue(account?["id"])
        let name = profile?["nickname"] as? String ?? "用户"
        if uid > 0 {
            UserDefaults.standard.set(uid,  forKey: "netease_uid")
            UserDefaults.standard.set(name, forKey: "netease_name")
        }
        return (uid, name)
    }

    // MARK: - 状态查询

    var savedUID: Int? {
        let v = UserDefaults.standard.integer(forKey: "netease_uid")
        return v > 0 ? v : nil
    }

    /// 已保存的喜欢歌单 id（fetchLikedSongs 时写入）；未拉过歌单时为 nil。
    func likedPlaylistID(uid: Int) -> Int? {
        let value = UserDefaults.standard.integer(forKey: "netease_liked_playlist_id_\(uid)")
        return value > 0 ? value : nil
    }

    func isLoggedIn() -> Bool {
        // 扫全部 cookie 而非 cookies(for:):后者按 domain/path/secure
        // 精确匹配请求 URL,MUSIC_U 若以 .163.com 等形态下发会被
        // 漏判,服务端已登录、本地却显示未登录。
        Self.bestNeteaseCookies()["MUSIC_U"] != nil
    }

    // MARK: - 喜欢的音乐

    private func parseSong(_ t: [String: Any]) -> NeteaseSong? {
        // 搜索接口的 id 可能以 NSNumber 形态返回,与喜欢列表统一兼容。
        guard let id = (t["id"] as? Int) ?? (t["id"] as? NSNumber)?.intValue,
              let name = t["name"] as? String else { return nil }
        // 多歌手全名（数据层）：ar/artists 全部歌手按接口顺序
        // 以「 / 」连接，不再只取第一个。界面各处歌手行本就是
        // 单行截断，长名不会挤布局（是否要滚动/展开待预览拍板）。
        let artistDicts = (t["ar"] as? [[String: Any]])
            ?? (t["artists"] as? [[String: Any]]) ?? []
        let artistNames = artistDicts
            .compactMap { $0["name"] as? String }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let al = t["al"] as? [String: Any]
        // dt 为歌曲时长（毫秒）；缺失/非正时为 nil，缓存时长校验放行。
        let dtMs = (t["dt"] as? Int) ?? (t["dt"] as? NSNumber)?.intValue ?? 0
        return NeteaseSong(
            id:            id,
            name:          name,
            artist:        artistNames.joined(separator: " / "),
            albumId:       (al?["id"] as? Int) ?? (al?["id"] as? NSNumber)?.intValue ?? 0,
            albumName:     al?["name"]   as? String ?? "",
            albumCoverUrl: al?["picUrl"] as? String ?? "",
            durationSeconds: dtMs > 0 ? Double(dtMs) / 1000 : nil
        )
    }

    func fetchLikedSongs(uid: Int) async throws -> [NeteaseSong] {
        // 拉一批歌单按标识认喜欢歌单，不假设 playlists[0]：
        // 置顶/排序变化时第一张未必是「我喜欢的音乐」。
        let r1 = try await post(path: "/user/playlist",
                                body: ["uid": uid, "limit": 100, "offset": 0])
        guard let lists = r1["playlist"] as? [[String: Any]],
              let lid = Self.likedPlaylistID(in: lists, uid: uid)
        else { throw APIError.failed("喜欢歌单列表缺失") }
        // 保存喜欢歌单 id，播放上报 sourceId 用真实来源（按 uid 隔离）。
        UserDefaults.standard.set(lid, forKey: "netease_liked_playlist_id_\(uid)")

        // 详情一次拉 1000 首，响应大、弱网慢，给 30 秒避免误杀。
        let r2 = try await post(path: "/v3/playlist/detail",
                                body: ["id": lid, "n": 1000, "s": 0], timeout: 30,
                                maxBytes: 16 << 20)
        guard let playlist = r2["playlist"] as? [String: Any] else {
            throw APIError.failed("喜欢歌单详情缺失")
        }

        let tracks   = playlist["tracks"]   as? [[String: Any]] ?? []
        let trackIds = (playlist["trackIds"] as? [[String: Any]] ?? [])
            .compactMap { ($0["id"] as? Int) ?? ($0["id"] as? NSNumber)?.intValue }

        var byId: [Int: NeteaseSong] = [:]
        for t in tracks {
            if let s = parseSong(t) { byId[s.id] = s }
        }

        // tracks 最多返回 1000 首，超出的部分用 trackIds 分批补全
        let missing = trackIds.filter { byId[$0] == nil }
        var start = 0
        while start < missing.count {
            let chunk = Array(missing[start..<min(start + 500, missing.count)])
            start += 500
            let c = "[" + chunk.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
            let r = try await post(path: "/v3/song/detail", body: ["c": c],
                                   timeout: 30, maxBytes: 16 << 20)
            for t in (r["songs"] as? [[String: Any]] ?? []) {
                if let s = parseSong(t) { byId[s.id] = s }
            }
        }

        // 按 trackIds 的顺序（新收藏在前）输出；没有 trackIds 时退回 tracks 顺序
        if trackIds.isEmpty {
            return tracks.compactMap(parseSong)
        }
        return trackIds.compactMap { byId[$0] }
    }

    /// 按可靠标识识别喜欢歌单，优先级：specialType == 5
    /// （喜欢歌单专用类型）→ 歌单名「我喜欢的音乐」且创建者
    /// 是本人 → 同名且非订阅 → 本人创建、非订阅且名含
    /// 「喜欢的音乐」。都不命中返回 nil 报错，绝不退回
    /// playlists[0] 猜（猜错会把别的歌单当曲库覆盖缓存）。
    private static func likedPlaylistID(
        in lists: [[String: Any]], uid: Int
    ) -> Int? {
        func intValue(_ value: Any?) -> Int? {
            (value as? Int) ?? (value as? NSNumber)?.intValue
                ?? Int(value as? String ?? "")
        }
        func playlistID(_ list: [String: Any]) -> Int? {
            intValue(list["id"])
        }
        func isSubscribed(_ list: [String: Any]) -> Bool {
            (list["subscribed"] as? Bool)
                ?? (list["subscribed"] as? NSNumber)?.boolValue ?? false
        }
        func creatorID(_ list: [String: Any]) -> Int? {
            let creator = list["creator"] as? [String: Any]
            return intValue(creator?["userId"]) ?? intValue(list["userId"])
        }
        func name(_ list: [String: Any]) -> String {
            (list["name"] as? String) ?? ""
        }
        let candidates: [[String: Any]?] = [
            lists.first { intValue($0["specialType"]) == 5 },
            lists.first {
                name($0) == "我喜欢的音乐" && creatorID($0) == uid
            },
            lists.first {
                name($0) == "我喜欢的音乐" && !isSubscribed($0)
            },
            lists.first {
                creatorID($0) == uid && !isSubscribed($0)
                    && name($0).contains("喜欢的音乐")
            }
        ]
        for candidate in candidates {
            if let candidate, let id = playlistID(candidate) {
                return id
            }
        }
        return nil
    }

    /// 全局搜索一页结果:songs 已按 id 去重,rawCount 为接口本页原始
    /// 条数(续拉 offset 按它推进,去重不影响分页),total 为总条数
    /// (接口缺失时为 nil,上层按本页是否满页判断还有没有下一页)。
    struct SearchPage {
        let songs: [NeteaseSong]
        let rawCount: Int
        let total: Int?
    }

    /// 关键词搜索单曲（cloudsearch，type=1）。返回结构与喜欢列表一致
    /// （ar/al/dt），直接复用 parseSong，播放/歌词/上报走现有链路。
    func searchSongs(keyword: String, limit: Int = 30, offset: Int = 0) async throws -> SearchPage {
        let res = try await post(path: "/cloudsearch/get/web",
                                 body: ["s": keyword, "type": 1, "limit": limit,
                                        "offset": offset, "total": true])
        let result = res["result"] as? [String: Any]
        let songs = result?["songs"] as? [[String: Any]] ?? []
        let total = (result?["songCount"] as? Int)
            ?? (result?["songCount"] as? NSNumber)?.intValue
        var seen = Set<Int>()
        let parsed = songs.compactMap(parseSong).filter { seen.insert($0.id).inserted }
        return SearchPage(songs: parsed, rawCount: songs.count, total: total)
    }

    func fetchSongURL(id: Int) async throws -> SongPlaybackSource? {
        do {
            return try await requestSongURL(id: id)
        } catch let error as URLError
            where error.code == .timedOut || error.code == .networkConnectionLost {
            // 仅超时/断连重试一次：8 秒 × 2 总耗时约 16 秒，仍落在锁屏
            // 自动连播的后台窗口内。业务错误与登录过期不重试，避免加重风控。
            // 预热与正式切歌共用此逻辑；失败抛错由上层处理，不写地址缓存。
            return try await requestSongURL(id: id)
        }
    }

    private func requestSongURL(id: Int) async throws -> SongPlaybackSource? {
        // 取播放地址用 8 秒短超时：锁屏连播等不起默认的长挂起。
        let res = try await post(path: "/song/enhance/player/url",
                                 body: ["ids": [id], "br": 320000], timeout: 8)
        guard let item = (res["data"] as? [[String: Any]])?.first else { return nil }
        return Self.parsePlaybackSource(item)
    }

    /// 解析单条取址结果：freeTrialInfo 非空判试听（字段形态未经真机
    /// 实测，误判只影响是否入缓存、不影响播放）；实际 br 缺失或非正
    /// 时回退请求值 320000。
    private static func parsePlaybackSource(_ item: [String: Any]) -> SongPlaybackSource? {
        guard let urlStr = item["url"] as? String, !urlStr.isEmpty,
              let url = URLPolicy.normalizedExternal(
                urlStr, allowHTTP: true) else { return nil }
        let br = (item["br"] as? Int) ?? (item["br"] as? NSNumber)?.intValue ?? 0
        let trial = item["freeTrialInfo"]
        let isTrial = trial != nil && !(trial is NSNull)
        return SongPlaybackSource(url: url.httpsUpgradedForNeteaseCDN, bitrate: br > 0 ? br : 320000, isTrial: isTrial)
    }

    /// 批量拉播放地址：同一接口的 ids 数组一次请求多首。
    /// 按响应每项的歌曲 id 回填（不依赖返回顺序）；缺项、无地址
    /// 或 id 不在请求集合内的项直接丢弃，不缓存，点播时再单曲拉取。
    func fetchSongURLs(ids: [Int]) async throws -> [Int: SongPlaybackSource] {
        guard !ids.isEmpty else { return [:] }
        let res = try await post(path: "/song/enhance/player/url",
                                 body: ["ids": ids, "br": 320000])
        guard let data = res["data"] as? [[String: Any]] else { return [:] }
        let wanted = Set(ids)
        var result: [Int: SongPlaybackSource] = [:]
        for item in data {
            guard
                let id = (item["id"] as? Int) ?? (item["id"] as? NSNumber)?.intValue,
                wanted.contains(id),
                let source = Self.parsePlaybackSource(item)
            else { continue }
            result[id] = source
        }
        return result
    }
}

extension URL {
    /// 网易云 CDN 的 http 直链升级 https（关 ATS 后必需）；其他
    /// 域名原样，交给 ATS 拦截。只改请求时 URL，不改存储字符串
    /// （coverUrl 是服务器 coverKey 契约输入）。
    var httpsUpgradedForNeteaseCDN: URL {
        guard scheme?.lowercased() == "http",
              let host = host?.lowercased(),
              host == "music.126.net" || host.hasSuffix(".music.126.net"),
              var c = URLComponents(url: self, resolvingAgainstBaseURL: false)
        else { return self }
        c.scheme = "https"; c.port = nil
        return c.url ?? self
    }
}

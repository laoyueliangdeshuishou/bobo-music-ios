import Foundation
import CommonCrypto

enum APIError: Error, LocalizedError {
    case failed(String)
    var errorDescription: String? {
        if case .failed(let m) = self { return m }
        return nil
    }
}

final class NeteaseAPI {
    static let shared = NeteaseAPI()

    private let session: URLSession

    // weapi 固定加密常量
    private let nonce     = "0CoJUm6Qyw8W8jud"
    private let secKey    = "TA3YiYCfY2dDJQgg"
    private let aesIV     = "0102030405060708"
    private let encSecKey = "84ca47bca10bad09a6b04c5c927ef077d9b9f1e37098aa3eac6ea70eb59df0aa28b691b7e75e4f1f9831754919ea784c8f74fbfadf2898b0be17849fd656060162857830e241aba44991601f137624094c114ea8d17bce815b0cd4e5b8e2fbaba978c6d1d14dc3d1faf852bdd28818031ccdaaa13a6018e1024e2aae98844210"

    private init() {
        let config = URLSessionConfiguration.default
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies    = true
        config.httpCookieStorage       = .shared
        session = URLSession(configuration: config)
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
        HTTPCookieStorage.shared
            .cookies(for: URL(string: "https://music.163.com")!)?
            .first(where: { $0.name == "__csrf" })?.value ?? ""
    }

    func post(path: String, body: [String: Any]) async throws -> [String: Any] {
        let url = URL(string: "https://music.163.com/weapi\(path)?csrf_token=\(csrfToken())")!
        var req = URLRequest(url: url)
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

        let (data, _) = try await session.data(for: req)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let raw = String((String(data: data, encoding: .utf8) ?? "(空)").prefix(120))
            throw APIError.failed("无法解析响应: \(raw)")
        }
        return json
    }

    // MARK: - 用户信息

    func fetchCurrentUser() async throws -> (uid: Int, name: String) {
        let res = try await post(path: "/nuser/account/get", body: [:])
        let profile = res["profile"] as? [String: Any]
        let uid  = profile?["userId"]   as? Int    ?? 0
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

    func isLoggedIn() -> Bool {
        HTTPCookieStorage.shared
            .cookies(for: URL(string: "https://music.163.com")!)?
            .contains(where: { $0.name == "MUSIC_U" }) ?? false
    }

    // MARK: - 喜欢的音乐

    private func parseSong(_ t: [String: Any]) -> NeteaseSong? {
        guard let id = t["id"] as? Int, let name = t["name"] as? String else { return nil }
        let ar = (t["ar"] as? [[String: Any]])?.first
        let al = t["al"] as? [String: Any]
        return NeteaseSong(
            id:            id,
            name:          name,
            artist:        ar?["name"]   as? String ?? "",
            albumId:       al?["id"]     as? Int    ?? 0,
            albumName:     al?["name"]   as? String ?? "",
            albumCoverUrl: al?["picUrl"] as? String ?? ""
        )
    }

    func fetchLikedSongs(uid: Int) async throws -> [NeteaseSong] {
        let r1 = try await post(path: "/user/playlist",
                                body: ["uid": uid, "limit": 1, "offset": 0])
        guard
            let lists = r1["playlist"] as? [[String: Any]],
            let lid   = lists.first?["id"] as? Int
        else { return [] }

        let r2 = try await post(path: "/v3/playlist/detail",
                                body: ["id": lid, "n": 1000, "s": 0])
        guard let playlist = r2["playlist"] as? [String: Any] else { return [] }

        let tracks   = playlist["tracks"]   as? [[String: Any]] ?? []
        let trackIds = (playlist["trackIds"] as? [[String: Any]] ?? [])
            .compactMap { $0["id"] as? Int }

        var byId: [Int: NeteaseSong] = [:]
        for t in tracks {
            if let s = parseSong(t) { byId[s.id] = s }
        }

        // tracks 最多返回 1000 首,超出的部分用 trackIds 分批补全
        let missing = trackIds.filter { byId[$0] == nil }
        var start = 0
        while start < missing.count {
            let chunk = Array(missing[start..<min(start + 500, missing.count)])
            start += 500
            let c = "[" + chunk.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
            let r = try await post(path: "/v3/song/detail", body: ["c": c])
            for t in (r["songs"] as? [[String: Any]] ?? []) {
                if let s = parseSong(t) { byId[s.id] = s }
            }
        }

        // 按 trackIds 的顺序(新收藏在前)输出;没有 trackIds 时退回 tracks 顺序
        if trackIds.isEmpty {
            return tracks.compactMap(parseSong)
        }
        return trackIds.compactMap { byId[$0] }
    }

    /// 只读查询网易云听歌足迹。接口数据用于核验服务端是否实际累计，不会修改统计。
    func fetchListenStats(year: Int) async throws -> [String: String] {
        var result: [String: String] = [:]
        let requests: [(String, String, [String: Any])] = [
            ("total", "/listen/data/total", [:]),
            ("week", "/listen/data/realtime/report", ["type": "week"]),
            ("month", "/listen/data/realtime/report", ["type": "month"]),
            ("monthRank", "/listen/data/song/play/rank", ["type": "month"]),
            ("monthReport", "/listen/data/report", ["type": "month"]),
            ("yearFootprint", "/listen/data/year/report", [:]),
            ("yearReport", "/summary/annual", ["year": year])
        ]
        for (key, path, body) in requests {
            do {
                let response = try await post(path: path, body: body)
                let data = try JSONSerialization.data(withJSONObject: response, options: [.prettyPrinted, .sortedKeys])
                result[key] = String(data: data, encoding: .utf8) ?? "无法显示响应"
            } catch {
                result[key] = "读取失败：\(error.localizedDescription)"
            }
        }
        return result
    }

    func fetchSongURL(id: Int) async throws -> URL? {
        let res = try await post(path: "/song/enhance/player/url",
                                 body: ["ids": [id], "br": 320000])
        guard
            let data   = res["data"] as? [[String: Any]],
            let urlStr = data.first?["url"] as? String, !urlStr.isEmpty,
            let url    = URL(string: urlStr)
        else { return nil }
        return url
    }
}

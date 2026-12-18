import Foundation
import CommonCrypto

/// 非官方 EAPI 最近播放上报。服务端接受请求不代表官方历史列表一定已落账。
@MainActor
final class NeteasePlayReporter {
    static let shared = NeteasePlayReporter()

    private struct PendingEvent: Codable {
        let id: UUID
        let uid: Int
        let songID: Int
        let createdAt: Date
    }

    private let storageKey = "netease_pending_play_history_events"
    private let eapiKey = "e82ckenh8dichen8"
    private let endpoint = URL(string: "https://clientlog.music.163.com/eapi/feedback/weblog")!

    private init() {}

    func enqueueAndSubmit(songID: Int, uid: Int) async throws {
        guard songID > 0, uid > 0, isCurrentAccount(uid) else {
            throw APIError.failed("网易云账号已变化或未登录")
        }
        var pending = loadPending()
        pending.append(PendingEvent(id: UUID(), uid: uid, songID: songID, createdAt: Date()))
        savePending(pending)
        try await retryPending(uid: uid)
    }

    func retryPending(uid: Int) async throws {
        guard isCurrentAccount(uid) else { throw APIError.failed("网易云账号已变化或未登录") }
        let events = loadPending().filter { $0.uid == uid }.sorted { $0.createdAt < $1.createdAt }
        for event in events {
            guard isCurrentAccount(uid) else { throw APIError.failed("网易云账号已变化，已停止上报") }
            try await send(songID: event.songID, uid: uid)
            var remaining = loadPending()
            remaining.removeAll { $0.id == event.id }
            savePending(remaining)
        }
    }

    private func isCurrentAccount(_ uid: Int) -> Bool {
        NeteaseAPI.shared.isLoggedIn() && NeteaseAPI.shared.savedUID == uid
    }

    private func loadPending() -> [PendingEvent] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let events = try? JSONDecoder().decode([PendingEvent].self, from: data) else { return [] }
        return events
    }

    private func savePending(_ events: [PendingEvent]) {
        guard let data = try? JSONEncoder().encode(events) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    private func send(songID: Int, uid: Int) async throws {
        guard isCurrentAccount(uid) else { throw APIError.failed("网易云账号已变化，已停止上报") }

        let event: [String: Any] = [
            "action": "startplay",
            "json": [
                "id": songID,
                "type": "song",
                "mainsite": "1",
                "mainsiteWeb": "1",
                "content": "id=\(songID)"
            ]
        ]
        // EAPI 接口要求将事件数组序列化为 logs 字符串，再把 logs 字段放入加密对象。
        // 不能直接加密事件数组，否则服务端可能返回 success 却静默丢弃记录。
        guard let logsData = try? JSONSerialization.data(withJSONObject: [event], options: [.sortedKeys]),
              let logsJSON = String(data: logsData, encoding: .utf8) else {
            throw APIError.failed("无法构造播放历史事件")
        }
        let payload: [String: Any] = ["logs": logsJSON]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            throw APIError.failed("无法构造 EAPI 上报参数")
        }

        let digestInput = "nobody/api/feedback/webloguse\(json)md5forencrypt"
        let digest = md5Hex(Data(digestInput.utf8))
        let plaintext = "/api/feedback/weblog-36cd479b6b5-\(json)-36cd479b6b5-\(digest)"
        let encrypted = aesECBHex(Data(plaintext.utf8), operation: CCOperation(kCCEncrypt))
        guard !encrypted.isEmpty else { throw APIError.failed("EAPI 加密失败") }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 18
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        let cookies = cookieHeader()
        guard cookies.split(separator: ";").contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("MUSIC_U=") }) else {
            throw APIError.failed("未能从当前网易云登录会话读取 MUSIC_U 凭证")
        }
        request.setValue(cookies, forHTTPHeaderField: "Cookie")
        request.httpBody = "params=\(encrypted)".data(using: .utf8)

        let (responseData, response) : (Data, URLResponse)
        do {
            (responseData, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw APIError.failed("网络请求失败（\(error.localizedDescription)）")
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.failed("网易云上报接口未返回 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.failed("网易云上报接口返回 HTTP \(http.statusCode)")
        }
        guard isCurrentAccount(uid) else {
            throw APIError.failed("请求期间账号状态发生变化")
        }

        let responseObject = parseResponse(responseData)
        // 此日志接口在部分响应版本中返回 {"data":"success"}，而非标准 {"code":200}。
        // 这只表示接口响应接受，不表示最近播放列表已实际落账。
        let code = responseObject?["code"] as? Int
        let dataValue = responseObject?["data"] as? String
        guard code == 200 || dataValue == "success" else {
            let keys = responseObject.map { $0.keys.sorted().joined(separator: ",") } ?? "无法解析 JSON"
            throw APIError.failed("网易云接口响应未确认接受（响应字段：\(keys)）")
        }
    }

    /// EAPI 客户端身份参数只用于这条上报请求，不改变普通 weapi 的 Cookie 设置。
    private func cookieHeader() -> String {
        let urls = [
            URL(string: "https://music.163.com")!,
            URL(string: "https://clientlog.music.163.com")!
        ]
        var values: [String: String] = [:]
        for url in urls {
            for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] where !cookie.value.isEmpty {
                values[cookie.name] = cookie.value
            }
        }
        values["os"] = "osx"
        values["appver"] = "3.1.10.5100"
        values["osver"] = "15.5"
        values["channel"] = "netease"
        return values.keys.sorted().map { "\($0)=\(values[$0]!)" }.joined(separator: "; ")
    }

    private func parseResponse(_ data: Data) -> [String: Any]? {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        let decrypted = aesECB(data, operation: CCOperation(kCCDecrypt))
        return try? JSONSerialization.jsonObject(with: decrypted) as? [String: Any]
    }

    private func md5Hex(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { bytes in
            _ = CC_MD5(bytes.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func aesECBHex(_ data: Data, operation: CCOperation) -> String {
        aesECB(data, operation: operation).map { String(format: "%02x", $0) }.joined()
    }

    private func aesECB(_ data: Data, operation: CCOperation) -> Data {
        let key = Data(eapiKey.utf8)
        guard key.count == kCCKeySizeAES128 else { return Data() }
        var output = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outputLength = 0
        let status = data.withUnsafeBytes { input in
            key.withUnsafeBytes { keyBytes in
                CCCrypt(operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyBytes.baseAddress,
                        kCCKeySizeAES128,
                        nil,
                        input.baseAddress,
                        data.count,
                        &output,
                        output.count,
                        &outputLength)
            }
        }
        guard status == kCCSuccess else { return Data() }
        return Data(output.prefix(outputLength))
    }
}

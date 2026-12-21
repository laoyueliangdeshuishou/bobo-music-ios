import Foundation
import CommonCrypto
import Network

/// 非官方 EAPI 播放行为上报。接口响应成功不等于网易云统计已实际入账。
@MainActor
final class NeteasePlayReporter {
    static let shared = NeteasePlayReporter()

    private struct PendingEvent: Codable {
        let id: UUID
        let uid: Int
        let songID: Int
        let action: String
        let playedSeconds: Int
        let createdAt: Date
        /// 服务端拒绝类失败的累计次数；网络类失败不计次。旧 JSON 无此字段，默认 0。
        var attemptCount: Int
        /// 最近一次发送失败的时间，用于退避判定。旧 JSON 无此字段，默认 nil（立即可发）。
        var lastAttemptAt: Date?
        private enum CodingKeys: String, CodingKey {
            case id, uid, songID, action, playedSeconds, createdAt, attemptCount, lastAttemptAt
        }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            uid = try values.decode(Int.self, forKey: .uid)
            songID = try values.decode(Int.self, forKey: .songID)
            action = try values.decodeIfPresent(String.self, forKey: .action) ?? "startplay"
            playedSeconds = try values.decodeIfPresent(Int.self, forKey: .playedSeconds) ?? 0
            createdAt = try values.decode(Date.self, forKey: .createdAt)
            attemptCount = try values.decodeIfPresent(Int.self, forKey: .attemptCount) ?? 0
            lastAttemptAt = try values.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        }
        init(id: UUID, uid: Int, songID: Int, action: String, playedSeconds: Int, createdAt: Date) {
            self.id = id; self.uid = uid; self.songID = songID
            self.action = action; self.playedSeconds = playedSeconds; self.createdAt = createdAt
            self.attemptCount = 0; self.lastAttemptAt = nil
        }
    }

    /// send 的失败分类，决定是否计次淘汰；对外仍统一抛 APIError.failed，文案不变。
    private enum SendFailure: Error {
        /// 网络/服务端临时故障（URLError、HTTP 429/5xx、凭证暂缺等）：只退避，不计次，
        /// 避免离线切几首歌就把事件烧掉。
        case transient(String)
        /// 服务端明确拒绝或本地确定性失败：计次，满上限丢弃。
        case rejected(String)
        /// 账号已变化：整轮立即停止，不记录失败，事件保留待原账号回来再发。
        case accountChanged(String)

        var message: String {
            switch self {
            case .transient(let text), .rejected(let text), .accountChanged(let text): return text
            }
        }
        var countsTowardDiscard: Bool {
            if case .rejected = self { return true }
            return false
        }
    }

    // 待上报队列上限与淘汰策略：超限丢最旧，拒绝满 5 次或创建超 7 天丢弃。
    private let maxPendingCount = 200
    private let maxAttemptCount = 5
    private let maxEventAge: TimeInterval = 7 * 24 * 60 * 60

    // 单飞发送：在途任务存在时后来者加入等待，不新开一轮，避免同一批 pending 被重复发送。
    private var retryTask: Task<Void, Error>?
    private var retryUID: Int?
    private var retryToken: UUID?

    // 待上报事件存储为独立 JSON 文件（原子写入），与 audio-cache-index.json 保持一致的策略。
    // 旧版本使用 UserDefaults key "netease_pending_play_history_events"，首次启动时自动迁移。
    private let storageURL: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("BOBOMusic", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("pending-play-events.json")
    }()
    private let legacyDefaultsKey = "netease_pending_play_history_events"

    // eapi 加密密钥统一由 NeteaseAPIKeys 管理
    private let eapiKey = NeteaseAPIKeys.eapiKey
    private let endpoint = URL(string: "https://clientlog.music.163.com/eapi/feedback/weblog")!
    private let pathMonitor = NWPathMonitor()
    private var isWiFi = false

    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.isWiFi = path.usesInterfaceType(.wifi) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "bobo.netease.network-monitor"))
        migrateFromUserDefaultsIfNeeded()
    }

    // MARK: - 迁移旧数据

    private func migrateFromUserDefaultsIfNeeded() {
        guard !FileManager.default.fileExists(atPath: storageURL.path),
              let data = UserDefaults.standard.data(forKey: legacyDefaultsKey),
              !data.isEmpty else { return }
        try? data.write(to: storageURL, options: .atomic)
        UserDefaults.standard.removeObject(forKey: legacyDefaultsKey)
    }

    // MARK: - 公开接口

    func enqueueStartAndSubmit(songID: Int, uid: Int) async throws {
        try await enqueue(songID: songID, action: "startplay", playedSeconds: 0, uid: uid)
    }

    func enqueuePlayAndSubmit(songID: Int, playedSeconds: Int, uid: Int) async throws {
        guard playedSeconds > 0 else { return }
        try await enqueue(songID: songID, action: "play", playedSeconds: playedSeconds, uid: uid)
    }

    private func enqueue(songID: Int, action: String, playedSeconds: Int, uid: Int) async throws {
        guard songID > 0, uid > 0, isCurrentAccount(uid) else {
            throw APIError.failed("网易云账号已变化或未登录")
        }
        var pending = loadPending()
        pending.append(PendingEvent(id: UUID(), uid: uid, songID: songID,
                                    action: action, playedSeconds: playedSeconds, createdAt: Date()))
        if pending.count > maxPendingCount {
            pending = Array(pending.sorted { $0.createdAt < $1.createdAt }.suffix(maxPendingCount))
        }
        savePending(pending)
        try await retryPending(uid: uid)
    }

    func retryPending(uid: Int) async throws {
        guard isCurrentAccount(uid) else { throw APIError.failed("网易云账号已变化或未登录") }
        // 已有在途轮次：同账号直接加入等待（飞行期间入队的新事件会被该轮每轮重读队列时带走）；
        // 异账号则等旧轮结束后再开自己的轮次，不把旧轮的账号错误抛给新账号调用方。
        while let existing = retryTask {
            if retryUID == uid {
                try await existing.value
                return
            }
            _ = try? await existing.value
        }
        let token = UUID()
        retryToken = token
        retryUID = uid
        let task = Task { [weak self] in
            guard let self else { return }
            // 清理与 drain 的收尾在同一 MainActor 同步段内完成（中间无 await），
            // 因此不会出现「队列已查完、新事件刚入队却加入已结束轮次」的空窗。
            defer {
                if self.retryToken == token {
                    self.retryTask = nil
                    self.retryUID = nil
                    self.retryToken = nil
                }
            }
            try await self.drainPending(uid: uid)
        }
        retryTask = task
        try await task.value
    }

    /// 串行发送一轮：每轮重读队列取最早一条到期事件，单条失败记录后继续下一条，
    /// 不阻塞后续事件；整轮结束若有失败，抛最后一个错误，保住调用方同步状态文案语义。
    private func drainPending(uid: Int) async throws {
        var lastFailure: SendFailure?
        var attemptedIDs: Set<UUID> = []
        while true {
            guard isCurrentAccount(uid) else { throw APIError.failed("网易云账号已变化，已停止上报") }
            let now = Date()
            var pending = loadPending()
            let pruned = pending.filter { !isExpired($0, now: now) && $0.attemptCount < maxAttemptCount }
            if pruned.count != pending.count {
                pending = pruned
                savePending(pending)
            }
            guard let event = pending
                .filter({ $0.uid == uid && !attemptedIDs.contains($0.id) && isDue($0, now: now) })
                .sorted(by: { $0.createdAt < $1.createdAt })
                .first else { break }
            attemptedIDs.insert(event.id)
            do {
                try await send(event, uid: uid)
                var remaining = loadPending()
                remaining.removeAll { $0.id == event.id }
                savePending(remaining)
            } catch let failure as SendFailure {
                if case .accountChanged = failure {
                    throw APIError.failed(failure.message)
                }
                lastFailure = failure
                recordFailure(eventID: event.id, countsTowardDiscard: failure.countsTowardDiscard)
            } catch {
                let failure = SendFailure.transient("网络请求失败（\(error.localizedDescription)）")
                lastFailure = failure
                recordFailure(eventID: event.id, countsTowardDiscard: false)
            }
        }
        if let lastFailure {
            throw APIError.failed(lastFailure.message)
        }
    }

    private func isExpired(_ event: PendingEvent, now: Date) -> Bool {
        now.timeIntervalSince(event.createdAt) > maxEventAge
    }

    /// 退避：失败后按拒绝次数指数延迟（1→2→4…分钟，封顶 1 小时），未到期跳过本轮。
    /// 网络类失败不计次，attemptCount 为 0 时按 1 分钟退避。
    private func isDue(_ event: PendingEvent, now: Date) -> Bool {
        guard let lastAttemptAt = event.lastAttemptAt else { return true }
        guard lastAttemptAt <= now else { return true } // 时钟回拨时不长期卡住
        let exponent = min(max(event.attemptCount, 1) - 1, 6)
        let delay = min(3600, 60 * Double(1 << exponent))
        return now >= lastAttemptAt.addingTimeInterval(delay)
    }

    private func recordFailure(eventID: UUID, countsTowardDiscard: Bool) {
        var pending = loadPending()
        guard let index = pending.firstIndex(where: { $0.id == eventID }) else { return }
        if countsTowardDiscard {
            pending[index].attemptCount += 1
        }
        pending[index].lastAttemptAt = Date()
        if pending[index].attemptCount >= maxAttemptCount {
            pending.remove(at: index)
        }
        savePending(pending)
    }

    // MARK: - 持久化（JSON 文件，原子写入）

    private func loadPending() -> [PendingEvent] {
        guard let data = try? Data(contentsOf: storageURL),
              let events = try? JSONDecoder().decode([PendingEvent].self, from: data) else { return [] }
        return events
    }

    private func savePending(_ events: [PendingEvent]) {
        guard let data = try? JSONEncoder().encode(events) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }

    // MARK: - 私有辅助

    private func isCurrentAccount(_ uid: Int) -> Bool {
        NeteaseAPI.shared.isLoggedIn() && NeteaseAPI.shared.savedUID == uid
    }

    private func send(_ event: PendingEvent, uid: Int) async throws {
        guard isCurrentAccount(uid) else { throw SendFailure.accountChanged("网易云账号已变化，已停止上报") }
        let sourceID = ""
        let logsJSON: String
        if event.action == "startplay" {
            logsJSON = "[{\"action\":\"startplay\",\"json\":{\"id\":\(event.songID),\"type\":\"song\",\"mainsite\":\"1\",\"mainsiteWeb\":\"1\",\"content\":\"id=\(sourceID)\"}}"
        } else {
            logsJSON = "[{\"action\":\"play\",\"json\":{\"download\":0,\"end\":\"playend\",\"id\":\(event.songID),\"sourceId\":\"\(sourceID)\",\"time\":\(event.playedSeconds),\"type\":\"song\",\"wifi\":\(isWiFi ? 0 : 1),\"source\":\"list\",\"mainsite\":\"1\",\"mainsiteWeb\":\"1\",\"content\":\"id=\(sourceID)\"}}"
        }
        let logsJSONFull = logsJSON + "]"

        var header: [String: String] = [
            "osver": "15.5", "deviceId": deviceID(), "os": "osx",
            "appver": "3.1.10.5100", "versioncode": "140", "mobilename": "",
            "buildver": String(Int(Date().timeIntervalSince1970)), "resolution": "1920x1080",
            "__csrf": cookieValue("__csrf") ?? "", "channel": "netease",
            "requestId": "\(Int(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 1000...9999))"
        ]
        if let value = cookieValue("NMTID"), !value.isEmpty { header["NMTID"] = value }
        if let value = cookieValue("MUSIC_U"), !value.isEmpty { header["MUSIC_U"] = value }
        if let value = cookieValue("MUSIC_A"), !value.isEmpty { header["MUSIC_A"] = value }

        let payload: [String: Any] = ["logs": logsJSONFull, "e_r": false, "header": header]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            throw SendFailure.rejected("无法构造 EAPI 上报参数")
        }
        let digestInput = "nobody/api/feedback/webloguse\(json)md5forencrypt"
        let digest = md5Hex(Data(digestInput.utf8))
        let plaintext = "/api/feedback/weblog-36cd479b6b5-\(json)-36cd479b6b5-\(digest)"
        let encrypted = aesECBHex(Data(plaintext.utf8), operation: CCOperation(kCCEncrypt))
        guard !encrypted.isEmpty else { throw SendFailure.rejected("EAPI 加密失败") }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 18
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        let cookies = cookieHeader(header: header)
        guard cookies.split(separator: ";").contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("MUSIC_U=") }) else {
            throw SendFailure.transient("未能从当前网易云登录会话读取 MUSIC_U 凭证")
        }
        request.setValue(cookies, forHTTPHeaderField: "Cookie")
        request.httpBody = "params=\(encrypted)".data(using: .utf8)

        let (responseData, response): (Data, URLResponse)
        do { (responseData, response) = try await URLSession.shared.data(for: request) }
        catch { throw SendFailure.transient("网络请求失败（\(error.localizedDescription)）") }
        guard let http = response as? HTTPURLResponse else {
            throw SendFailure.transient("网易云上报接口未返回 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let message = "网易云上报接口返回 HTTP \(http.statusCode)"
            // 429/5xx 是服务端临时故障，只退避不计次；其余 4xx 视为明确拒绝。
            if http.statusCode == 429 || http.statusCode >= 500 {
                throw SendFailure.transient(message)
            }
            throw SendFailure.rejected(message)
        }
        guard isCurrentAccount(uid) else { throw SendFailure.accountChanged("请求期间账号状态发生变化") }
        let object = parseResponse(responseData)
        let code = object?["code"] as? Int
        let dataValue = object?["data"] as? String
        guard code == 200 || dataValue == "success" else {
            let keys = object.map { $0.keys.sorted().joined(separator: ",") } ?? "无法解析 JSON"
            throw SendFailure.rejected("网易云接口响应未确认接受（响应字段：\(keys)）")
        }
    }

    private func cookieValue(_ name: String) -> String? {
        let urls = [URL(string: "https://music.163.com")!, URL(string: "https://clientlog.music.163.com")!]
        for url in urls {
            if let cookie = HTTPCookieStorage.shared.cookies(for: url)?.first(where: { $0.name == name }) {
                return cookie.value
            }
        }
        return nil
    }

    private func deviceID() -> String {
        let key = "netease_play_report_device_id"
        if let value = UserDefaults.standard.string(forKey: key), !value.isEmpty { return value }
        let value = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    private func cookieHeader(header: [String: String]) -> String {
        var values: [String: String] = [:]
        for url in [URL(string: "https://music.163.com")!, URL(string: "https://clientlog.music.163.com")!] {
            for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] where !cookie.value.isEmpty {
                values[cookie.name] = cookie.value
            }
        }
        for (key, value) in header { values[key] = value }
        let ordered = ["osver", "deviceId", "os", "appver", "versioncode", "mobilename",
                       "buildver", "resolution", "__csrf", "channel", "requestId",
                       "NMTID", "MUSIC_U", "MUSIC_A"]
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return ordered.compactMap { key -> String? in
            guard let value = values[key] else { return nil }
            return "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "; ")
    }

    private func parseResponse(_ data: Data) -> [String: Any]? {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return object }
        let decrypted = aesECB(data, operation: CCOperation(kCCDecrypt))
        return try? JSONSerialization.jsonObject(with: decrypted) as? [String: Any]
    }

    private func md5Hex(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { bytes in _ = CC_MD5(bytes.baseAddress, CC_LONG(data.count), &digest) }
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
                CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyBytes.baseAddress, kCCKeySizeAES128, nil,
                        input.baseAddress, data.count, &output, output.count, &outputLength)
            }
        }
        guard status == kCCSuccess else { return Data() }
        return Data(output.prefix(outputLength))
    }
}

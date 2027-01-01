import Foundation
import CommonCrypto
import CryptoKit

/// 一次播放周期的上报上下文。由 AppStore 在真实起播时组装，
/// PLV（起播）与 PLD（结算）共用同一份，保证来源/码率前后一致。
struct PlayReportContext: Codable, Equatable {
    let uid: Int
    let songID: Int
    let songName: String
    let artist: String
    /// 真实来源：歌单播放为喜欢歌单 id，搜索播放为专辑 id，绝不为空。
    let sourceID: Int
    /// 来源类型：list（歌单）/ album（专辑）/ track（兜底）。
    let sourceType: String
    /// 实际流码率（bps，取址接口 br）；未知时为请求值 320000。
    let bitrate: Int
    /// 音质等级字符串（exhigh/higher/standard），由实际码率推导。
    let level: String
    /// 歌曲 fee（0 免费 / 1 VIP / 4 专辑 / 8 低音质免费）；未知为 0。
    let fee: Int
    /// 歌曲总时长（秒）；未知为 0，结算时以实际播放秒数兜底。
    let totalSeconds: Int
    let startedAt: Date
}

/// 网易云播放记录上报：官方桌面端同款 NCBL（scrobble_v1，PLV/PLD 两次独立上传）。
///
/// 旧 weblog 上报已停用（sourceId 为空、听满 30 秒误报 playend 等异常数据
/// 会被服务端定期清理）；旧 pending 队列在首次启动时直接丢弃、不补发。
/// 接口响应成功只表示服务端接收了日志文件，不等于听歌记录已实际入账。
@MainActor
final class NeteasePlayReporter {
    static let shared = NeteasePlayReporter()

    /// 上报带手动 Cookie 头：重定向只许同 host，跨域不跟随。
    private static let guardedSession = GuardedSession(
        configuration: .default
    ) { from, to in
        to.host?.lowercased() == from.host?.lowercased()
    }

    // 伪装桌面客户端的固定版本对，不透传 iOS 登录态的 appver/osver。
    private let desktopVersion = "3.1.37"
    private let desktopVersionCode = "205354"
    private let endpoint = URL(
        string: "https://clientlog3.music.163.com/api/clientlog/encrypt/upload?multiupload=true"
    )!

    /// 待重试上传：只存上报字段，不存任何凭据；发送时从当前登录会话重建上下文，
    /// uid 不一致（已切换账号）则不发，过期丢弃。不攒多天批量补发。
    private struct PendingUpload: Codable {
        let id: UUID
        let kind: String // "plv" / "pld"
        let context: PlayReportContext
        let playedSeconds: Int
        let createdAt: Date
        var attemptCount: Int
        var nextRetryAt: Date
    }

    /// 本地听歌账本条目（按 uid 分文件追加，与服务端是否入账无关）。
    private struct LedgerEntry: Codable, Sendable {
        let songID: Int
        let songName: String
        let artist: String
        let startedAt: Date
        let playedSeconds: Int
        let totalSeconds: Int
        let sourceID: Int
    }

    private let maxPendingCount = 32
    private let maxAttemptCount = 3
    private let maxPendingAge: TimeInterval = 30 * 60
    private let maxLedgerEntries = 5000

    private var isDraining = false
    private var drainRequestedUID: Int?
    /// 设备名登记失败后的重试时刻（按 uid|deviceId|deviceName），成功则落 UserDefaults 不再重复登记。
    private var deviceNamingRetryAt: [String: Date] = [:]

    private let supportDirectory: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("BOBOMusic", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        PersistentLibraryCache.excludeFromBackup(dir)
        return dir
    }()

    private init() {
        discardLegacyWeblogQueue()
    }

    // MARK: - 公开接口

    /// 真实起播：发 PLV。同播放周期由调用方去重（AudioPlayer 每周期只回调一次）。
    func reportPlaybackStarted(context: PlayReportContext) async {
        await enqueue(kind: "plv", context: context, playedSeconds: 0)
    }

    /// 播放周期结算（播完/切歌/停止/失败）：先记本地账本，再发 PLD。
    /// 资格判定（≥30 秒或短歌完整播完）由 AudioPlayer 完成，这里只兜底防空报。
    func reportPlaybackFinished(context: PlayReportContext, playedSeconds: Int) async {
        guard playedSeconds > 0 else { return }
        appendLedger(context: context, playedSeconds: playedSeconds)
        await enqueue(kind: "pld", context: context, playedSeconds: playedSeconds)
    }

    /// 回前台/登录恢复时触发一轮短暂重试；无到期事件则无事发生。
    func retryPending(uid: Int) async {
        guard isCurrentAccount(uid) else { return }
        await drain(uid: uid)
    }

    // MARK: - 队列与重试

    private func enqueue(kind: String, context: PlayReportContext, playedSeconds: Int) async {
        guard context.songID > 0, context.uid > 0, isCurrentAccount(context.uid) else { return }
        var pending = loadPending()
        prune(&pending, now: Date())
        pending.append(PendingUpload(
            id: UUID(), kind: kind, context: context, playedSeconds: playedSeconds,
            createdAt: Date(), attemptCount: 0, nextRetryAt: Date()
        ))
        if pending.count > maxPendingCount {
            pending = Array(pending.sorted { $0.createdAt < $1.createdAt }.suffix(maxPendingCount))
        }
        savePending(pending)
        await drain(uid: context.uid)
    }

    /// 串行发送到期事件；失败按分钟级退避（1→5→15 分钟），满 3 次或超 30 分钟丢弃。
    private func drain(uid: Int) async {
        if isDraining {
            drainRequestedUID = uid
            return
        }
        isDraining = true
        defer { isDraining = false }
        var currentUID = uid
        while true {
            await drainOnce(uid: currentUID)
            guard let next = drainRequestedUID, next != currentUID else {
                drainRequestedUID = nil
                return
            }
            drainRequestedUID = nil
            currentUID = next
        }
    }

    private func drainOnce(uid: Int) async {
        while isCurrentAccount(uid) {
            let now = Date()
            var pending = loadPending()
            prune(&pending, now: now)
            guard let event = pending
                .filter({ $0.context.uid == uid && $0.nextRetryAt <= now })
                .sorted(by: { $0.createdAt < $1.createdAt })
                .first else {
                savePending(pending)
                return
            }
            let accepted = await upload(event)
            var remaining = loadPending()
            if accepted {
                remaining.removeAll { $0.id == event.id }
            } else if let index = remaining.firstIndex(where: { $0.id == event.id }) {
                remaining[index].attemptCount += 1
                if remaining[index].attemptCount >= maxAttemptCount {
                    remaining.remove(at: index)
                } else {
                    let delays: [TimeInterval] = [60, 300, 900]
                    let delay = delays[min(remaining[index].attemptCount - 1, delays.count - 1)]
                    remaining[index].nextRetryAt = Date().addingTimeInterval(delay)
                }
            }
            savePending(remaining)
            if !accepted { return } // 本轮失败即停，避免连续撞限流；到期后由 retryPending 再触发
        }
    }

    private func prune(_ pending: inout [PendingUpload], now: Date) {
        pending.removeAll {
            now.timeIntervalSince($0.createdAt) > maxPendingAge
                || $0.attemptCount >= maxAttemptCount
        }
    }

    // MARK: - NCBL 上传

    private func upload(_ event: PendingUpload) async -> Bool {
        let context = event.context
        guard isCurrentAccount(context.uid),
              let session = sessionContext() else { return false }
        // 设备名登记只是让播放记录显示设备名，失败不能挡住听歌上报。
        await nameDeviceIfNeeded(uid: context.uid, session: session)
        guard isCurrentAccount(context.uid) else { return false }
        let timestamp = Int(Date().timeIntervalSince1970)
        let action = event.kind == "plv" ? "_plv" : "_pld"
        let payloadJSON = event.kind == "plv"
            ? plvJSON(context: context, vipType: session.vipType)
            : pldJSON(context: context, playedSeconds: event.playedSeconds, vipType: session.vipType)
        let body = "\(timestamp)\u{01}\(action)\u{01}\(payloadJSON)"
        guard let payload = NCBLCrypto.pack(
            meta: Data(session.metaJSON.utf8), body: Data(body.utf8)
        ) else { return false }

        let boundary = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let fileName = "op_\(Int.random(in: 10000...99999))_0_\(UInt32.random(in: 1...UInt32.max))"
        var multipart = Data()
        multipart.append(Data(
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\nContent-Type: multipart/form-data\r\n\r\n".utf8
        ))
        multipart.append(payload)
        multipart.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.163.com/di", forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/\(desktopVersion)",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("gzip,deflate", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("zh-CN,zh;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue(session.cookieHeader, forHTTPHeaderField: "Cookie")
        request.httpBody = multipart

        // 网络异常时同一 payload 最多重试 3 次（短间隔）；拿到响应后按业务结果判定，不再重试。
        for attempt in 1...3 {
            do {
                let (data, _) = try await Self.guardedSession.data(for: request, maxBytes: 256 << 10)
                guard isCurrentAccount(context.uid) else { return false }
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (object["code"] as? Int) == 200,
                      let dataObject = object["data"] as? [String: Any],
                      let successFiles = dataObject["successfiles"] as? [String] else {
                    return false
                }
                return successFiles.contains(fileName)
            } catch {
                if attempt == 3 { return false }
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 200_000_000)
            }
        }
        return false
    }

    // MARK: - PLV / PLD 载荷（有序 JSON，字段与桌面端日志一致）

    private func plvJSON(context: PlayReportContext, vipType: String) -> String {
        orderedJSON([
            ("mode", .string("circulation")),
            ("download", .int(0)),
            ("alg", .string("")),
            ("status", .string("front")),
            ("id", .string(String(context.songID))),
            ("bitrate", .int(bitrateKbps(context))),
            ("type", .string("song")),
            ("is_listentogether", .int(0)),
            ("source", .string(context.sourceType)),
            ("is_heart", .int(0)),
            ("resource_ratio", .string("")),
            ("resource_time", .int(max(context.totalSeconds, 0))),
            ("musiceffect_id", .string("")),
            ("app_mode", .int(2)),
            ("bitrate_level", .string(context.level)),
            ("vipType", .string(vipType)),
            ("fee", .int(normalizedFee(context.fee))),
            ("file", .int(4)),
            ("rightSource", .int(0)),
            ("sourceId", .string(String(context.sourceID))),
            ("sourcetype", .string(context.sourceType)),
            ("libra_abt", .string("")),
            ("channel", .string("netease")),
            ("curStartChannel", .string("")),
        ])
    }

    private func pldJSON(context: PlayReportContext, playedSeconds: Int, vipType: String) -> String {
        let total = max(context.totalSeconds, playedSeconds)
        let played = min(playedSeconds, total)
        return orderedJSON([
            ("mode", .string("circulation")),
            ("download", .int(0)),
            ("alg", .string("")),
            ("status", .string("front")),
            ("id", .string(String(context.songID))),
            ("time", .int(played)),
            ("type", .string("song")),
            ("is_listentogether", .int(0)),
            ("source", .string(context.sourceType)),
            ("is_heart", .int(0)),
            ("realtime", .int(played)),
            ("resource_ratio", .string("")),
            ("resource_time", .int(total)),
            ("musiceffect_id", .string("1001")),
            ("app_mode", .int(1)),
            ("lyriceffect", .string("default")),
            ("displayMode", .string("classic")),
            ("bitrate", .int(bitrateKbps(context))),
            ("bitrate_level", .string(context.level)),
            ("vipType", .string(vipType)),
            ("fee", .int(normalizedFee(context.fee))),
            ("file", .int(4)),
            ("rightSource", .int(0)),
            ("sourceId", .string(String(context.sourceID))),
            ("sourcetype", .string(context.sourceType)),
            ("end", .string("interrupt")),
            ("libra_abt", .string("")),
            ("channel", .string("netease")),
            ("curStartChannel", .string("")),
        ])
    }

    private func bitrateKbps(_ context: PlayReportContext) -> Int {
        context.bitrate > 10000 ? context.bitrate / 1000 : max(context.bitrate, 1)
    }

    private func normalizedFee(_ fee: Int) -> Int {
        [1, 4, 8].contains(fee) ? fee : 0
    }

    private enum JSONValue {
        case string(String)
        case int(Int)
    }

    private func orderedJSON(_ fields: [(String, JSONValue)]) -> String {
        let parts = fields.map { key, value -> String in
            switch value {
            case .string(let text): return "\"\(key)\":\(jsonEscaped(text))"
            case .int(let number): return "\"\(key)\":\(number)"
            }
        }
        return "{" + parts.joined(separator: ",") + "}"
    }

    private func jsonEscaped(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    // MARK: - 会话上下文（凭据只从现有登录会话读，不落盘、不进日志）

    private struct SessionContext {
        let metaJSON: String
        let cookieHeader: String
        let vipType: String
        let deviceID: String
        let deviceName: String
        let csrf: String
        let musicU: String
    }

    private func sessionContext() -> SessionContext? {
        let cookies = NeteaseAPI.bestNeteaseCookies()
            .mapValues(\.value)
        guard let musicU = cookies["MUSIC_U"], !musicU.isEmpty else { return nil }
        let cid = cookies["WNMCID"] ?? "\(randomHex(3)).\(Int(Date().timeIntervalSince1970 * 1000)).01.0"
        let resolvedDeviceID = cookies["deviceId"] ?? cookies["sDeviceId"] ?? deviceID()
        // mode 是桌面端日志里的设备名，网易云「全部播放记录」图标旁据此显示设备；
        // 为空就显示「未知」。iOS 登录会话通常没有 mode/mobilename cookie，
        // 必须给非空设备名兜底，不能再透传空字符串。
        let resolvedDeviceName = Self.deviceName(
            cookieMode: cookies["mode"], cookieMobileName: cookies["mobilename"]
        )
        let fields: [(String, String)] = [
            ("JSESSIONID-WYYY", cookies["JSESSIONID-WYYY"] ?? ""),
            ("MUSIC_U", musicU),
            ("NMTID", cookies["NMTID"] ?? ""),
            ("WEVNSM", cookies["WEVNSM"] ?? "1.0.0"),
            ("WNMCID", cid),
            ("__csrf", cookies["__csrf"] ?? ""),
            ("_iuqxldmzr_", "33"),
            ("_ntes_nnid", cookies["_ntes_nnid"] ?? ","),
            ("_ntes_nuid", cookies["_ntes_nuid"] ?? ""),
            ("appver", "\(desktopVersion).\(desktopVersionCode)"),
            ("channel", "netease"),
            ("clientSign", cookies["clientSign"] ?? ""),
            ("deviceId", resolvedDeviceID),
            ("mode", resolvedDeviceName),
            ("ntes_kaola_ad", "1"),
            ("os", "pc"),
            ("osver", "Microsoft-Windows-10-Professional-build-19045-64bit"),
        ]
        let metaJSON = orderedJSON(fields.map { ($0.0, .string($0.1)) })
        // meta 里设备名是原文；Cookie 头不能放空格/分号/非 ASCII，这类值按
        // encodeURIComponent 编码（与桌面端一致），其余字段原样发送。
        var cookieParts = fields.map { name, value in
            name == "mode" ? "\(name)=\(Self.cookieEncoded(value))" : "\(name)=\(value)"
        }
        cookieParts.insert("__remember_me=true", at: 6)
        return SessionContext(
            metaJSON: metaJSON,
            cookieHeader: cookieParts.joined(separator: "; "),
            vipType: cookies["vipType"] ?? "",
            deviceID: resolvedDeviceID,
            deviceName: resolvedDeviceName,
            csrf: cookies["__csrf"] ?? "",
            musicU: musicU
        )
    }

    /// 设备名解析：优先登录会话自带的 mode/mobilename（官方桌面端登录后写入），
    /// 去控制字符、截到 32 个 UTF-16 码元；没有可用值时退回应用名，绝不为空。
    static func deviceName(cookieMode: String?, cookieMobileName: String?) -> String {
        for raw in [cookieMode, cookieMobileName] {
            guard let raw else { continue }
            let decoded = raw.removingPercentEncoding ?? raw
            let printable = String(decoded.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0)
            }).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !printable.isEmpty else { continue }
            var units = 0
            let clipped = String(printable.prefix(while: { character in
                units += String(character).utf16.count
                return units <= 32
            })).trimmingCharacters(in: .whitespaces)
            if !clipped.isEmpty { return clipped }
        }
        return "Windows PC" // 中性兜底，与桌面端伪装口径一致，不自报第三方客户端
    }

    /// 与 encodeURIComponent 一致的编码；普通 ASCII 值原样返回。
    static func cookieEncoded(_ value: String) -> String {
        let rawAllowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        if value.allSatisfy({ rawAllowed.contains($0) }) { return value }
        var out = ""
        for byte in value.utf8 {
            let scalar = UnicodeScalar(byte)
            if byte < 128, rawAllowed.contains(Character(scalar)) {
                out.unicodeScalars.append(scalar)
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    // MARK: - 设备名登记（官方桌面端登录后调用，播放记录据此显示设备名）

    /// best-effort 登记设备名：同一账号+设备+名称成功一次就不再请求，
    /// 失败后 1 小时再试；任何失败都不影响 NCBL 上报本身。
    private func nameDeviceIfNeeded(uid: Int, session: SessionContext) async {
        let key = "\(uid)|\(session.deviceID)|\(session.deviceName)"
        let defaultsKey = "netease_play_report_named_device"
        if UserDefaults.standard.string(forKey: defaultsKey) == key { return }
        if let retryAt = deviceNamingRetryAt[key], retryAt > Date() { return }
        let named = await requestDeviceName(session: session)
        if named {
            UserDefaults.standard.set(key, forKey: defaultsKey)
            deviceNamingRetryAt.removeValue(forKey: key)
        } else {
            deviceNamingRetryAt[key] = Date().addingTimeInterval(60 * 60)
        }
    }

    private func requestDeviceName(session: SessionContext) async -> Bool {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        // header 字段与 Cookie 必须一致，设备字段和日志上传相同（mobilename 即 mode 的设备名）。
        let header: [(String, String)] = [
            ("osver", "Microsoft-Windows-10-Professional-build-19045-64bit"),
            ("deviceId", session.deviceID),
            ("os", "pc"),
            ("appver", "\(desktopVersion).\(desktopVersionCode)"),
            ("versioncode", "140"),
            ("mobilename", session.deviceName),
            ("buildver", String(nowMs / 1000)),
            ("resolution", "1920x1080"),
            ("__csrf", session.csrf),
            ("channel", "netease"),
            ("requestId", "\(nowMs)_\(String(format: "%04d", Int.random(in: 0...9999)))"),
            ("MUSIC_U", session.musicU),
        ]
        let headerJSON = orderedJSON(header.map { ($0.0, .string($0.1)) })
        let payloadJSON = "{\"deviceName\":\(jsonEscaped(session.deviceName)),\"header\":\(headerJSON),\"e_r\":false}"
        guard let params = Self.eapiEncrypt(
            path: "/eapi/deviceinfo/center/upload", json: payloadJSON
        ) else { return false }

        var request = URLRequest(
            url: URL(string: "https://interfacepc.music.163.com/eapi/deviceinfo/center/upload")!
        )
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/\(desktopVersion)",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue(
            header.map { "\(Self.cookieEncoded($0.0))=\(Self.cookieEncoded($0.1))" }
                .joined(separator: "; "),
            forHTTPHeaderField: "Cookie"
        )
        request.httpBody = Data("params=\(params)".utf8)
        guard let (data, _) = try? await Self.guardedSession.data(for: request, maxBytes: 256 << 10),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return (object["code"] as? Int) == 200
    }

    /// eapi 加密：AES-128-ECB，文本为「/api 路径-36cd479b6b5-JSON-36cd479b6b5-MD5」，
    /// 输出大写 hex。格式与桌面端一致。
    static func eapiEncrypt(path: String, json: String) -> String? {
        let apiPath = path.replacingOccurrences(of: "eapi", with: "api", range: path.range(of: "eapi"))
        let digest = md5Hex("nobody\(apiPath)use\(json)md5forencrypt")
        let text = "\(apiPath)-36cd479b6b5-\(json)-36cd479b6b5-\(digest)"
        guard let textData = text.data(using: .utf8) else { return nil }
        let keyData = Data(NeteaseAPIKeys.eapiKey.utf8)
        var out = [UInt8](repeating: 0, count: textData.count + kCCBlockSizeAES128)
        var outLen = 0
        let status = textData.withUnsafeBytes { tPtr in
            keyData.withUnsafeBytes { kPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES128),
                    CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
                    kPtr.baseAddress, kCCKeySizeAES128,
                    nil,
                    tPtr.baseAddress, textData.count,
                    &out, out.count, &outLen
                )
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(outLen).map { String(format: "%02X", $0) }.joined()
    }

    private static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func deviceID() -> String {
        let key = "netease_play_report_device_id"
        if let value = UserDefaults.standard.string(forKey: key), !value.isEmpty { return value }
        let value = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    private func randomHex(_ byteCount: Int) -> String {
        (0..<byteCount).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    private func isCurrentAccount(_ uid: Int) -> Bool {
        NeteaseAPI.shared.isLoggedIn() && NeteaseAPI.shared.savedUID == uid
    }

    // MARK: - 持久化（原子写入）

    private var pendingURL: URL {
        supportDirectory.appendingPathComponent("pending-ncbl-uploads.json")
    }

    private func loadPending() -> [PendingUpload] {
        guard let data = try? Data(contentsOf: pendingURL),
              let events = try? JSONDecoder().decode([PendingUpload].self, from: data) else { return [] }
        return events
    }

    private func savePending(_ events: [PendingUpload]) {
        guard let data = try? JSONEncoder().encode(events) else { return }
        try? data.write(to: pendingURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func ledgerURL(uid: Int) -> URL {
        supportDirectory.appendingPathComponent("play-ledger-\(uid).json")
    }

    /// P5:账本读写串行后台队列。原实现在 MainActor 上同步
    /// 读-改-写整份最多 5000 条 JSON,切歌结算时卡主线程;
    /// 移到串行队列后追加顺序与调用顺序一致、不丢条目,
    /// clearLedger 也排同一队列,清后不被在途追加写回。
    private nonisolated static let ledgerQueue = DispatchQueue(
        label: "bobo.play-ledger", qos: .utility)

    private func appendLedger(context: PlayReportContext, playedSeconds: Int) {
        let url = ledgerURL(uid: context.uid)
        let entry = LedgerEntry(
            songID: context.songID, songName: context.songName, artist: context.artist,
            startedAt: context.startedAt, playedSeconds: playedSeconds,
            totalSeconds: max(context.totalSeconds, playedSeconds), sourceID: context.sourceID
        )
        let limit = maxLedgerEntries
        Self.ledgerQueue.async {
            var entries: [LedgerEntry] = []
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([LedgerEntry].self, from: data) {
                entries = decoded
            }
            entries.append(entry)
            if entries.count > limit {
                entries = Array(entries.suffix(limit))
            }
            guard let data = try? JSONEncoder().encode(entries) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// 旧 weblog 待上报队列直接丢弃不补发（异常数据补发只会再被清理）。
    /// 退出登录清该账号待重试上报（账本普通退出保留，
    /// 清缓存时由 clearLedger 删）。
    func clearPending(uid: Int) {
        savePending(loadPending().filter { $0.context.uid != uid })
        deviceNamingRetryAt = deviceNamingRetryAt.filter {
            !$0.key.hasPrefix("\(uid)|")
        }
    }

    func clearLedger(uid: Int) {
        // 与追加同一串行队列:排在删除前的追加先落盘后被删,
        // 删除后不再有旧追加把账本写回。
        let url = ledgerURL(uid: uid)
        Self.ledgerQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func discardLegacyWeblogQueue() {
        let legacyURL = supportDirectory.appendingPathComponent("pending-play-events.json")
        try? FileManager.default.removeItem(at: legacyURL)
        UserDefaults.standard.removeObject(forKey: "netease_pending_play_history_events")
    }
}

import Foundation
import CryptoKit
import SwiftUI

/// 歌词/封面备用服务器全量同步（App 侧）。
///
/// 佬定版：不接音源；全部歌词与 520 封面永久只放备用服务器
/// （InstaBox），打开 App 先本地缓存显示，后台自动从备服务器
/// 全量同步。流量（蜂窝）与 WiFi 都全量，不做网络区分、不因
/// isExpensive/isConstrained 跳过（session 显式允许昂贵/受限
/// 网络；系统低数据模式的硬限制不在 App 控制内）。
///
/// 流程：sync-list（只发歌曲元数据，绝不上传网易云凭据）
/// → diff（本地 hash 清单）→ 分批下歌词（单批 ≤500）
/// + 缺失/变更 520 封面进现有 Covers 目录（沿用带 param 的
/// sized URL 作 key，同 coverUrl 去重）。当前播放与邻近优先，
/// 其余按歌单顺序全量照常。
///
/// 备服务器空闲会暂停、唤醒慢、免费档冷却可能 5–20 分钟不可达：
/// 首请求超时 60 秒，失败静默、下次打开/刷新重试，
/// 绝不阻塞界面、不弹错误、不影响播放与显示。
@MainActor
final class LibrarySyncService: ObservableObject {
    static let shared = LibrarySyncService()

    /// 统一域名网关：library 路径由网关分流到备用机（InstaBox）。
    /// 网关不可达时直连旧备用；歌词/封面库只放备用机，绝不走旧主力。
    /// 域名单一定义在 BackendService（体检38），此处只引用。
    nonisolated static var baseURL: URL { BackendService.gatewayBaseURL }
    /// 旧备用直连（library fallback，只认备用机）。
    nonisolated static var backupBaseURL: URL {
        BackendService.legacyBackupBaseURL
    }
    /// library 候选顺序：网关 → 旧备用。
    nonisolated static var candidateBaseURLs: [URL] {
        [baseURL, backupBaseURL]
    }

    /// 佬的网易云 uid:只有他的歌词封面存 InstaBox 服务器,
    /// 其他账号只本地缓存,绝不调 library 后端(佬 2026-12-31 定)。
    nonisolated static let ownerUID = 410501829
    /// 设置「缓存歌词与封面」开关存储键(默认开)。
    nonisolated static let cacheEnabledKey = "bobo_cache_lyrics_cover"

    /// 三路模式:佬开=服务器同步;别人开=只本地缓存;关=不全量。
    enum CacheMode: Equatable {
        case ownerSync
        case localOnly
        case off
    }

    nonisolated static func cacheMode(uid: Int, enabled: Bool) -> CacheMode {
        guard enabled else { return .off }
        return uid == ownerUID ? .ownerSync : .localOnly
    }

    /// 当前模式:开关默认开;uid 取已保存登录 uid(未保存按非 owner,
    /// 宁可不碰后端也不误发别人歌单)。
    nonisolated static var currentMode: CacheMode {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: cacheEnabledKey) as? Bool ?? true
        return cacheMode(uid: defaults.integer(forKey: "netease_uid"),
                         enabled: enabled)
    }

    @Published private(set) var mode: CacheMode = .localOnly
    @Published private(set) var syncedLyricsCount = 0
    @Published private(set) var syncedCoversCount = 0
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var isSyncing = false

    /// 设置页一行状态文案:本地进度与服务器备份进度分开写。
    var statusLine: String {
        let local = "本地歌词 \(syncedLyricsCount) 首 · 本地封面 \(syncedCoversCount) 张"
        if isSyncing { return "\(local) · 服务器备份中" }
        guard let lastSyncDate else { return "\(local) · 服务器尚未备份" }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return "\(local) · 服务器备份 \(formatter.string(from: lastSyncDate))"
    }

    /// 非 owner 本地缓存进度文案(不涉及服务器)。
    var localStatusLine: String {
        "本地封面 \(syncedCoversCount) 张"
    }

    // MARK: - 本地清单与歌词存储

    /// 本地 hash 清单：歌词 songId→hash、520 封面 coverKey→hash。
    /// diff 时整表发给服务器比对；下载成功后更新并原子落盘。
    private struct Manifest: Codable {
        var lyrics: [String: String] = [:]
        var covers: [String: String] = [:]
    }

    /// 单首同步歌词落盘格式：hash 与服务器 override 标记随正文保存，
    /// 读取顺序 本地同步（override 优先）→ 网易云直连 → LRCLIB。
    struct LyricEntry: Codable {
        var hash: String
        var text: String
        var override: Bool
    }

    private var manifest = Manifest()
    private var manifestLoaded = false
    private var pendingSync: (songs: [NeteaseSong], currentSongID: Int?)?
    /// 同步代次：退出登录递增作废在途同步，不再以旧账号发请求。
    private var syncGeneration = 0
    /// 在途同步/本地补齐任务句柄：退出/清缓存时真正取消，
    /// 不只靠代次在轮次之间拦截（在途一轮会继续下载写回）。
    private var syncTask: Task<Void, Never>?
    private var fillTask: Task<Void, Never>?

    /// 写盘代次镜像（nonisolated，detached 写盘可查）：与
    /// syncGeneration 同步递增。清缓存前发起的清单/歌词写盘
    /// 在真正落盘前复查代次，旧代次放弃，不把已清数据写回；
    /// 在途同步清后才发起的写盘带旧代次，同样被拒。
    private final class WriteGenerationState: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func current() -> Int {
            lock.lock(); defer { lock.unlock() }
            return value
        }
        func bump() {
            lock.lock(); defer { lock.unlock() }
            value += 1
        }
    }
    private nonisolated static let writeGeneration = WriteGenerationState()

    private func bumpSyncGeneration() {
        syncGeneration += 1
        Self.writeGeneration.bump()
    }

    func cancelSyncForLogout() {
        bumpSyncGeneration()
        pendingSync = nil
        syncTask?.cancel()
        syncTask = nil
        fillTask?.cancel()
        fillTask = nil
        isSyncing = false
        isFillingLocalCovers = false
        mode = .localOnly
    }
    private var lastAttemptDate: Date?
    private var lastFingerprint: String?
    private var lastSuccessFingerprint: String?
    private var lastSuccessDate: Date?
    /// 已成功发过 sync-list 的清单指纹：列表未变时续跑轮次跳过
    /// sync-list（限流 10 次/分钟/IP），只重跑 diff 续补。
    private var lastSyncListFingerprint: String?

    private nonisolated static let countsKey = "bobo_library_sync_counts"
    private nonisolated static let lastSyncKey = "bobo_library_sync_last_at"

    private init() {
        let defaults = UserDefaults.standard
        if let counts = defaults.array(forKey: Self.countsKey) as? [Int],
           counts.count == 2 {
            syncedLyricsCount = counts[0]
            syncedCoversCount = counts[1]
        }
        let last = defaults.double(forKey: Self.lastSyncKey)
        if last > 0 { lastSyncDate = Date(timeIntervalSince1970: last) }
    }

    private nonisolated static var syncDirectory: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base
            .appendingPathComponent("BOBOMusic", isDirectory: true)
            .appendingPathComponent("LibrarySync", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        PersistentLibraryCache.excludeFromBackup(url)
        return url
    }

    private nonisolated static var lyricsDirectory: URL {
        let url = syncDirectory.appendingPathComponent("Lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    private func loadManifestIfNeeded() {
        guard !manifestLoaded else { return }
        manifestLoaded = true
        let url = Self.syncDirectory.appendingPathComponent("manifest.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(Manifest.self, from: data) {
            manifest = decoded
        }
    }

    private func saveManifest(generation: Int? = nil) {
        let snapshot = manifest
        let expected = generation ?? syncGeneration
        Task.detached(priority: .utility) {
            // 落盘前复查代次：清缓存/退出后旧清单不写回
            // （syncDirectory 访问会重建目录，须在复查之后）。
            guard Self.writeGeneration.current() == expected,
                  let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(
                to: Self.syncDirectory.appendingPathComponent("manifest.json"),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// 空歌词判定：纯空白/换行视为无内容，不落盘、不记清单。
    private nonisolated static func isEmptyLyricText(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 读取本地同步歌词（无则 nil，调用方继续网易云/LRCLIB）。
    func localLyrics(songID: Int) async -> LyricEntry? {
        let url = Self.lyricsDirectory
            .appendingPathComponent("\(songID).json")
        let entry = await Task.detached(priority: .utility) { () -> LyricEntry? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(LyricEntry.self, from: data)
        }.value
        guard let entry else { return nil }
        guard !Self.isEmptyLyricText(entry.text) else {
            // 存量空歌词自愈：删文件并摘掉清单记录，下次同步可
            // 重下；本次按无本地歌词继续走网易云/LRCLIB。
            loadManifestIfNeeded()
            if manifest.lyrics.removeValue(forKey: String(songID)) != nil {
                saveManifest()
            }
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: url)
            }
            return nil
        }
        return entry
    }

    /// 非 owner 开缓存时:网易云歌词只落本地,不进任何服务器。
    func saveLocalLyrics(songID: Int, text: String) {
        guard Self.currentMode == .localOnly,
              !Self.isEmptyLyricText(text) else { return }
        saveLyricEntry(
            LyricEntry(hash: Self.sha1Hex(Data(text.utf8)),
                       text: text, override: false),
            songID: songID)
    }

    private func saveLyricEntry(_ entry: LyricEntry, songID: Int,
                                generation: Int? = nil) {
        // 空文本不落盘（调用方亦不记清单），防空歌词占位后
        // hash 与服务器一致、永远不再重下。
        guard !Self.isEmptyLyricText(entry.text) else { return }
        let expected = generation ?? syncGeneration
        Task.detached(priority: .utility) {
            // 落盘前复查代次：清缓存/退出后旧歌词不写回
            // （lyricsDirectory 访问会重建目录，须在复查之后）。
            guard Self.writeGeneration.current() == expected,
                  let data = try? JSONEncoder().encode(entry) else { return }
            let url = Self.lyricsDirectory
                .appendingPathComponent("\(songID).json")
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// 退出并清除缓存后重置状态（文件已由 PersistentLibraryCache.clear 删除）。
    /// 先取消在途同步/补齐并递增代次：在途一轮的下载、清单与
    /// 计数写回全部作废，清完不被后台下回来。
    func resetAfterClear() {
        bumpSyncGeneration()
        pendingSync = nil
        syncTask?.cancel()
        syncTask = nil
        fillTask?.cancel()
        fillTask = nil
        isSyncing = false
        isFillingLocalCovers = false
        manifest = Manifest()
        manifestLoaded = true
        syncedLyricsCount = 0
        syncedCoversCount = 0
        lastSyncDate = nil
        lastFingerprint = nil
        lastAttemptDate = nil
        lastSuccessFingerprint = nil
        lastSuccessDate = nil
        lastSyncListFingerprint = nil
        persistStatus()
    }

    private func persistStatus() {
        let defaults = UserDefaults.standard
        defaults.set([syncedLyricsCount, syncedCoversCount],
                     forKey: Self.countsKey)
        if let lastSyncDate {
            defaults.set(lastSyncDate.timeIntervalSince1970,
                         forKey: Self.lastSyncKey)
        } else {
            defaults.removeObject(forKey: Self.lastSyncKey)
        }
    }

    // MARK: - coverKey 与备服封面 URL

    /// coverKey = sha1(coverUrl) 前 16 位十六进制（与服务器契约一致）。
    nonisolated static func coverKey(for coverUrl: String) -> String {
        Insecure.SHA1.hash(data: Data(coverUrl.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
            .prefix(16)
            .description
    }

    /// 封面直链（520 同步图 / 800 中心展示图）：先统一域名网关。
    nonisolated static func backupCoverURLString(
        coverUrl: String, pixelSize: Int
    ) -> String {
        coverURLString(base: baseURL, coverUrl: coverUrl, pixelSize: pixelSize)
    }

    /// 封面候选直链顺序：网关 → 旧备用（library 只认备用，不走旧主力）。
    nonisolated static func coverURLStrings(
        coverUrl: String, pixelSize: Int
    ) -> [String] {
        // 非 owner 同步模式绝不碰封面后端,调用方回退网易云 CDN。
        guard currentMode == .ownerSync else { return [] }
        return candidateBaseURLs.map {
            coverURLString(base: $0, coverUrl: coverUrl, pixelSize: pixelSize)
        }
    }

    nonisolated private static func coverURLString(
        base: URL, coverUrl: String, pixelSize: Int
    ) -> String {
        "\(base.absoluteString)/api/v1/library/covers/\(pixelSize)/\(coverKey(for: coverUrl)).jpg"
    }

    nonisolated private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    nonisolated private static func sha1Hex(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: - 同步入口

    /// App 打开（本地缓存 apply）/喜欢列表刷新后调用：后台全量同步，
    /// 不阻塞、不弹错误。同清单 10 分钟内成功过则跳过重复全量比对；
    /// 同步进行中又来新清单则记下、跑完补跑最新一份。
    func sync(songs: [NeteaseSong], currentSongID: Int?, uid: Int) {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(
            forKey: Self.cacheEnabledKey) as? Bool ?? true
        mode = Self.cacheMode(uid: uid, enabled: enabled)
        // 关=不全量只播放临时,什么都不补。
        guard mode != .off else { return }
        if mode == .localOnly {
            // 别人开=只本地缓存:封面手机直连网易云后台补齐
            // (已有不重下),绝不调后端、不发歌单。
            fillLocalCovers(songs: songs, currentSongID: currentSongID)
            return
        }
        guard !songs.isEmpty else { return }
        if isSyncing {
            pendingSync = (songs, currentSongID)
            return
        }
        let fingerprint = Self.fingerprint(of: songs)
        let now = Date()
        if fingerprint == lastSuccessFingerprint,
           let lastSuccessDate,
           now.timeIntervalSince(lastSuccessDate) < 600 {
            return
        }
        // 失败后 60 秒内同清单不反复敲备服务器（唤醒/冷却期）；
        // 清单变化（刷新出新歌）不受此限。
        if fingerprint == lastFingerprint,
           let lastAttemptDate,
           now.timeIntervalSince(lastAttemptDate) < 60 {
            return
        }
        lastFingerprint = fingerprint
        lastAttemptDate = now
        isSyncing = true
        let generation = syncGeneration
        syncTask = Task { @MainActor in
            // 只全量同步一次，之后靠 hash diff 只补新增/变更/缺失。
            // 首次后端抓 5000 首需一段时间：本次打开期间约每 60 秒
            // 重跑 diff 续补新抓好的项直到补齐；关掉下次打开继续。
            // 续跑轮次列表未变跳过 sync-list，撞限流静默退避。
            var round = 0
            while generation == syncGeneration {
                round += 1
                let outcome = await runSync(
                    songs: songs, currentSongID: currentSongID,
                    fingerprint: fingerprint, generation: generation)
                if outcome.complete || round >= 120 { break }
                // 无进展且服务器无 pending（永久缺失/失败）时停，
                // 不每分钟空转；下次打开再试。
                if outcome.progress == 0 && outcome.pending == 0 { break }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                if pendingSync != nil { break } // 有新清单，交给补跑
            }
            // 只清自己这一代的状态：被取消后若已有新同步在跑，
            // 旧任务收尾不许把新任务的 isSyncing/句柄清掉。
            if generation == syncGeneration {
                isSyncing = false
                syncTask = nil
            }
            if generation == syncGeneration,
               let pending = pendingSync {
                pendingSync = nil
                sync(songs: pending.songs,
                     currentSongID: pending.currentSongID, uid: uid)
            }
        }
    }

    private var isFillingLocalCovers = false

    /// 本地封面后台补齐:正在播/邻近优先,其余后台补,
    /// 已有文件不重下(downloadCovers 只下缺失)。
    private func fillLocalCovers(songs: [NeteaseSong], currentSongID: Int?) {
        guard !songs.isEmpty, !isFillingLocalCovers else { return }
        isFillingLocalCovers = true
        let generation = syncGeneration
        fillTask = Task { @MainActor in
            loadManifestIfNeeded()
            let ordered = Self.prioritized(songs, currentSongID: currentSongID)
            _ = await downloadCovers(
                orderedSongs: ordered, specifiedKeys: [], serverHashes: [:],
                generation: generation)
            // 清缓存/退出后收尾不写回计数与清单。
            guard generation == syncGeneration else { return }
            let coverKeys = Set(songs.map { Self.coverKey(for: $0.albumCoverUrl) })
            syncedCoversCount = manifest.covers.keys
                .filter { coverKeys.contains($0) }.count
            persistStatus()
            saveManifest(generation: generation)
            isFillingLocalCovers = false
            fillTask = nil
        }
    }

    private nonisolated static func fingerprint(of songs: [NeteaseSong]) -> String {
        var hasher = SHA256()
        for song in songs {
            hasher.update(data: Data("\(song.id)|\(song.albumCoverUrl);".utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 优先级排序：当前播放第一，其后按距当前在歌单中的位置由近到远
    /// （同距先后面再前面，顺着播放方向），无当前歌曲时按歌单顺序。
    nonisolated static func prioritized(
        _ songs: [NeteaseSong], currentSongID: Int?
    ) -> [NeteaseSong] {
        guard let currentSongID,
              let center = songs.firstIndex(where: { $0.id == currentSongID })
        else { return songs }
        return songs.enumerated().sorted { lhs, rhs in
            let ld = abs(lhs.offset - center)
            let rd = abs(rhs.offset - center)
            if ld != rd { return ld < rd }
            return lhs.offset > rhs.offset
        }.map(\.element)
    }

    // MARK: - 同步流程

    private struct SyncOutcome {
        var complete: Bool
        var progress: Int
        var pending: Int
    }

    private func runSync(
        songs: [NeteaseSong], currentSongID: Int?, fingerprint: String,
        generation: Int
    ) async -> SyncOutcome {
        // 代次已变（退出/清缓存）即整轮作废，不再发请求/写回。
        let aborted = SyncOutcome(complete: false, progress: 0, pending: 0)
        guard generation == syncGeneration else { return aborted }
        loadManifestIfNeeded()
        await purgeEmptyLyricsIfNeeded(generation: generation)
        guard generation == syncGeneration else { return aborted }
        let ordered = Self.prioritized(songs, currentSongID: currentSongID)

        // 1) sync-list：只发元数据，绝不带网易云 cookie/凭据
        //    （专用 session 无 cookie 存储，见 makeSession）。
        let listPayload: [String: Any] = [
            "uid": Self.ownerUID,
            "songs": songs.map { song in
                [
                    "id": song.id,
                    "name": song.name,
                    "artist": song.artist,
                    "album": song.albumName,
                    "albumId": song.albumId,
                    "coverUrl": song.albumCoverUrl,
                    "durationSec": song.durationSeconds.map { Int($0.rounded()) } ?? 0
                ] as [String: Any]
            }
        ]
        if fingerprint != lastSyncListFingerprint {
            guard await postJSON(path: "/api/v1/library/sync-list",
                                 payload: listPayload) != nil else {
                // 备服务器不可达/撞限流：静默退避，下轮/下次打开重试。
                return SyncOutcome(complete: false, progress: 0, pending: 1)
            }
            guard generation == syncGeneration else { return aborted }
            lastSyncListFingerprint = fingerprint
        }

        // 2) diff：本地 hash 清单换缺失/变更清单（容错解析多种形状）。
        let diffPayload: [String: Any] = [
            "uid": Self.ownerUID,
            "lyrics": manifest.lyrics,
            "covers520": manifest.covers
        ]
        guard let diffJSON = await postJSON(
            path: "/api/v1/library/diff", payload: diffPayload) else {
            return SyncOutcome(complete: false, progress: 0, pending: 1)
        }
        guard generation == syncGeneration else { return aborted }
        let diff = Self.parseDiff(diffJSON,
                                  localLyrics: manifest.lyrics,
                                  localCovers: manifest.covers)

        // 3) 歌词：diff 指定优先；diff 形状不可识别时退回
        //    「本地清单没有的全部」（服务器 bundle 只回它有的）。
        let neededLyricIDs: [Int]
        if let specified = diff.lyricIDs {
            let wanted = Set(specified)
            neededLyricIDs = ordered.map(\.id).filter { wanted.contains($0) }
        } else {
            neededLyricIDs = ordered.map(\.id)
                .filter { manifest.lyrics[String($0)] == nil }
        }
        let lyricsProgress = await downloadLyrics(
            ids: neededLyricIDs, serverHashes: diff.serverLyricHashes,
            generation: generation)
        guard generation == syncGeneration else { return aborted }

        // 4) 520 封面全量：diff 指定 ∪ 本地文件缺失（被 LRU 淘汰的
        //    即使 hash 在清单里也要补回），同 coverUrl 去重，
        //    当前/邻近优先。流量与 WiFi 同样全量。
        let (coversWanted, coversProgress) = await downloadCovers(
            orderedSongs: ordered,
            specifiedKeys: diff.coverKeys,
            serverHashes: diff.serverCoverHashes,
            generation: generation)
        // 清缓存/退出后不写回计数、成功指纹与清单。
        guard generation == syncGeneration else { return aborted }

        // 5) 状态落盘：计数只算当前歌单内的已同步项。
        let songIDs = Set(songs.map { String($0.id) })
        syncedLyricsCount = manifest.lyrics.keys
            .filter { songIDs.contains($0) }.count
        let coverKeys = Set(songs.map { Self.coverKey(for: $0.albumCoverUrl) })
        syncedCoversCount = manifest.covers.keys
            .filter { coverKeys.contains($0) }.count
        lastSyncDate = Date()
        lastSuccessFingerprint = fingerprint
        lastSuccessDate = lastSyncDate
        persistStatus()
        saveManifest(generation: generation)
        PersistentLibraryCache.trimCoverCacheIfNeeded()
        // 补齐判定：diff 无待下歌词/封面、服务器无 pending，
        // 且本地文件缺失的封面也已补回（coversWanted 为本轮应下数，
        // 进度不足说明有失败/未抓好，60 秒后 diff 续补）。
        let lyricsRemaining = neededLyricIDs
            .filter { manifest.lyrics[String($0)] == nil }.count
        let complete = lyricsRemaining == 0
            && coversProgress >= coversWanted
            && diff.pendingCount == 0
        return SyncOutcome(
            complete: complete,
            progress: lyricsProgress + coversProgress,
            pending: diff.pendingCount + lyricsRemaining
                + max(0, coversWanted - coversProgress))
    }

    /// 一次性清理存量空歌词：删空文本文件并摘清单记录，让这些
    /// 歌在后续同步中重新进入待下清单；清单有记录但文件已缺失
    /// 的一并摘除重下。新版本不再记录空歌词，故只扫一次。
    private func purgeEmptyLyricsIfNeeded(generation: Int) async {
        let flagKey = "bobo_library_sync_empty_lyrics_purged_v1"
        guard !UserDefaults.standard.bool(forKey: flagKey) else { return }
        let directory = Self.lyricsDirectory
        let existingIDs: Set<Int> = await Task.detached(priority: .utility) {
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? []
            var ids = Set<Int>()
            for url in urls where url.pathExtension == "json" {
                guard let id = Int(url.deletingPathExtension().lastPathComponent)
                else { continue }
                if let data = try? Data(contentsOf: url),
                   let entry = try? JSONDecoder().decode(LyricEntry.self, from: data),
                   Self.isEmptyLyricText(entry.text) {
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                ids.insert(id)
            }
            return ids
        }.value
        guard generation == syncGeneration else { return }
        var changed = false
        for key in Array(manifest.lyrics.keys) {
            if let id = Int(key), !existingIDs.contains(id) {
                manifest.lyrics[key] = nil
                changed = true
            }
        }
        if changed { saveManifest(generation: generation) }
        UserDefaults.standard.set(true, forKey: flagKey)
    }

    /// 返回本轮实际落盘歌词数（变更重下也计进度）。
    private func downloadLyrics(
        ids: [Int], serverHashes: [String: String], generation: Int
    ) async -> Int {
        guard !ids.isEmpty else { return 0 }
        var downloaded = 0
        var index = 0
        while index < ids.count {
            guard generation == syncGeneration else { return downloaded }
            let batch = Array(ids[index..<min(index + 500, ids.count)])
            index += batch.count
            guard let json = await postJSON(
                path: "/api/v1/library/lyrics/bundle",
                payload: ["uid": Self.ownerUID, "ids": batch],
                maxBytes: 16 << 20) else {
                continue // 单批失败不拖垮整轮，下次同步再补
            }
            guard generation == syncGeneration else { return downloaded }
            // 空文本不落盘、不记 manifest、不计进度：服务器后续
            // 补上歌词后下次同步仍能下到，不被空 hash 挡住。
            for entry in Self.parseLyricBundle(json)
            where !Self.isEmptyLyricText(entry.text) {
                downloaded += 1
                let hash = entry.hash
                    ?? serverHashes[String(entry.id)]
                    ?? Self.sha1Hex(Data(entry.text.utf8))
                saveLyricEntry(
                    LyricEntry(hash: hash, text: entry.text,
                               override: entry.override),
                    songID: entry.id, generation: generation)
                manifest.lyrics[String(entry.id)] = hash
            }
            saveManifest(generation: generation)
        }
        return downloaded
    }

    /// 返回（本轮应下载封面数，实际落盘数），比对判补齐。
    private func downloadCovers(
        orderedSongs: [NeteaseSong],
        specifiedKeys: Set<String>?,
        serverHashes: [String: String],
        generation: Int
    ) async -> (Int, Int) {
        // 同 coverUrl 去重，保留最高优先级（最靠前）的一份。
        var seen = Set<String>()
        var candidates: [(coverUrl: String, coverKey: String)] = []
        for song in orderedSongs where !song.albumCoverUrl.isEmpty {
            let key = Self.coverKey(for: song.albumCoverUrl)
            guard seen.insert(key).inserted else { continue }
            candidates.append((song.albumCoverUrl, key))
        }

        // 本地文件缺失判定（与现有 Covers 目录同一 key 映射）。
        var missingKeys = Set<String>()
        await withTaskGroup(of: [String].self) { group in
            let chunkSize = 100
            for start in stride(from: 0, to: candidates.count, by: chunkSize) {
                let chunk = Array(
                    candidates[start..<min(start + chunkSize, candidates.count)])
                group.addTask {
                    var missing: [String] = []
                    for item in chunk {
                        let sizedKey = CoverCache.shared.sizedCoverURL(
                            for: item.coverUrl, pixelSize: 520)
                        if !(await PersistentLibraryCache.hasCoverData(for: sizedKey)) {
                            missing.append(item.coverKey)
                        }
                    }
                    return missing
                }
            }
            for await chunk in group { missingKeys.formUnion(chunk) }
        }
        guard generation == syncGeneration else { return (0, 0) }

        let wanted: Set<String>
        if let specifiedKeys {
            wanted = specifiedKeys.union(missingKeys)
        } else {
            // diff 形状不可识别：本地缺文件或清单无 hash 的全部补。
            wanted = missingKeys.union(
                candidates.map(\.coverKey)
                    .filter { manifest.covers[$0] == nil })
        }
        let queue = candidates.filter { wanted.contains($0.coverKey) }
        guard !queue.isEmpty else { return (0, 0) }

        // 6 路并发全量下载（流量/WiFi 一致），单张失败跳过下次补。
        var downloaded = 0
        var index = 0
        while index < queue.count {
            guard generation == syncGeneration else {
                return (queue.count, downloaded)
            }
            let batch = Array(queue[index..<min(index + 6, queue.count)])
            index += batch.count
            let results: [(String, String)] = await withTaskGroup(
                of: (String, String)?.self
            ) { group in
                for item in batch {
                    group.addTask {
                        await Self.downloadCover(item, serverHashes: serverHashes)
                    }
                }
                var collected: [(String, String)] = []
                for await result in group {
                    if let result { collected.append(result) }
                }
                return collected
            }
            // 清缓存/退出后本批结果不记清单、不写回。
            guard generation == syncGeneration else {
                return (queue.count, downloaded)
            }
            downloaded += results.count
            for (coverKey, hash) in results {
                manifest.covers[coverKey] = hash
            }
            if !results.isEmpty { saveManifest(generation: generation) }
        }
        return (queue.count, downloaded)
    }

    /// 下载单张 520 封面并写入现有 Covers 目录；返回 (coverKey, hash)。
    private nonisolated static func downloadCover(
        _ item: (coverUrl: String, coverKey: String),
        serverHashes: [String: String]
    ) async -> (String, String)? {
        // 混合最快版:手机直连网易云 CDN 优先,不等 InstaBox;
        // 直连失败才试服务器封面(coverURLStrings 已按 owner 门禁)。
        var data: Data?
        let directKey = CoverCache.shared.sizedCoverURL(
            for: item.coverUrl, pixelSize: 520)
        if let directURL = URL(string: directKey),
           let downloaded = await getData(url: directURL, timeout: 15),
           isImageData(downloaded) {
            data = downloaded
        }
        if data == nil {
        for (index, urlString) in coverURLStrings(
            coverUrl: item.coverUrl, pixelSize: 520).enumerated() {
            guard let url = URL(string: urlString) else { continue }
            if let downloaded = await getData(
                url: url, timeout: index == 0 ? 15 : 60),
               isImageData(downloaded) {
                data = downloaded
                break
            }
        }
        }
        guard let data else { return nil }
        // 退出/清缓存取消后不落盘：saveCoverData 在调用时才捕获
        // Persistent 代次，清后调用会以新代次把封面写回来。
        guard !Task.isCancelled else { return nil }
        let sizedKey = CoverCache.shared.sizedCoverURL(
            for: item.coverUrl, pixelSize: 520)
        await PersistentLibraryCache.saveCoverData(data, for: sizedKey)
        return (item.coverKey, serverHashes[item.coverKey] ?? sha256Hex(data))
    }

    private nonisolated static func isImageData(_ data: Data) -> Bool {
        guard data.count > 3 else { return false }
        let head = [UInt8](data.prefix(3))
        // JPEG FF D8 FF / PNG 89 50 4E
        return (head[0] == 0xFF && head[1] == 0xD8)
            || (head[0] == 0x89 && head[1] == 0x50 && head[2] == 0x4E)
    }

    // MARK: - 网络（专用 session：无 cookie、不带任何凭据）

    /// 流量全量：显式允许昂贵（蜂窝）与受限（低数据模式）网络，
    /// 不自行加节流。首请求给足 60 秒等备服务器唤醒。
    private nonisolated static func makeSession() -> GuardedSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 180
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.waitsForConnectivity = false
        // 重定向只许 library 候选域名互跳或网易云 CDN 封面。
        return GuardedSession(configuration: configuration) { _, to in
            candidateBaseURLs.compactMap(\.host)
                .contains(to.host?.lowercased() ?? "")
                || URLPolicy.host(to, isUnder: "music.126.net")
        }
    }

    private nonisolated static let session = makeSession()

    /// POST JSON：网关优先、旧备用兜底（library 只认备用，不走旧主力）。
    /// 非 2xx/传输失败/非 JSON 换下一个候选，全失败 nil（静默容错）。
    /// 网关短超时（15 秒）不拖同步，备用给足 60 秒等唤醒。
    private func postJSON(path: String, payload: [String: Any],
                          maxBytes: Int = 4 << 20) async -> Any? {
        guard let body = try? JSONSerialization.data(withJSONObject: payload)
        else { return nil }
        for (index, base) in Self.candidateBaseURLs.enumerated() {
            guard let url = URL(string: base.absoluteString + path)
            else { continue }
            var request = URLRequest(
                url: url, timeoutInterval: index == 0 ? 15 : 60)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue(
                "application/json", forHTTPHeaderField: "Content-Type")
            // 配对码头：门禁在 PairingCodeStore 内（佬 uid +
            // library 域名/路径才带，没存不带）。
            PairingCodeStore.applyToken(to: &request)
            guard let (data, response) = try? await Self.session.data(
                    for: request, maxBytes: maxBytes),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !data.isEmpty,
                  let json = try? JSONSerialization.jsonObject(with: data)
            else { continue }
            return json
        }
        return nil
    }

    private nonisolated static func getData(
        url: URL, timeout: TimeInterval = 60
    ) async -> Data? {
        var request = URLRequest(url: url.httpsUpgradedForNeteaseCDN, timeoutInterval: timeout)
        // 同一入口也下网易云 CDN 直连封面：applyToken 门禁只认
        // library 域名/路径，CDN 请求不会带配对码头。
        PairingCodeStore.applyToken(to: &request)
        guard let (data, response) = try? await session.data(
                    for: request, maxBytes: 4 << 20),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else { return nil }
        return data
    }

    // MARK: - 容错解析（后端先小批实测，形状可能调整）

    struct DiffResult {
        /// nil = 形状不可识别，调用方退回本地缺失判定。
        var lyricIDs: Set<Int>?
        var coverKeys: Set<String>?
        var serverLyricHashes: [String: String] = [:]
        var serverCoverHashes: [String: String] = [:]
        /// 服务器还在抓取中的数量（pending.lyrics/covers520）。
        var pendingCount: Int = 0
    }

    /// 解析 diff 返回，兼容多种形状：
    /// - {lyricsMissing:[id], coversMissing:[coverKey], ...Changed 同理}
    /// - {missing:{lyrics:[...],covers:[...]}, changed:{...}}
    /// - {lyrics:[id...], covers520:[coverKey...]}
    /// - {lyrics:{id:hash}, covers520:{coverKey:hash}}（服务器全表 hash，
    ///   本地比对出缺失/变更，并留 hash 供下载后入清单）
    /// - 以上任意再包一层 {data:{...}} / {result:{...}}
    nonisolated static func parseDiff(
        _ json: Any,
        localLyrics: [String: String],
        localCovers: [String: String]
    ) -> DiffResult {
        var result = DiffResult()
        guard let root = unwrap(json) else { return result }

        var lyricIDs = Set<Int>()
        var coverKeys = Set<String>()
        var sawLyrics = false
        var sawCovers = false

        func absorb(container: [String: Any]) {
            for key in ["lyricsMissing", "missingLyrics", "lyricsChanged",
                        "changedLyrics", "lyricsToDownload", "lyricIds",
                        "lyricIDs"] {
                if let ids = intArray(container[key]) {
                    lyricIDs.formUnion(ids); sawLyrics = true
                }
            }
            for key in ["coversMissing", "missingCovers", "coversChanged",
                        "changedCovers", "coversToDownload", "coverKeys",
                        "covers520Missing", "missingCovers520"] {
                if let keys = stringArray(container[key]) {
                    coverKeys.formUnion(keys); sawCovers = true
                }
            }
            // lyrics / covers520 本体：数组=待下清单，字典=服务器 hash 全表。
            if let ids = intArray(container["lyrics"]) {
                lyricIDs.formUnion(ids); sawLyrics = true
            } else if let hashes = stringDict(container["lyrics"]) {
                result.serverLyricHashes = hashes
                for (id, hash) in hashes where localLyrics[id] != hash {
                    if let intID = Int(id) { lyricIDs.insert(intID) }
                }
                sawLyrics = true
            }
            for key in ["covers520", "covers"] {
                if let keys = stringArray(container[key]) {
                    coverKeys.formUnion(keys); sawCovers = true
                    if let array = container[key] as? [Any] {
                        for item in array {
                            if let dict = item as? [String: Any],
                               let coverKey = stringValue(
                                   dict["coverKey"] ?? dict["key"]),
                               let hash = stringValue(dict["hash"]) {
                                result.serverCoverHashes[coverKey] = hash
                            }
                        }
                    }
                } else if let hashes = stringDict(container[key]) {
                    result.serverCoverHashes = hashes
                    for (coverKey, hash) in hashes
                    where localCovers[coverKey] != hash {
                        coverKeys.insert(coverKey)
                    }
                    sawCovers = true
                }
            }
            for key in ["missing", "changed", "diff"] {
                if let nested = container[key] as? [String: Any] {
                    absorb(container: nested)
                }
            }
        }
        absorb(container: root)
        if let pending = root["pending"] as? [String: Any] {
            result.pendingCount =
                (intArray(pending["lyrics"])?.count ?? 0)
                + (stringArray(pending["covers520"])?.count ?? 0)
                + (stringArray(pending["covers"])?.count ?? 0)
        }

        if sawLyrics { result.lyricIDs = lyricIDs }
        if sawCovers { result.coverKeys = coverKeys }
        return result
    }

    struct BundleLyric {
        var id: Int
        var hash: String?
        var text: String
        var override: Bool
    }

    /// 解析歌词 bundle，兼容：
    /// - {lyrics:[{id,hash,lrc|lyric|text,override}]}（items/results/data 同理）
    /// - {lyrics:{id:"lrc"}} / {lyrics:{id:{hash,lrc,override}}}
    /// - 顶层直接是数组
    nonisolated static func parseLyricBundle(_ json: Any) -> [BundleLyric] {
        var entries: [BundleLyric] = []
        func absorbArray(_ array: [Any]) {
            for item in array {
                guard let dict = item as? [String: Any],
                      let id = intValue(dict["id"] ?? dict["songId"]
                                        ?? dict["songID"]) else { continue }
                let text = stringValue(dict["synced"] ?? dict["lrc"]
                                       ?? dict["lyric"] ?? dict["lyrics"]
                                       ?? dict["text"] ?? dict["plain"]
                                       ?? dict["content"]) ?? ""
                entries.append(BundleLyric(
                    id: id,
                    hash: stringValue(dict["hash"]),
                    text: text,
                    override: boolValue(dict["override"]
                                        ?? dict["isOverride"]) ?? false))
            }
        }
        func absorbDict(_ dict: [String: Any]) {
            for (key, value) in dict {
                guard let id = Int(key) else { continue }
                if let text = value as? String {
                    entries.append(BundleLyric(
                        id: id, hash: nil, text: text, override: false))
                } else if let item = value as? [String: Any] {
                    let text = stringValue(item["synced"] ?? item["lrc"]
                                           ?? item["lyric"] ?? item["lyrics"]
                                           ?? item["text"] ?? item["plain"]
                                           ?? item["content"]) ?? ""
                    entries.append(BundleLyric(
                        id: id,
                        hash: stringValue(item["hash"]),
                        text: text,
                        override: boolValue(item["override"]
                                            ?? item["isOverride"]) ?? false))
                }
            }
        }
        if let array = json as? [Any] {
            absorbArray(array)
            return entries
        }
        guard let root = unwrap(json) else { return entries }
        for key in ["lyrics", "items", "results", "songs"] {
            if let array = root[key] as? [Any] { absorbArray(array) }
            else if let dict = root[key] as? [String: Any] { absorbDict(dict) }
        }
        return entries
    }

    private nonisolated static func unwrap(_ json: Any) -> [String: Any]? {
        guard let dict = json as? [String: Any] else { return nil }
        for key in ["data", "result"] {
            if let nested = dict[key] as? [String: Any] { return nested }
        }
        return dict
    }

    private nonisolated static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private nonisolated static func stringValue(_ value: Any?) -> String? {
        value as? String
    }

    private nonisolated static func boolValue(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    private nonisolated static func intArray(_ value: Any?) -> [Int]? {
        guard let array = value as? [Any] else { return nil }
        return array.compactMap { item in
            if let id = intValue(item) { return id }
            if let dict = item as? [String: Any] {
                return intValue(dict["id"] ?? dict["songId"] ?? dict["songID"])
            }
            return nil
        }
    }

    private nonisolated static func stringArray(_ value: Any?) -> [String]? {
        guard let array = value as? [Any] else { return nil }
        return array.compactMap { item in
            if let string = item as? String { return string }
            if let dict = item as? [String: Any] {
                return stringValue(dict["coverKey"] ?? dict["key"])
            }
            return nil
        }
    }

    private nonisolated static func stringDict(_ value: Any?) -> [String: String]? {
        guard let dict = value as? [String: Any] else { return nil }
        var result: [String: String] = [:]
        for (key, item) in dict {
            if let hash = item as? String {
                result[key] = hash
            } else if let nested = item as? [String: Any],
                      let hash = stringValue(nested["hash"]) {
                result[key] = hash
            }
        }
        return result.isEmpty && !dict.isEmpty ? nil : result
    }
}

import Foundation

struct NeteaseAlbum: Identifiable, Hashable, Codable {
    let id: Int
    let name: String
    let coverUrl: String
    let artist: String
}

struct NeteaseSong: Identifiable, Hashable, Codable {
    let id: Int
    let name: String
    let artist: String
    let albumId: Int
    let albumName: String
    let albumCoverUrl: String
    /// 歌曲时长（秒），来自接口 dt；可选以兼容旧持久化缓存解码，
    /// 缺失时音频缓存落盘不做时长比对。
    var durationSeconds: Double? = nil
}

/// 底部播放栏样式，设置里可切换，默认玻璃流光（原样式）。
enum PlayerBarStyle: String, CaseIterable {
    case glass
    case vinyl
    case capsule

    var title: String {
        switch self {
        case .glass: return "玻璃流光"
        case .vinyl: return "黑胶唱片"
        case .capsule: return "悬浮胶囊"
        }
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published var isLoggedIn = false
    /// 登录成功但凭证没能存进 Keychain:本次会话可用,下次打开
    /// 可能需重新扫码。账号页明示,不能静默当作已保存。
    @Published var loginSaveWarning = false
    @Published var username = ""
    @Published var avatarUrl = ""
    @Published var uid = 0
    @Published var albums: [NeteaseAlbum] = []
    @Published var songs: [NeteaseSong] = [] {
        didSet { searchIndex = nil }
    }
    /// 搜索结果:搜索态下轮播数据源切到这里,退出切回喜欢列表。
    @Published var searchSongs: [NeteaseSong] = []
    var searchAlbums: [NeteaseAlbum] {
        var seen = Set<Int>()
        return searchSongs.compactMap { s in
            seen.insert(s.id).inserted
                ? NeteaseAlbum(id: s.id, name: s.name, coverUrl: s.albumCoverUrl, artist: s.artist)
                : nil
        }
    }
    /// 当前播放队列:从搜索结果点播时为搜索顺序,从歌单点播时为喜欢
    /// 列表;上一首/下一首/自动下一首/预加载都按它走。当前歌曲不在
    /// 队列里时回退喜欢列表。
    private var playbackQueue: [NeteaseSong] = []
    private var effectiveQueue: [NeteaseSong] {
        if let cur = currentSong, playbackQueue.contains(where: { $0.id == cur.id }) {
            return playbackQueue
        }
        return songs
    }
    /// 轮播封面 id 查歌曲:先搜索结果后喜欢列表。
    func song(forAlbumID id: Int) -> NeteaseSong? {
        searchSongs.first(where: { $0.id == id }) ?? songs.first(where: { $0.id == id })
    }
    /// 退出搜索时:当前歌曲在喜欢列表里就切回歌单顺序;不在则保留
    /// 搜索队列,让正在放的歌播完后仍能顺着接下去,不中断播放。
    func exitSearchPlaybackQueue() {
        if let cur = currentSong, songs.contains(where: { $0.id == cur.id }) {
            playbackQueue = []
        }
    }
    @Published var currentSong: NeteaseSong? = nil {
        didSet {
            // 持久化当前歌曲,退出重进后播放栏恢复为这首(暂停态,不自动播放)。
            if let song = currentSong,
               let data = try? JSONEncoder().encode(song) {
                UserDefaults.standard.set(data, forKey: Self.lastCurrentSongKey)
            }
        }
    }
    private static let lastCurrentSongKey = "bobo_last_current_song"
    private static let lastCenterSongIDKey = "bobo_last_center_song_id"
    /// 上次退出时轮播中心封面的歌曲 ID;列表里找不到时回退首页。
    var lastCenterSongID: Int? {
        let id = UserDefaults.standard.integer(forKey: Self.lastCenterSongIDKey)
        return id > 0 ? id : nil
    }
    func persistCenterSongID(_ id: Int) {
        UserDefaults.standard.set(id, forKey: Self.lastCenterSongIDKey)
    }
    private var didRestoreLastSong = false
    /// 列表加载后恢复上次播放歌曲到播放栏(暂停态,不自动播放);
    /// 上次歌曲已不在列表里则不恢复。只恢复一次,后续刷新不覆盖。
    func restoreLastSongIfNeeded() {
        guard !didRestoreLastSong, currentSong == nil else { return }
        didRestoreLastSong = true
        guard let data = UserDefaults.standard.data(forKey: Self.lastCurrentSongKey),
              let saved = try? JSONDecoder().decode(NeteaseSong.self, from: data),
              let match = songs.first(where: { $0.id == saved.id }) else { return }
        currentSong = match
    }
    @Published var isLoading = false
    @Published var errorText = ""
    /// 播放历史自动同步在后台始终开启，不提供界面开关，也不读取旧的关闭状态。
    let autoSyncPlayHistory = true
    @Published var autoLandscapePlayback = UserDefaults.standard.object(forKey: "bobo_auto_landscape_playback") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoLandscapePlayback, forKey: "bobo_auto_landscape_playback") }
    }
    @Published var autoHideLandscapeUI = UserDefaults.standard.object(forKey: "bobo_auto_hide_landscape_ui") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoHideLandscapeUI, forKey: "bobo_auto_hide_landscape_ui") }
    }
    /// 播放时底部播放栏的流光边框（BorderBeam），默认开，可在设置里关。
    @Published var playbackGlowEnabled = UserDefaults.standard.object(forKey: "bobo_playback_glow") as? Bool ?? true {
        didSet { UserDefaults.standard.set(playbackGlowEnabled, forKey: "bobo_playback_glow") }
    }
    /// 播放栏样式（玻璃流光 / 黑胶唱片 / 悬浮胶囊），设置里切换并持久化。
    @Published var playerBarStyle = PlayerBarStyle(rawValue: UserDefaults.standard.string(forKey: "bobo_player_bar_style") ?? "") ?? .glass {
        didSet { UserDefaults.standard.set(playerBarStyle.rawValue, forKey: "bobo_player_bar_style") }
    }

    /// 本地搜索归一化索引:歌单约数千首,歌名/歌手/专辑的归一化结果
    /// 只算一次并缓存,songs 变化时失效,避免每次按键对全歌单重复 folding。
    private struct SearchIndexEntry {
        let song: NeteaseSong
        let name: String
        let artist: String
        let album: String
    }
    private var searchIndex: [SearchIndexEntry]?

    /// 归一化:繁转简 + 大小写/全半角/音调符号 folding,查询词与字段同口径。
    private static func normalizedForSearch(_ text: String) -> String {
        let simplified = text.applyingTransform(
            StringTransform(rawValue: "Traditional-Simplified"), reverse: false) ?? text
        return simplified.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: nil)
    }

    /// 我的歌单本地搜索:空格分词多关键词 AND(每个词都要在歌名/歌手/
    /// 专辑任一字段命中,如「周杰伦 晴天」),归一化后匹配(繁简/全半角/
    /// 大小写/音调不敏感)。排序:歌名精确或前缀 > 歌名全命中 >
    /// 歌名+歌手命中 > 含专辑命中,同级保持歌单原顺序,按 id 去重。
    /// 无匹配返回空数组(界面不弹文字提示)。
    func searchMyPlaylist(keyword: String) -> [NeteaseSong] {
        let tokens = Self.normalizedForSearch(keyword)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return [] }
        if searchIndex == nil {
            searchIndex = songs.map { song in
                SearchIndexEntry(
                    song: song,
                    name: Self.normalizedForSearch(song.name),
                    artist: Self.normalizedForSearch(song.artist),
                    album: Self.normalizedForSearch(song.albumName))
            }
        }
        guard let index = searchIndex else { return [] }
        let joined = tokens.joined(separator: " ")
        var seen = Set<Int>()
        var ranked: [(Int, Int, NeteaseSong)] = []
        for (position, entry) in index.enumerated() {
            guard seen.insert(entry.song.id).inserted else { continue }
            var allInName = true
            var allInNameOrArtist = true
            var matched = true
            for token in tokens {
                let inName = entry.name.contains(token)
                let inArtist = inName || entry.artist.contains(token)
                if !inName { allInName = false }
                if !inArtist { allInNameOrArtist = false }
                if !inArtist, !entry.album.contains(token) {
                    matched = false
                    break
                }
            }
            guard matched else { continue }
            let tier: Int
            if entry.name == joined || entry.name.hasPrefix(joined)
                || (allInName && entry.name.hasPrefix(tokens[0])) {
                tier = 0
            } else if allInName {
                tier = 1
            } else if allInNameOrArtist {
                tier = 2
            } else {
                tier = 3
            }
            ranked.append((tier, position, entry.song))
        }
        return ranked
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
            .map { $0.2 }
    }
    /// 服务器下发的远程配置（开关/公告/最低版本）。启动先用缓存，后台刷新；
    /// 服务器暂停或断网时保持缓存/默认值，绝不影响播放。
    @Published var remoteConfig = BackendService.cachedConfig()
    /// 已关闭的横幅文案（公告或版本提醒）；同一条关闭后不再重复弹，
    /// 内容变化（新公告/新最低版本）会重新出现。
    @Published var dismissedBanner = UserDefaults.standard.string(forKey: "bobo_dismissed_banner") ?? "" {
        didSet { UserDefaults.standard.set(dismissedBanner, forKey: "bobo_dismissed_banner") }
    }

    /// 首页顶部横幅文案：版本过低提醒优先，其次是公告；已关闭的同一条不再显示。
    var bannerText: String {
        let text: String
        if let minVersion = remoteConfig.minAppVersion, !minVersion.isEmpty,
           Self.appVersion.compare(minVersion, options: .numeric) == .orderedAscending {
            text = "当前版本较旧，建议更新到 \(minVersion) 或更高版本"
        } else {
            text = remoteConfig.announcement ?? ""
        }
        return text == dismissedBanner ? "" : text
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    func dismissBanner() {
        dismissedBanner = bannerText
    }

    /// 后台拉取远程配置；失败静默保持现有配置。
    func refreshRemoteConfig() {
        Task { @MainActor in
            if let config = await BackendService.fetchConfig() {
                remoteConfig = config
            }
        }
    }
    /// 仅手动切歌递增；自然播放结束触发的自动连播不会改变此值。
    @Published private(set) var manualTrackChangeToken = 0
    /// 自动连播连续跳过无法播放歌曲的次数，成功起播或手动切歌清零；设上限防快速连跳失控。
    private var consecutiveAutoSkipFailures = 0
    enum TrackChangeOrigin { case manual, automatic }

    init() {
        // 锁屏/控制中心的"下一首""上一首"
        AudioPlayer.shared.onNextCommand = { [weak self] in
            self?.playNext()
        }
        AudioPlayer.shared.onPreviousCommand = { [weak self] in
            self?.playPrevious()
        }
        // stop 后点播放（已无 currentItem）或长暂停/失败恢复：有当前
        // 歌曲就重拉地址、重建 item 并 seek 回快照位置续播；
        // 无当前歌曲则保持停止。取址期间切歌由 play 内守卫防抢播。
        AudioPlayer.shared.onResumeWithoutItem = { [weak self] position in
            guard let self, let song = self.currentSong else { return }
            self.play(song, startAt: position)
        }
        // 播放上报：回调内只做最轻量的前置检查，详细校验交由 submitPlayHistory 内部处理。
        AudioPlayer.shared.onPlaybackStarted = { [weak self] songID in
            guard let self else { return }
            // 真实起播（媒体时间已前进）才清零自动连播失败计数；必须在下面的
            // 登录/同步 guard 之前，否则未登录时永不清零会误停连播。
            if songID == self.currentSong?.id {
                self.consecutiveAutoSkipFailures = 0
            }
            guard self.autoSyncPlayHistory, self.isLoggedIn, self.uid > 0 else { return }
            let expectedUID = self.uid
            Task { @MainActor in
                await self.submitPlayHistory(songID: songID, expectedUID: expectedUID)
            }
        }
        // 起播后失败与拉地址失败共用同一计数与上限，避免坏缓存/CDN 批量
        // 失败时整列连跳。手动点播的歌起播后失败同样计入（保持原自动跳歌行为）。
        AudioPlayer.shared.onPlaybackFailed = { [weak self] in
            guard let self else { return }
            self.handleAutoSkipFailure(songName: self.currentSong?.name)
        }
        AudioPlayer.shared.onPlaybackFinished = { [weak self] songID, playedSeconds in
            guard let self, self.autoSyncPlayHistory, self.isLoggedIn, self.uid > 0 else { return }
            let expectedUID = self.uid
            Task { @MainActor in
                await self.submitPlayCompletion(songID: songID, playedSeconds: playedSeconds, expectedUID: expectedUID)
            }
        }
    }

    private func submitPlayHistory(songID: Int, expectedUID: Int) async {
        guard autoSyncPlayHistory,
              isLoggedIn,
              uid == expectedUID,
              NeteaseAPI.shared.savedUID == expectedUID,
              NeteaseAPI.shared.isLoggedIn() else { return }
        // 失败不打扰用户：任务已入队，由 retryPendingPlayHistory 后续重试。
        try? await NeteasePlayReporter.shared.enqueueStartAndSubmit(songID: songID, uid: expectedUID)
    }

    private func submitPlayCompletion(songID: Int, playedSeconds: Int, expectedUID: Int) async {
        guard autoSyncPlayHistory,
              isLoggedIn,
              uid == expectedUID,
              NeteaseAPI.shared.savedUID == expectedUID,
              NeteaseAPI.shared.isLoggedIn() else { return }
        try? await NeteasePlayReporter.shared.enqueuePlayAndSubmit(
            songID: songID, playedSeconds: playedSeconds, uid: expectedUID
        )
    }

    func retryPendingPlayHistory() {
        guard autoSyncPlayHistory, isLoggedIn, uid > 0,
              NeteaseAPI.shared.savedUID == uid,
              NeteaseAPI.shared.isLoggedIn() else { return }
        let expectedUID = uid
        Task { @MainActor in
            try? await NeteasePlayReporter.shared.retryPending(uid: expectedUID)
        }
    }

    // MARK: - 本地缓存(先显示缓存,再后台刷新)

    /// 把歌曲列表应用到界面(每首歌一张封面)
    func apply(songs list: [NeteaseSong]) {
        var seen = Set<Int>()
        var result: [NeteaseAlbum] = []
        for s in list where seen.insert(s.id).inserted {
            result.append(NeteaseAlbum(id: s.id, name: s.name,
                                       coverUrl: s.albumCoverUrl, artist: s.artist))
        }
        songs = list
        albums = result
        restoreLastSongIfNeeded()
    }

    /// 读取本地缓存,成功则立即显示
    func restoreCache(uid: Int) {
        guard albums.isEmpty,
              let list = PersistentLibraryCache.loadSongs(uid: uid),
              !list.isEmpty else { return }
        apply(songs: list)
    }

    func saveCache(uid: Int, songs list: [NeteaseSong]) {
        PersistentLibraryCache.saveSongs(list, uid: uid)
    }

    // MARK: - 喜欢列表刷新节流
    // 回前台自动刷新距上次成功不足 10 分钟则跳过，避免锁屏解锁/切回
    // App 反复全量拉千首列表；失败后 60 秒内不自动重试，防风控。
    // 登录/设置页关闭等强制刷新不受节流限制。
    private var likedRefreshFailedAt: [Int: Date] = [:]

    private static func likedRefreshKey(uid: Int) -> String {
        "bobo_liked_refreshed_at_\(uid)"
    }

    func shouldRefreshLiked(uid: Int, force: Bool) -> Bool {
        if force { return true }
        let now = Date()
        if let failedAt = likedRefreshFailedAt[uid],
           now.timeIntervalSince(failedAt) < 60 {
            return false
        }
        let last = UserDefaults.standard.double(forKey: Self.likedRefreshKey(uid: uid))
        guard last > 0 else { return true }
        let elapsed = now.timeIntervalSince1970 - last
        // 未来时间戳（时钟回拨/数据异常）视为过期，允许刷新。
        return elapsed < 0 || elapsed >= 10 * 60
    }

    func markLikedRefreshSucceeded(uid: Int) {
        UserDefaults.standard.set(Date().timeIntervalSince1970,
                                  forKey: Self.likedRefreshKey(uid: uid))
        likedRefreshFailedAt[uid] = nil
    }

    func markLikedRefreshFailed(uid: Int) {
        likedRefreshFailedAt[uid] = Date()
    }

    func play(_ song: NeteaseSong, origin: TrackChangeOrigin = .manual, startAt: Double = 0,
              queue: [NeteaseSong]? = nil) {
        if let queue { playbackQueue = queue }
        if origin == .manual {
            manualTrackChangeToken += 1
            consecutiveAutoSkipFailures = 0
        }
        // 快照切歌前的歌曲：手动切歌取址失败时回滚到它（仍在播/暂停中），
        // 避免界面与锁屏已是新歌、实际却还在播旧歌。token 防快速连切时
        // 旧任务的失败处理覆盖用户最新选择。
        let previousSong = currentSong
        let trackChangeToken = manualTrackChangeToken
        CoverPreloadCoordinator.shared.setPlaybackBusy(true)
        currentSong = song
        AudioPlayer.shared.setNowPlaying(title: song.name, artist: song.artist,
                                         album: song.albumName, coverUrl: song.albumCoverUrl)
        Task { @MainActor in
            // 先查本地缓存：命中直接播本地文件、不拉网络地址，断网/接口失败也能播已缓存的歌。
            // setActivePlayback 由 AudioPlayer.play 内部统一调用，此处不重复。
            // 按歌曲查最高码率缓存记录（实际码率分键后低码率整曲也要命中）；
            // 存量试听片段会在查询时被时长校验删除并改走远程取址自愈。
            if let cached = await AudioFileCache.shared.cachedFileURL(
                songID: song.id, expectedDuration: song.durationSeconds
            ) {
                guard currentSong?.id == song.id else { return }
                // 命中缓存不等于起播成功，不在此清零失败计数（见 onPlaybackStarted）。
                AudioPlayer.shared.play(
                    url: cached.url, trackID: song.id, quality: cached.quality,
                    expectedDuration: song.durationSeconds, startAt: startAt
                )
                return
            }
            guard currentSong?.id == song.id else { return }
            guard let source = await AudioPlayer.shared.address(for: song.id) else {
                // 已被更新的切歌取代时不做任何回滚/停播，交给新任务处理。
                guard currentSong?.id == song.id,
                      trackChangeToken == manualTrackChangeToken else { return }
                CoverPreloadCoordinator.shared.setPlaybackBusy(false)
                // 自动连播到无版权/失效歌曲时跳过继续，避免静默停住；
                // 手动点播只提示不跳歌。连续跳过设上限，防整列失效时快速连跳。
                if origin == .automatic {
                    handleAutoSkipFailure(songName: song.name)
                } else {
                    errorText = "暂时无法播放这首歌"
                    // 回滚目标以播放器当前 item 实际对应的歌曲为准：
                    // 快速连切时 previousSong 可能只是中间点选、从未播放，
                    // 此时应回到真正在播的那首；旧歌已停止/播完/失败或
                    // 无旧歌时明确停播，清掉新歌的锁屏信息。
                    var rollbackSong: NeteaseSong?
                    if let playingID = AudioPlayer.shared.currentItemTrackID {
                        rollbackSong = (previousSong?.id == playingID)
                            ? previousSong
                            : (playbackQueue + songs).first { $0.id == playingID }
                    }
                    if let rollbackSong {
                        currentSong = rollbackSong
                        AudioPlayer.shared.restoreNowPlaying(
                            title: rollbackSong.name, artist: rollbackSong.artist,
                            album: rollbackSong.albumName, coverUrl: rollbackSong.albumCoverUrl
                        )
                        CoverPreloadCoordinator.shared.setPlaybackBusy(AudioPlayer.shared.isPlaying)
                    } else {
                        AudioPlayer.shared.stop()
                    }
                }
                return
            }
            guard currentSong?.id == song.id else { return }
            // 拿到地址不等于起播成功，不在此清零失败计数（见 onPlaybackStarted）。
            // 试听源可播但 cacheSourceURL 传 nil 不入整曲缓存；
            // 非试听以实际码率为 quality 入缓存。
            AudioPlayer.shared.play(
                url: source.url, trackID: song.id,
                cacheSourceURL: source.isTrial ? nil : source.url,
                quality: source.bitrate, expectedDuration: song.durationSeconds,
                startAt: startAt
            )
        }
    }

    /// 自动连播失败统一入口：拉地址失败与起播后失败共用计数。
    /// 最多连跳 5 首，超限停播并提示；真实起播或手动切歌清零。
    private func handleAutoSkipFailure(songName: String?) {
        consecutiveAutoSkipFailures += 1
        if consecutiveAutoSkipFailures <= 5 {
            if let songName {
                errorText = "《\(songName)》无法播放，已自动跳过"
            } else {
                errorText = "当前歌曲无法播放，已自动跳过"
            }
            playNext(origin: .automatic)
        } else {
            errorText = "连续多首无法播放，已停止自动连播"
            // 明确停播：结束切歌后台任务并清锁屏播放状态，
            // 不再等系统过期回收（锁屏无声挂起）。
            AudioPlayer.shared.stop()
        }
    }

    // 播完一首自动接下一首（按当前播放队列顺序:搜索态为搜索结果顺序）
    func playNext(origin: TrackChangeOrigin = .manual) {
        let queue = effectiveQueue
        guard let cur = currentSong,
              let i = queue.firstIndex(where: { $0.id == cur.id }) else { return }
        guard i + 1 < queue.count else {
            AudioPlayer.shared.stop()
            return
        }
        play(queue[i + 1], origin: origin, queue: queue)
    }

    // 上一首:已播放超过 3 秒,或已经是第一首时,回到本曲开头
    func playPrevious() {
        let queue = effectiveQueue
        guard let cur = currentSong,
              let i = queue.firstIndex(where: { $0.id == cur.id }) else { return }
        if AudioPlayer.shared.currentSeconds > 3 || i == 0 {
            AudioPlayer.shared.seek(to: 0)
            AudioPlayer.shared.resume()
            return
        }
        play(queue[i - 1], queue: queue)
    }

    func nextSongAfter(_ song: NeteaseSong) -> NeteaseSong? {
        let queue = effectiveQueue
        guard let i = queue.firstIndex(where: { $0.id == song.id }), i + 1 < queue.count else { return nil }
        return queue[i + 1]
    }
}

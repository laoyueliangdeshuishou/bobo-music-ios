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
}

@MainActor
final class AppStore: ObservableObject {
    @Published var isLoggedIn = false
    @Published var username = ""
    @Published var avatarUrl = ""
    @Published var uid = 0
    @Published var albums: [NeteaseAlbum] = []
    @Published var songs: [NeteaseSong] = []
    @Published var currentSong: NeteaseSong? = nil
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
    /// 仅手动切歌递增；自然播放结束触发的自动连播不会改变此值。
    @Published private(set) var manualTrackChangeToken = 0
    /// 自动连播连续跳过无法播放歌曲的次数，成功起播或手动切歌清零；设上限防快速连跳失控。
    private var consecutiveAutoSkipFailures = 0
    enum TrackChangeOrigin { case manual, automatic }
    @Published private(set) var playHistorySyncStatus = "等待播放开始"
    @Published private(set) var cacheSnapshot = LibraryCacheSnapshot(
        cachedSongCount: 0, likedSongCount: 0, cachedCoverCount: 0, totalCoverCount: 0, diskBytes: 0
    )
    @Published private(set) var coverPreloadCompleted = 0
    @Published private(set) var coverPreloadTotal = 0
    @Published private(set) var lastLibrarySyncDate: Date?
    @Published private(set) var audioCacheSnapshot = AudioCacheSnapshot(fileCount: 0, diskBytes: 0)
    private var audioCacheObserver: NSObjectProtocol?

    init() {
        // 锁屏/控制中心的"下一首""上一首"
        AudioPlayer.shared.onNextCommand = { [weak self] in
            self?.playNext()
        }
        AudioPlayer.shared.onPreviousCommand = { [weak self] in
            self?.playPrevious()
        }
        // stop 后点播放（已无 currentItem）：有当前歌曲就重拉地址、
        // 重建 item 从头播；无当前歌曲则保持停止。
        AudioPlayer.shared.onResumeWithoutItem = { [weak self] in
            guard let self, let song = self.currentSong else { return }
            self.play(song)
        }
        // 播放上报：回调内只做最轻量的前置检查，详细校验交由 submitPlayHistory 内部处理。
        AudioPlayer.shared.onPlaybackStarted = { [weak self] songID in
            guard let self, self.autoSyncPlayHistory, self.isLoggedIn, self.uid > 0 else { return }
            let expectedUID = self.uid
            Task { @MainActor in
                await self.submitPlayHistory(songID: songID, expectedUID: expectedUID)
            }
        }
        AudioPlayer.shared.onPlaybackFinished = { [weak self] songID, playedSeconds in
            guard let self, self.autoSyncPlayHistory, self.isLoggedIn, self.uid > 0 else { return }
            let expectedUID = self.uid
            Task { @MainActor in
                await self.submitPlayCompletion(songID: songID, playedSeconds: playedSeconds, expectedUID: expectedUID)
            }
        }
        audioCacheObserver = NotificationCenter.default.addObserver(
            forName: .boboAudioCacheDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.refreshAudioCacheStatus() }
        }
    }

    private func submitPlayHistory(songID: Int, expectedUID: Int) async {
        guard autoSyncPlayHistory,
              isLoggedIn,
              uid == expectedUID,
              NeteaseAPI.shared.savedUID == expectedUID,
              NeteaseAPI.shared.isLoggedIn() else { return }
        playHistorySyncStatus = "正在同步最近播放…"
        do {
            try await NeteasePlayReporter.shared.enqueueStartAndSubmit(songID: songID, uid: expectedUID)
            if uid == expectedUID, NeteaseAPI.shared.savedUID == expectedUID {
                playHistorySyncStatus = "开始播放事件已提交，等待官方记录核验"
            }
        } catch {
            if uid == expectedUID {
                playHistorySyncStatus = "开始播放同步失败：\(error.localizedDescription)"
            }
        }
    }

    private func submitPlayCompletion(songID: Int, playedSeconds: Int, expectedUID: Int) async {
        guard autoSyncPlayHistory,
              isLoggedIn,
              uid == expectedUID,
              NeteaseAPI.shared.savedUID == expectedUID,
              NeteaseAPI.shared.isLoggedIn() else { return }
        playHistorySyncStatus = "正在提交实际播放时长…"
        do {
            try await NeteasePlayReporter.shared.enqueuePlayAndSubmit(
                songID: songID, playedSeconds: playedSeconds, uid: expectedUID
            )
            if uid == expectedUID, NeteaseAPI.shared.savedUID == expectedUID {
                playHistorySyncStatus = "播放时长事件已提交，等待网易云统计核验"
            }
        } catch {
            if uid == expectedUID {
                playHistorySyncStatus = "播放时长同步失败：\(error.localizedDescription)"
            }
        }
    }

    func retryPendingPlayHistory() {
        guard autoSyncPlayHistory, isLoggedIn, uid > 0,
              NeteaseAPI.shared.savedUID == uid,
              NeteaseAPI.shared.isLoggedIn() else { return }
        let expectedUID = uid
        Task { @MainActor in
            do {
                try await NeteasePlayReporter.shared.retryPending(uid: expectedUID)
                if self.uid == expectedUID {
                    self.playHistorySyncStatus = "待重试任务已处理"
                }
            } catch {
                if self.uid == expectedUID {
                    self.playHistorySyncStatus = "重试失败：\(error.localizedDescription)"
                }
            }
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

    func recordLibrarySync(uid: Int) {
        guard self.uid == uid else { return }
        let date = Date()
        UserDefaults.standard.set(date, forKey: "bobo_library_last_sync_\(uid)")
        lastLibrarySyncDate = date
    }

    func updateCoverPreloadProgress(completed: Int, total: Int) {
        coverPreloadCompleted = completed
        coverPreloadTotal = total
    }

    func refreshLibraryCacheStatus() async {
        let expectedUID = uid
        guard expectedUID > 0 else { return }
        let snapshot = await PersistentLibraryCache.snapshot(uid: expectedUID, songs: songs, albums: albums)
        guard uid == expectedUID else { return }
        cacheSnapshot = snapshot
        lastLibrarySyncDate = UserDefaults.standard.object(forKey: "bobo_library_last_sync_\(expectedUID)") as? Date
    }

    func clearLibraryCache() async {
        let expectedUID = uid
        guard expectedUID > 0 else { return }
        await PersistentLibraryCache.clear(uid: expectedUID)
        CoverCache.shared.clearMemoryCache()
        guard uid == expectedUID else { return }
        coverPreloadCompleted = 0
        await refreshLibraryCacheStatus()
    }

    func refreshAudioCacheStatus() async {
        audioCacheSnapshot = await AudioFileCache.shared.snapshot()
    }

    func clearAudioCache() async {
        await AudioFileCache.shared.clear()
        await refreshAudioCacheStatus()
    }

    func songsForAlbum(id: Int) -> [NeteaseSong] {
        songs.filter { $0.albumId == id }
    }

    func play(_ song: NeteaseSong, origin: TrackChangeOrigin = .manual) {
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
            if let cachedURL = await AudioFileCache.shared.cachedFileURL(
                songID: song.id, quality: 320000
            ) {
                guard currentSong?.id == song.id else { return }
                consecutiveAutoSkipFailures = 0
                AudioPlayer.shared.play(
                    url: cachedURL, trackID: song.id, quality: 320000
                )
                return
            }
            guard currentSong?.id == song.id else { return }
            guard let url = await AudioPlayer.shared.address(for: song.id) else {
                // 已被更新的切歌取代时不做任何回滚/停播，交给新任务处理。
                guard currentSong?.id == song.id,
                      trackChangeToken == manualTrackChangeToken else { return }
                CoverPreloadCoordinator.shared.setPlaybackBusy(false)
                // 自动连播到无版权/失效歌曲时跳过继续，避免静默停住；
                // 手动点播只提示不跳歌。连续跳过设上限，防整列失效时快速连跳。
                if origin == .automatic {
                    consecutiveAutoSkipFailures += 1
                    if consecutiveAutoSkipFailures <= 5 {
                        errorText = "《\(song.name)》无法播放，已自动跳过"
                        playNext(origin: .automatic)
                    } else {
                        errorText = "连续多首无法播放，已停止自动连播"
                        // 明确停播：结束切歌后台任务并清锁屏播放状态，
                        // 不再等系统过期回收（锁屏无声挂起）。
                        AudioPlayer.shared.stop()
                    }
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
                            : songs.first { $0.id == playingID }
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
            consecutiveAutoSkipFailures = 0
            AudioPlayer.shared.play(
                url: url, trackID: song.id,
                cacheSourceURL: url, quality: 320000
            )
        }
    }

    // 播完一首自动接下一首（按喜欢列表的顺序）
    func playNext(origin: TrackChangeOrigin = .manual) {
        guard let cur = currentSong,
              let i = songs.firstIndex(where: { $0.id == cur.id }) else { return }
        guard i + 1 < songs.count else {
            AudioPlayer.shared.stop()
            return
        }
        play(songs[i + 1], origin: origin)
    }

    // 上一首:已播放超过 3 秒,或已经是第一首时,回到本曲开头
    func playPrevious() {
        guard let cur = currentSong,
              let i = songs.firstIndex(where: { $0.id == cur.id }) else { return }
        if AudioPlayer.shared.currentSeconds > 3 || i == 0 {
            AudioPlayer.shared.seek(to: 0)
            AudioPlayer.shared.resume()
            return
        }
        play(songs[i - 1])
    }

    func nextSongAfter(_ song: NeteaseSong) -> NeteaseSong? {
        guard let i = songs.firstIndex(where: { $0.id == song.id }), i + 1 < songs.count else { return nil }
        return songs[i + 1]
    }
}

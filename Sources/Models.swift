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
    @Published var autoSyncPlayHistory = UserDefaults.standard.object(forKey: "netease_auto_sync_play_history") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoSyncPlayHistory, forKey: "netease_auto_sync_play_history") }
    }
    @Published var autoLandscapePlayback = UserDefaults.standard.object(forKey: "bobo_auto_landscape_playback") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoLandscapePlayback, forKey: "bobo_auto_landscape_playback") }
    }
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
        // 锁屏/控制中心的“下一首”“上一首”
        AudioPlayer.shared.onNextCommand = { [weak self] in
            self?.playNext()
        }
        AudioPlayer.shared.onPreviousCommand = { [weak self] in
            self?.playPrevious()
        }
        AudioPlayer.shared.onPlaybackStarted = { [weak self] songID in
            guard let self,
                  self.autoSyncPlayHistory,
                  self.isLoggedIn,
                  self.uid > 0,
                  NeteaseAPI.shared.savedUID == self.uid,
                  NeteaseAPI.shared.isLoggedIn() else { return }
            let expectedUID = self.uid
            Task { @MainActor in
                await self.submitPlayHistory(songID: songID, expectedUID: expectedUID)
            }
        }
        AudioPlayer.shared.onPlaybackFinished = { [weak self] songID, playedSeconds in
            guard let self,
                  self.autoSyncPlayHistory,
                  self.isLoggedIn,
                  self.uid > 0,
                  NeteaseAPI.shared.savedUID == self.uid,
                  NeteaseAPI.shared.isLoggedIn() else { return }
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

    func play(_ song: NeteaseSong) {
        CoverPreloadCoordinator.shared.setPlaybackBusy(true)
        currentSong = song
        AudioPlayer.shared.setNowPlaying(title: song.name, artist: song.artist,
                                         album: song.albumName, coverUrl: song.albumCoverUrl)
        Task { @MainActor in
            guard let url = await AudioPlayer.shared.address(for: song.id) else {
                errorText = "暂时无法播放这首歌"
                CoverPreloadCoordinator.shared.setPlaybackBusy(false)
                return
            }
            guard currentSong?.id == song.id else { return }
            let quality = 320000
            let cachedURL = await AudioFileCache.shared.cachedFileURL(
                songID: song.id, audioURL: url, quality: quality
            )
            guard currentSong?.id == song.id else { return }
            await AudioFileCache.shared.setActivePlayback(
                songID: song.id, audioURL: url, quality: quality
            )
            AudioPlayer.shared.play(
                url: cachedURL ?? url, trackID: song.id,
                cacheSourceURL: url, quality: quality
            )
        }
    }

    // 播完一首自动接下一首（按喜欢列表的顺序）
    func playNext() {
        guard let cur = currentSong,
              let i = songs.firstIndex(where: { $0.id == cur.id }) else { return }
        guard i + 1 < songs.count else {
            AudioPlayer.shared.stop()
            return
        }
        play(songs[i + 1])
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

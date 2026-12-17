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

    init() {
        // 锁屏/控制中心的“下一首”“上一首”
        AudioPlayer.shared.onNextCommand = { [weak self] in
            self?.playNext()
        }
        AudioPlayer.shared.onPreviousCommand = { [weak self] in
            self?.playPrevious()
        }
    }

    // MARK: - 本地缓存(先显示缓存,再后台刷新)

    private static func cacheURL(uid: Int) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("liked_songs_\(uid).json")
    }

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
              let data = try? Data(contentsOf: Self.cacheURL(uid: uid)),
              let list = try? JSONDecoder().decode([NeteaseSong].self, from: data),
              !list.isEmpty else { return }
        apply(songs: list)
    }

    func saveCache(uid: Int, songs list: [NeteaseSong]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: Self.cacheURL(uid: uid), options: .atomic)
    }

    func songsForAlbum(id: Int) -> [NeteaseSong] {
        songs.filter { $0.albumId == id }
    }

    func play(_ song: NeteaseSong) {
        currentSong = song
        AudioPlayer.shared.setNowPlaying(title: song.name, artist: song.artist,
                                         album: song.albumName, coverUrl: song.albumCoverUrl)
        Task { @MainActor in
            guard let url = await AudioPlayer.shared.address(for: song.id) else {
                errorText = "暂时无法播放这首歌"
                return
            }
            guard currentSong?.id == song.id else { return }
            AudioPlayer.shared.play(url: url)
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

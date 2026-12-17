import Foundation

struct NeteaseAlbum: Identifiable, Hashable {
    let id: Int
    let name: String
    let coverUrl: String
    let artist: String
}

struct NeteaseSong: Identifiable, Hashable {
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

    func songsForAlbum(id: Int) -> [NeteaseSong] {
        songs.filter { $0.albumId == id }
    }

    func play(_ song: NeteaseSong) {
        currentSong = song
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

    func nextSongAfter(_ song: NeteaseSong) -> NeteaseSong? {
        guard let i = songs.firstIndex(where: { $0.id == song.id }), i + 1 < songs.count else { return nil }
        return songs[i + 1]
    }
}

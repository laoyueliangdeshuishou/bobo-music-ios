import SwiftUI

/// 主界面数据协调器：将账号初始化、歌曲同步、头像刷新与预加载从 View 中移出。
@MainActor
final class ContentViewModel: ObservableObject {
    func bootstrap(store: AppStore) {
        store.isLoggedIn = NeteaseAPI.shared.isLoggedIn()
        store.uid = NeteaseAPI.shared.savedUID ?? 0
        store.username = UserDefaults.standard.string(forKey: "netease_name") ?? ""
        store.avatarUrl = NeteaseAPI.shared.savedAvatar
        AudioPlayer.shared.onTrackEnded = { store.playNext() }
        guard store.isLoggedIn else { return }
        if store.uid > 0 { store.restoreCache(uid: store.uid) }
        refreshAvatar(store: store)
        loadLiked(store: store)
        store.retryPendingPlayHistory()
    }

    func refreshAvatar(store: AppStore) {
        Task { @MainActor in
            let url = await NeteaseAPI.shared.fetchAvatarURL()
            guard store.isLoggedIn, !url.isEmpty else { return }
            store.avatarUrl = url
        }
    }

    func loadLiked(store: AppStore) {
        guard let uid = NeteaseAPI.shared.savedUID, store.isLoggedIn, !store.isLoading else { return }
        store.uid = uid
        store.isLoading = true
        store.errorText = ""
        Task { @MainActor in
            defer { store.isLoading = false }
            do {
                let songs = try await NeteaseAPI.shared.fetchLikedSongs(uid: uid)
                guard store.uid == uid, store.isLoggedIn else { return }
                store.saveCache(uid: uid, songs: songs)
                store.recordLibrarySync(uid: uid)
                if store.songs.map(\.id) != songs.map(\.id) { store.apply(songs: songs) }
                startCoverPreload(store.albums, store: store)
                await store.refreshLibraryCacheStatus()
            } catch {
                if store.albums.isEmpty { store.errorText = "加载失败：\(error.localizedDescription)" }
            }
        }
    }

    private func startCoverPreload(_ albums: [NeteaseAlbum], store: AppStore) {
        guard !albums.isEmpty else { return }
        CoverPreloadCoordinator.shared.configure(albums: albums) { completed, total in
            store.updateCoverPreloadProgress(completed: completed, total: total)
            if completed >= total {
                Task { await store.refreshLibraryCacheStatus() }
            }
        }
    }

    func preloadNext(store: AppStore) {
        guard let current = store.currentSong else { return }
        var upcoming: [NeteaseSong] = []
        var last = current
        for _ in 0..<3 {
            guard let next = store.nextSongAfter(last) else { break }
            upcoming.append(next)
            last = next
        }
        guard !upcoming.isEmpty else { return }
        AudioPlayer.shared.warmAddress(upcoming.map(\.id))
        for song in upcoming {
            AudioPlayer.shared.warmAsset(for: song.id)
        }
    }
}

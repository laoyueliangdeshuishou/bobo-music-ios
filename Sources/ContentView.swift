import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @State private var showLogin = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if store.albums.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 48, weight: .light))
                        .opacity(0.4)
                    Text(store.isLoading
                         ? "正在加载…"
                         : (store.isLoggedIn ? "喜欢的音乐里还没有专辑" : "点左上角登录网易云音乐"))
                        .font(.subheadline)
                        .opacity(0.6)
                }
                .foregroundColor(.white)
            } else {
                AlbumCarouselView(albums: store.albums)
                    .id(store.uid)
                    .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                HStack {
                    Button { showLogin = true } label: {
                        ZStack {
                            Circle()
                                .fill(.white.opacity(0.12))
                                .frame(width: 40, height: 40)
                            Image(systemName: store.isLoggedIn
                                  ? "person.crop.circle.fill" : "info.circle")
                                .font(.system(size: 22))
                                .foregroundColor(.white)
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)

                Spacer()

                if let song = store.currentSong {
                    NowPlayingBar(song: song)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 32)
                }
            }
        }
        .sheet(isPresented: $showLogin) {
            LoginView().environmentObject(store)
        }
        .onAppear(perform: bootstrap)
        .onChange(of: showLogin) { shown in
            if !shown && store.isLoggedIn && store.albums.isEmpty {
                loadLiked()
            }
        }
        .onChange(of: store.currentSong?.id) { _ in
            preloadNext()
        }
    }

    private func bootstrap() {
        store.isLoggedIn = NeteaseAPI.shared.isLoggedIn()
        store.uid = NeteaseAPI.shared.savedUID ?? 0
        store.username = UserDefaults.standard.string(forKey: "netease_name") ?? ""
        AudioPlayer.shared.onTrackEnded = { store.playNext() }
        if store.isLoggedIn && store.albums.isEmpty {
            loadLiked()
        }
    }

    private func loadLiked() {
        guard let uid = NeteaseAPI.shared.savedUID else { return }
        store.uid = uid
        store.isLoading = true
        store.errorText = ""
        Task { @MainActor in
            defer { store.isLoading = false }
            do {
                let songs = try await NeteaseAPI.shared.fetchLikedSongs(uid: uid)
                guard store.uid == uid, store.isLoggedIn else { return }
                var seen = Set<Int>()
                var list: [NeteaseAlbum] = []
                for s in songs where s.albumId != 0 && seen.insert(s.albumId).inserted {
                    list.append(NeteaseAlbum(id: s.albumId, name: s.albumName,
                                            coverUrl: s.albumCoverUrl, artist: s.artist))
                }
                store.songs = songs
                store.albums = list
            } catch {
                store.errorText = "加载失败：\(error.localizedDescription)"
            }
        }
    }

    private func preloadNext() {
        guard let cur = store.currentSong, let next = store.nextSongAfter(cur) else { return }
        Task { await AudioPlayer.shared.warmAddress([next.id]) }
    }
}

struct NowPlayingBar: View {
    let song: NeteaseSong
    @EnvironmentObject var store: AppStore
    @ObservedObject var player = AudioPlayer.shared

    var body: some View {
        HStack(spacing: 10) {
            Cover(key: song.albumCoverUrl)
                .frame(width: 46, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            Text("\(song.name) · \(song.artist)")
                .font(.subheadline)
                .fontWeight(.medium)
                .lineLimit(1)
                .foregroundColor(.white)

            Spacer()

            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
            }

            Button { store.playNext() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
}

import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var showLogin = false
    @State private var locateTick = 0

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
                         : (store.isLoggedIn ? "喜欢的音乐里还没有歌曲" : "点左上角登录网易云音乐"))
                        .font(.subheadline)
                        .opacity(0.6)
                }
                .foregroundColor(.white)
            } else {
                AlbumCarouselView(albums: store.albums, locateTick: locateTick)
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
                            if store.isLoggedIn && !store.avatarUrl.isEmpty {
                                Cover(key: store.avatarUrl)
                                    .frame(width: 40, height: 40)
                                    .clipShape(Circle())
                            } else {
                                Image(systemName: store.isLoggedIn ? "person.crop.circle.fill" : "info.circle")
                                    .font(.system(size: 22))
                                    .foregroundColor(.white)
                            }
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)

                Spacer()

                if let song = store.currentSong {
                    NowPlayingBar(song: song, onLocate: { locateTick += 1 })
                        .padding(.horizontal, 16)
                        .padding(.bottom, 32)
                }
            }
        }
        .sheet(isPresented: $showLogin) { LoginView().environmentObject(store) }
        .onAppear(perform: bootstrap)
        .onChange(of: showLogin) { shown in if !shown && store.isLoggedIn { loadLiked() } }
        .onChange(of: store.isLoggedIn) { loggedIn in if loggedIn && store.avatarUrl.isEmpty { refreshAvatar() } }
        .onChange(of: scenePhase) { phase in if phase == .active && store.isLoggedIn { loadLiked() } }
        .onChange(of: store.currentSong?.id) { _ in preloadNext() }
    }

    private func bootstrap() {
        store.isLoggedIn = NeteaseAPI.shared.isLoggedIn()
        store.uid = NeteaseAPI.shared.savedUID ?? 0
        store.username = UserDefaults.standard.string(forKey: "netease_name") ?? ""
        store.avatarUrl = NeteaseAPI.shared.savedAvatar
        AudioPlayer.shared.onTrackEnded = { store.playNext() }
        if store.isLoggedIn {
            if store.uid > 0 { store.restoreCache(uid: store.uid) }
            refreshAvatar()
            loadLiked()
        }
    }

    private func refreshAvatar() {
        Task { @MainActor in
            let url = await NeteaseAPI.shared.fetchAvatarURL()
            if !url.isEmpty { store.avatarUrl = url }
        }
    }

    private func loadLiked() {
        guard let uid = NeteaseAPI.shared.savedUID else { return }
        guard !store.isLoading else { return }
        store.uid = uid
        store.isLoading = true
        store.errorText = ""
        Task { @MainActor in
            defer { store.isLoading = false }
            do {
                let songs = try await NeteaseAPI.shared.fetchLikedSongs(uid: uid)
                guard store.uid == uid, store.isLoggedIn else { return }
                store.saveCache(uid: uid, songs: songs)
                if store.songs.map(\.id) != songs.map(\.id) { store.apply(songs: songs) }
            } catch {
                if store.albums.isEmpty { store.errorText = "加载失败:\(error.localizedDescription)" }
            }
        }
    }

    private func preloadNext() {
        guard let cur = store.currentSong else { return }
        var upcoming: [NeteaseSong] = []
        var last = cur
        for _ in 0..<3 {
            guard let n = store.nextSongAfter(last) else { break }
            upcoming.append(n)
            last = n
        }
        guard let first = upcoming.first else { return }
        AudioPlayer.shared.warmAddress(upcoming.map(\.id))
        AudioPlayer.shared.warmAsset(for: first.id)
        CoverCache.shared.warm(upcoming.map(\.albumCoverUrl))
    }
}

struct GlassBarBackground: View {
    var radius: CGFloat = 22

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            Color.clear.glassEffect(.regular.interactive(), in: shape)
        } else {
            Color.clear.background(.ultraThinMaterial, in: shape)
        }
        #else
        Color.clear
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.stroke(Color.white.opacity(0.18), lineWidth: 0.5))
        #endif
    }
}

struct NowPlayingBar: View {
    let song: NeteaseSong
    var onLocate: () -> Void = {}
    @ObservedObject var player = AudioPlayer.shared

    private var total: Double { max(player.duration, 0.01) }

    var body: some View {
        HStack(spacing: 10) {
            Button { onLocate() } label: {
                Cover(key: song.albumCoverUrl)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                Text(song.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundColor(.white)

                Slider(value: Binding(
                    get: { min(max(player.currentTime, 0), total) },
                    set: { player.seek(to: $0) }
                ), in: 0...total)
                .tint(.white)
                .frame(height: 18)
                .disabled(player.duration <= 0)
            }

            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 42)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background { GlassBarBackground() }
    }
}

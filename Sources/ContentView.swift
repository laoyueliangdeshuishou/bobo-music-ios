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
                VStack(spacing: 16) { Image(systemName: "music.note.list").font(.system(size: 48, weight: .light)).opacity(0.4); Text(store.isLoading ? "正在加载…" : (store.isLoggedIn ? "喜欢的音乐里还没有歌曲" : "点左上角登录网易云音乐")).font(.subheadline).opacity(0.6) }.foregroundColor(.white)
            } else { AlbumCarouselView(albums: store.albums, locateTick: locateTick).id(store.uid).ignoresSafeArea() }
            VStack(spacing: 0) {
                HStack { Button { showLogin = true } label: { ZStack { Circle().fill(.white.opacity(0.12)).frame(width: 40, height: 40); if store.isLoggedIn && !store.avatarUrl.isEmpty { Cover(key: store.avatarUrl).frame(width: 40, height: 40).clipShape(Circle()) } else { Image(systemName: store.isLoggedIn ? "person.crop.circle.fill" : "info.circle").font(.system(size: 22)).foregroundColor(.white) } } }; Spacer() }.padding(.horizontal, 20).padding(.top, 12)
                Spacer()
                if let song = store.currentSong {
                    NowPlayingBar(song: song, onLocate: { locateTick += 1 })
                        .padding(.horizontal, 6)
                        .padding(.bottom, 0)
                        .background { GlassBarBackground(radius: 18).ignoresSafeArea(edges: .bottom) }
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
    private func bootstrap() { store.isLoggedIn = NeteaseAPI.shared.isLoggedIn(); store.uid = NeteaseAPI.shared.savedUID ?? 0; store.username = UserDefaults.standard.string(forKey: "netease_name") ?? ""; store.avatarUrl = NeteaseAPI.shared.savedAvatar; AudioPlayer.shared.onTrackEnded = { store.playNext() }; if store.isLoggedIn { if store.uid > 0 { store.restoreCache(uid: store.uid) }; refreshAvatar(); loadLiked() } }
    private func refreshAvatar() { Task { @MainActor in let url = await NeteaseAPI.shared.fetchAvatarURL(); if !url.isEmpty { store.avatarUrl = url } } }
    private func loadLiked() { guard let uid = NeteaseAPI.shared.savedUID, !store.isLoading else { return }; store.uid = uid; store.isLoading = true; store.errorText = ""; Task { @MainActor in defer { store.isLoading = false }; do { let songs = try await NeteaseAPI.shared.fetchLikedSongs(uid: uid); guard store.uid == uid, store.isLoggedIn else { return }; store.saveCache(uid: uid, songs: songs); if store.songs.map(\.id) != songs.map(\.id) { store.apply(songs: songs) } } catch { if store.albums.isEmpty { store.errorText = "加载失败:\(error.localizedDescription)" } } } }
    private func preloadNext() { guard let cur = store.currentSong else { return }; var upcoming: [NeteaseSong] = []; var last = cur; for _ in 0..<3 { guard let n = store.nextSongAfter(last) else { break }; upcoming.append(n); last = n }; guard let first = upcoming.first else { return }; AudioPlayer.shared.warmAddress(upcoming.map(\.id)); AudioPlayer.shared.warmAsset(for: first.id); CoverCache.shared.warm(upcoming.map(\.albumCoverUrl)) }
}

struct GlassBarBackground: View {
    var radius: CGFloat = 18

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Group {
            if #available(iOS 26.0, *) {
                shape.fill(.clear)
                    .glassEffect(.regular, in: shape)
                    .overlay(shape.stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            } else {
                Color.clear
                    .background(.ultraThinMaterial, in: shape)
                    .overlay(shape.stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            }
        }
    }
}

struct NowPlayingBar: View {
    let song: NeteaseSong
    var onLocate: () -> Void = {}
    @EnvironmentObject var store: AppStore
    @ObservedObject var player = AudioPlayer.shared
    @State private var isEditingProgress = false
    @State private var previewTime: Double = 0

    private var total: Double { max(player.duration, 0.01) }
    private var displayedProgress: Double {
        isEditingProgress ? previewTime : min(max(player.currentTime, 0), total)
    }

    var body: some View {
        HStack(spacing: 14) {
            Button { onLocate() } label: {
                Cover(key: song.albumCoverUrl)
                    .frame(width: 68, height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("定位到当前歌曲")

            VStack(alignment: .leading, spacing: 5) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.name)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundColor(.white)
                    Text(song.artist)
                        .font(.system(size: 12, weight: .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundColor(.white.opacity(0.68))
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Slider(
                    value: Binding(
                        get: { displayedProgress },
                        set: { previewTime = $0 }
                    ),
                    in: 0...total,
                    onEditingChanged: { editing in
                        if editing {
                            previewTime = min(max(player.currentTime, 0), total)
                            isEditingProgress = true
                        } else {
                            let target = min(max(previewTime, 0), total)
                            isEditingProgress = false
                            player.seek(to: target)
                        }
                    }
                )
                .tint(.white)
                .controlSize(.regular)
                .disabled(player.duration <= 0)
                .accessibilityLabel("播放进度")

                HStack {
                    Text(Self.timeString(displayedProgress))
                    Spacer(minLength: 16)
                    Text(Self.timeString(player.duration))
                }
                .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                .foregroundColor(.white.opacity(0.72))
            }
            .frame(maxWidth: .infinity, minHeight: 68)

            HStack(spacing: 17) {
                Button { store.playPrevious() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 23, weight: .semibold))
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("上一首")

                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 27, weight: .bold))
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                Button { store.playNext() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 23, weight: .semibold))
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("下一首")
            }
            .foregroundColor(.white)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background { GlassBarBackground(radius: 18) }
        .onChange(of: song.id) { _ in
            isEditingProgress = false
            previewTime = 0
        }
    }

    private static func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let value = Int(seconds)
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

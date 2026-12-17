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
                // 不再用 locateTick 重建视图,而是把它作为触发信号传入,由转盘自己平滑滑动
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
                                Image(systemName: store.isLoggedIn
                                      ? "person.crop.circle.fill" : "info.circle")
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
                        .padding(.bottom, 14)
                }
            }
        }
        .sheet(isPresented: $showLogin) {
            LoginView().environmentObject(store)
        }
        .onAppear(perform: bootstrap)
        .onChange(of: showLogin) { shown in
            if !shown && store.isLoggedIn {
                loadLiked()
            }
        }
        .onChange(of: store.isLoggedIn) { loggedIn in
            if loggedIn && store.avatarUrl.isEmpty { refreshAvatar() }
        }
        .onChange(of: scenePhase) { phase in
            // 回到前台时重新同步红心歌曲
            if phase == .active && store.isLoggedIn {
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
        store.avatarUrl = NeteaseAPI.shared.savedAvatar
        AudioPlayer.shared.onTrackEnded = { store.playNext() }
        if store.isLoggedIn {
            // 先用本地缓存立刻显示,不用等网络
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
                // 没有变化时不替换,避免转盘无谓刷新
                if store.songs.map(\.id) != songs.map(\.id) {
                    store.apply(songs: songs)
                }
            } catch {
                // 已有缓存内容时,后台刷新失败不打扰用户
                if store.albums.isEmpty {
                    store.errorText = "加载失败:\(error.localizedDescription)"
                }
            }
        }
    }

    /// 预加载后续 3 首的播放地址,并预热下一首的音频资源与封面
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

// MARK: - Liquid Glass 背景(iOS 26+ 用 glassEffect,低版本回退到毛玻璃)

struct GlassBarBackground: View {
    var radius: CGFloat = 26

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
    @EnvironmentObject var store: AppStore
    @ObservedObject var player = AudioPlayer.shared
    @State private var isScrubbing = false
    @State private var previewTime: Double = 0

    private var total: Double { max(player.duration, 0.01) }
    private var displayedTime: Double {
        isScrubbing ? previewTime : min(max(player.currentTime, 0), total)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button { onLocate() } label: {
                Cover(key: song.albumCoverUrl)
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("定位当前专辑")

            VStack(alignment: .leading, spacing: 7) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .foregroundColor(.white)
                    Text(song.artist)
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundColor(.white.opacity(0.62))
                }

                VStack(spacing: 1) {
                    progressControl
                    HStack {
                        Text(Self.format(displayedTime))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(Self.format(player.duration))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.white.opacity(0.58))
                }

                HStack(spacing: 30) {
                    Button { store.playPrevious() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 30, height: 28)
                    }
                    .accessibilityLabel("上一首")

                    Button { player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 34, height: 28)
                    }
                    .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                    Button { store.playNext() } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 30, height: 28)
                    }
                    .accessibilityLabel("下一首")
                }
                .buttonStyle(.plain)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background { GlassBarBackground(radius: 22) }
    }

    private var progressControl: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let progress = min(max(displayedTime / total, 0), 1)
            let thumbX = width * progress

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: 2)

                Capsule()
                    .fill(Color.white.opacity(0.9))
                    .frame(width: max(2, thumbX), height: 2)

                Circle()
                    .fill(Color.white)
                    .frame(width: 8, height: 8)
                    .position(x: min(max(thumbX, 4), max(width - 4, 4)), y: 9)
            }
            .frame(height: 18)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard player.duration > 0 else { return }
                        isScrubbing = true
                        previewTime = min(max(value.location.x / width, 0), 1) * total
                    }
                    .onEnded { value in
                        guard player.duration > 0 else {
                            isScrubbing = false
                            return
                        }
                        let finalProgress = min(max(value.location.x / width, 0), 1)
                        let finalTime = finalProgress * total
                        previewTime = finalTime
                        isScrubbing = false
                        player.seek(to: finalTime)
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("播放进度")
            .accessibilityValue("\(Self.format(displayedTime)) / \(Self.format(player.duration))")
        }
        .frame(height: 18)
        .disabled(player.duration <= 0)
    }

    private static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

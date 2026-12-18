import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showLogin = false
    @State private var locateTick = 0
    @State private var transitionStage: PlaybackTransitionStage = .idle
    @State private var transitionTask: Task<Void, Never>?
    @ObservedObject private var player = AudioPlayer.shared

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
                AlbumCarouselView(albums: store.albums, locateTick: locateTick, transitionStage: transitionStage)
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
                .opacity(transitionStage == .idle ? 1 : 0)
                .animation(.easeInOut(duration: 0.28), value: transitionStage)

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
        .onChange(of: verticalSizeClass) { sizeClass in
            if sizeClass == .compact && player.isPlaying && store.autoLandscapePlayback {
                revealLandscapeLayers()
            } else if sizeClass != .compact && (!player.isPlaying || !store.autoLandscapePlayback) {
                withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.30)) {
                    transitionStage = .idle
                }
            }
        }
        .onChange(of: player.isPlaying) { isPlaying in
            coordinatePlaybackOrientation(isPlaying: isPlaying, enabled: store.autoLandscapePlayback)
        }
        .onChange(of: store.autoLandscapePlayback) { enabled in
            coordinatePlaybackOrientation(isPlaying: player.isPlaying, enabled: enabled)
        }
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
                store.retryPendingPlayHistory()
            }
        }
        .onChange(of: store.currentSong?.id) { _ in
            preloadNext()
        }
    }

    /// 播放先行，方向请求与视觉阶段并行；不等待旋转完成才更新曲目或播放栏。
    private func coordinatePlaybackOrientation(isPlaying: Bool, enabled: Bool) {
        transitionTask?.cancel()
        guard enabled else {
            if isPlaying && verticalSizeClass == .compact {
                // 用户关闭自动横屏时，同样先收起横屏装饰，再回到竖屏。
                transitionTask = Task { @MainActor in
                    withAnimation(.easeInOut(duration: 0.18)) { transitionStage = .far }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.20)) { transitionStage = .near }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.24)) { transitionStage = .center }
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard !Task.isCancelled else { return }
                    PlaybackOrientation.apply(isPlaying: true, enabled: false)
                }
            } else {
                withAnimation(.easeInOut(duration: 0.24)) { transitionStage = .idle }
                PlaybackOrientation.apply(isPlaying: isPlaying, enabled: false)
            }
            return
        }

        if isPlaying {
            withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.30)) {
                transitionStage = .center
            }
            // 立即请求系统旋转，绝不让音频启动等待动画。
            PlaybackOrientation.apply(isPlaying: true, enabled: true)
            if verticalSizeClass == .compact { revealLandscapeLayers() }
        } else {
            // 反向收起：先撤去倒影和远侧卡片，再收近侧卡片，最后请求竖屏。
            transitionTask = Task { @MainActor in
                withAnimation(.easeInOut(duration: 0.18)) { transitionStage = .far }
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.20)) { transitionStage = .near }
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.28)) {
                    transitionStage = .center
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled else { return }
                PlaybackOrientation.apply(isPlaying: false, enabled: true)
            }
        }
    }

    /// 横屏系统布局稳定后按层级展开：中心 -> 近侧 -> 远侧 -> 倒影。
    private func revealLandscapeLayers() {
        transitionTask?.cancel()
        transitionTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.34)) {
                transitionStage = .near
            }
            try? await Task.sleep(nanoseconds: 110_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.38)) { transitionStage = .far }
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.46)) { transitionStage = .reflection }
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
            if store.uid > 0 {
                // 本地封面由可见 Cover 直接从磁盘读取；完整缺失项预加载统一在网络同步后启动。 
                store.restoreCache(uid: store.uid)
            }
            refreshAvatar()
            loadLiked()
            store.retryPendingPlayHistory()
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
                store.recordLibrarySync(uid: uid)
                // 没有变化时不替换,避免转盘无谓刷新
                if store.songs.map(\.id) != songs.map(\.id) {
                    store.apply(songs: songs)
                }
                startCoverPreload(store.albums)
                await store.refreshLibraryCacheStatus()
            } catch {
                // 已有缓存内容时,后台刷新失败不打扰用户
                if store.albums.isEmpty {
                    store.errorText = "加载失败:\(error.localizedDescription)"
                }
            }
        }
    }

    /// 后台预加载全部喜欢歌曲的封面；磁盘中已存在的图片会自动跳过。
    private func startCoverPreload(_ albums: [NeteaseAlbum]) {
        guard !albums.isEmpty else { return }
        CoverPreloadCoordinator.shared.configure(albums: albums) { completed, total in
            store.updateCoverPreloadProgress(completed: completed, total: total)
            if completed >= total {
                Task { await store.refreshLibraryCacheStatus() }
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
    }
}

/// 根据播放状态请求系统切换界面方向。应用仍支持用户手动旋转。
enum PlaybackTransitionStage: Int {\n    case idle = 0\n    case center = 1\n    case near = 2\n    case far = 3\n    case reflection = 4\n}\n\nenum PlaybackOrientation {
    static func apply(isPlaying: Bool, enabled: Bool) {
        let mask: UIInterfaceOrientationMask =
            enabled && isPlaying ? [.landscapeLeft, .landscapeRight] : .portrait

        DispatchQueue.main.async {
            let scenes = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .filter { $0.activationState == .foregroundActive }

            for scene in scenes {
                // 避免重复请求当前方向，减少播放状态连续变化时的布局抖动。
                let current = scene.interfaceOrientation
                let alreadyInRequestedOrientation =
                    mask == .portrait ? current.isPortrait : current.isLandscape
                guard !alreadyInRequestedOrientation else { continue }

                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                    print("BOBO MUSIC orientation update failed: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - Liquid Glass 背景(iOS 26+ 用 glassEffect,低版本回退到毛玻璃)

struct GlassBarBackground: View {
    var radius: CGFloat = 26

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            Color.clear.background(.ultraThinMaterial, in: shape)

            shape.fill(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.045),
                        Color.black.opacity(0.075),
                        Color.black.opacity(0.16)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        }
        .clipShape(shape)
    }
}

struct NowPlayingBar: View {
    let song: NeteaseSong
    var onLocate: () -> Void = {}
    @EnvironmentObject var store: AppStore
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ObservedObject var player = AudioPlayer.shared
    @State private var isScrubbing = false
    @State private var previewTime: Double = 0

    private var isCompactLandscape: Bool { verticalSizeClass == .compact }
    private var coverSize: CGFloat { isCompactLandscape ? 43 : 50 }
    private var total: Double { max(player.duration, 0.01) }
    private var displayedTime: Double {
        isScrubbing ? previewTime : min(max(player.currentTime, 0), total)
    }

    var body: some View {
        HStack(spacing: isCompactLandscape ? 10 : 16) {
            Button { onLocate() } label: {
                Cover(key: song.albumCoverUrl)
                    .frame(width: coverSize, height: coverSize)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .offset(y: 0)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("定位当前专辑")

            VStack(alignment: .center, spacing: isCompactLandscape ? 2 : 5) {
                if isCompactLandscape {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(song.name)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .foregroundColor(.white)
                            .layoutPriority(1)
                        Text(song.artist)
                            .font(.system(size: 9, weight: .regular))
                            .lineLimit(1)
                            .foregroundColor(.white.opacity(0.58))
                            .layoutPriority(0)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .offset(y: 1)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(song.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundColor(.white)
                            .layoutPriority(1)
                        Text(song.artist)
                            .font(.system(size: 10.5, weight: .regular))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundColor(.white.opacity(0.60))
                            .layoutPriority(0)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                }

                if isCompactLandscape {
                    HStack(spacing: 7) {
                        Text(Self.format(displayedTime))
                            .font(.system(size: 8, weight: .regular, design: .monospaced))
                            .foregroundColor(.white.opacity(0.58))
                            .fixedSize()
                        progressControl
                            .frame(maxWidth: .infinity)
                        Text(Self.format(player.duration))
                            .font(.system(size: 8, weight: .regular, design: .monospaced))
                            .foregroundColor(.white.opacity(0.58))
                            .fixedSize()
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 10)
                    .padding(.horizontal, 3)
                } else {
                    HStack(spacing: 8) {
                        Text(Self.format(displayedTime))
                            .font(.system(size: 9, weight: .regular, design: .monospaced))
                            .foregroundColor(.white.opacity(0.58))
                            .frame(width: 30, alignment: .leading)
                        progressControl
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 3)
                        Text(Self.format(player.duration))
                            .font(.system(size: 9, weight: .regular, design: .monospaced))
                            .foregroundColor(.white.opacity(0.58))
                            .frame(width: 30, alignment: .trailing)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 12)
                    .padding(.horizontal, 2)
                }

                HStack(spacing: isCompactLandscape ? 22 : 34) {
                    Button { store.playPrevious() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: isCompactLandscape ? 18 : 16.5, weight: .medium))
                            .frame(width: isCompactLandscape ? 34 : 27, height: isCompactLandscape ? 25 : 28)
                    }
                    .accessibilityLabel("上一首")

                    Button { player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: isCompactLandscape ? 22 : 19, weight: .semibold))
                            .frame(width: isCompactLandscape ? 38 : 30, height: isCompactLandscape ? 27 : 28)
                    }
                    .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                    Button { store.playNext() } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: isCompactLandscape ? 18 : 16.5, weight: .medium))
                            .frame(width: isCompactLandscape ? 34 : 27, height: isCompactLandscape ? 27 : 28)
                    }
                    .accessibilityLabel("下一首")
                }
                .buttonStyle(.plain)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, isCompactLandscape ? 3 : 0)
                .offset(y: isCompactLandscape ? -1 : 0)
            }
        }
        .padding(.horizontal, isCompactLandscape ? 13 : 12)
        .padding(.top, isCompactLandscape ? 0 : 8)
        .padding(.bottom, isCompactLandscape ? 0 : 8)
        .frame(maxWidth: isCompactLandscape ? 480 : .infinity)
        .background { GlassBarBackground(radius: isCompactLandscape ? 20 : 22) }
        .frame(maxWidth: .infinity, alignment: .center)
        .animation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.42), value: verticalSizeClass)
    }

    private var progressControl: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let progress = min(max(displayedTime / total, 0), 1)
            let thumbX = width * progress

            let trackHeight: CGFloat = isCompactLandscape ? 1.6 : 1.8
            let controlHeight: CGFloat = isCompactLandscape ? 8 : 10

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: trackHeight)

                Capsule()
                    .fill(Color.white.opacity(0.9))
                    .frame(width: max(2, thumbX), height: trackHeight)

                Circle()
                    .fill(Color.white)
                    .frame(width: isCompactLandscape ? 6 : 8, height: isCompactLandscape ? 6 : 8)
                    .position(x: min(max(thumbX, isCompactLandscape ? 3 : 4), max(width - (isCompactLandscape ? 3 : 4), isCompactLandscape ? 3 : 4)), y: controlHeight / 2)
            }
            .frame(height: controlHeight)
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
        .frame(height: isCompactLandscape ? 8 : 10)
        .disabled(player.duration <= 0)
    }

    private static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

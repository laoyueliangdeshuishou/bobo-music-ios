import AVFoundation
import Combine
import MediaPlayer
import UIKit

@MainActor
final class AudioPlayer: ObservableObject {
    static let shared = AudioPlayer()

    @Published private(set) var isPlaying = false
    @Published private(set) var isStopped = true
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0

    private let player = AVPlayer()
    private var endToken: NSObjectProtocol?
    private var interruptionToken: NSObjectProtocol?
    private var timeToken: Any?
    private var urls: [Int: URL] = [:]
    private var stamps: [Int: Date] = [:]
    private var inflight: [Int: Task<URL?, Never>] = [:]
    private var assets: [URL: AVURLAsset] = [:]
    private var assetOrder: [URL] = []
    private let maximumCachedAssets = 12
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var nowPlayingKey = ""
    private var cacheSourceURL: URL?
    private var cacheQuality = 320000

    // 拖动进度期间,以目标位置为准,避免读到 seek 尚未完成时的旧进度而被拉回
    private var isSeeking = false
    private var seekTarget: Double = 0
    private var seekGeneration = 0

    var onTrackEnded: (() -> Void)?
    var onNextCommand: (() -> Void)?
    var onPreviousCommand: (() -> Void)?
    var onPlaybackStarted: ((Int) -> Void)?
    var onPlaybackFinished: ((Int, Int) -> Void)?

    private var trackingTrackID: Int?
    private var lastObservedMediaTime: Double?
    private var trackedPlaybackSeconds: Double = 0
    private var didReportPlaybackStart = false
    private var didReportPlaybackFinished = false

    /// 当前播放进度(秒)
    var currentSeconds: Double {
        if isSeeking { return seekTarget }
        let s = player.currentTime().seconds
        return s.isFinite ? s : 0
    }

    private init() {
        player.automaticallyWaitsToMinimizeStalling = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        observeInterruptions()
        setupRemoteCommands()
        setupTimeObserver()
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    /// 定时发布播放进度,供播放栏进度条使用
    private func setupTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                if !self.isSeeking {
                    let s = time.seconds
                    if s.isFinite { self.currentTime = max(0, s) }
                }
                self.updatePlaybackTracking(time.seconds)
            }
        }
    }

    private func updatePlaybackTracking(_ mediaTime: Double) {
        guard let trackID = trackingTrackID,
              isPlaying, !isSeeking, mediaTime.isFinite else {
            lastObservedMediaTime = nil
            return
        }

        if let previous = lastObservedMediaTime {
            let delta = mediaTime - previous
            // 只累计媒体时间自然、连续前进的部分；暂停、缓冲和 seek 不计入。
            if delta > 0, delta <= 3.0 {
                trackedPlaybackSeconds += delta
                if !didReportPlaybackStart {
                    didReportPlaybackStart = true
                    onPlaybackStarted?(trackID)
                    if let sourceURL = cacheSourceURL {
                        let quality = cacheQuality
                        Task {
                            await AudioFileCache.shared.enqueue(
                                songID: trackID, audioURL: sourceURL,
                                quality: quality, priority: .playing
                            )
                        }
                    }
                }
                reportPlaybackIfEligible(reachedNaturalEnd: false)
            }
        }
        lastObservedMediaTime = mediaTime
    }

    /// 网易云公示规则：歌曲累计收听至少 30 秒；不足 30 秒的歌曲须自然完整播放。
    private func reportPlaybackIfEligible(reachedNaturalEnd: Bool) {
        guard !didReportPlaybackFinished,
              let trackID = trackingTrackID,
              trackedPlaybackSeconds > 0 else { return }

        let reachedThirtySeconds = trackedPlaybackSeconds >= 30
        let completedShortTrack = reachedNaturalEnd &&
            duration.isFinite && duration > 0 && duration < 30

        guard reachedThirtySeconds || completedShortTrack else { return }
        didReportPlaybackFinished = true
        onPlaybackFinished?(trackID, max(1, Int(trackedPlaybackSeconds.rounded())))
    }

    /// 在暂停、停止、切歌或自然结束前补采最后一段真实媒体时间。
    private func finalizePlaybackTracking(reachedNaturalEnd: Bool) {
        if isPlaying {
            updatePlaybackTracking(player.currentTime().seconds)
        }
        reportPlaybackIfEligible(reachedNaturalEnd: reachedNaturalEnd)
    }

    // MARK: - 锁屏 / 控制中心

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.isEnabled = true
        c.pauseCommand.isEnabled = true
        c.togglePlayPauseCommand.isEnabled = true
        c.nextTrackCommand.isEnabled = true
        c.previousTrackCommand.isEnabled = true
        c.changePlaybackPositionCommand.isEnabled = true

        c.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onNextCommand?() }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPreviousCommand?() }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let t = e.positionTime
            Task { @MainActor in self?.seek(to: t) }
            return .success
        }
    }

    func seek(to seconds: Double) {
        let target = max(0, seconds)
        seekGeneration += 1
        let gen = seekGeneration
        isSeeking = true
        lastObservedMediaTime = nil
        seekTarget = target
        currentTime = target
        // 先把目标位置写入锁屏,进度条不会跳回旧位置
        refreshNowPlayingState()
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.seekGeneration == gen else { return }
                // 只有最后一次 seek 完成后才恢复读取真实进度
                self.isSeeking = false
                self.lastObservedMediaTime = self.isPlaying ? target : nil
                self.currentTime = target
                self.refreshNowPlayingState()
            }
        }
    }

    /// 设置锁屏显示的歌曲信息(含封面)
    func setNowPlaying(title: String, artist: String, album: String, coverUrl: String) {
        nowPlayingKey = "\(title)|\(artist)|\(coverUrl)"
        let key = nowPlayingKey
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0
        ]
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if let img = CoverCache.shared.cached(coverUrl) {
            info[MPMediaItemPropertyArtwork] = Self.artwork(img)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        // 锁屏封面复用轮播墙的持久化缓存与共享下载池，避免重启后重复下载。
        guard CoverCache.shared.cached(coverUrl) == nil else { return }
        Task { @MainActor in
            guard let img = await CoverCache.shared.load(coverUrl),
                  self.nowPlayingKey == key else { return }
            var current = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            current[MPMediaItemPropertyArtwork] = Self.artwork(img)
            MPNowPlayingInfoCenter.default().nowPlayingInfo = current
        }
    }

    private static func artwork(_ img: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: img.size) { _ in img }
    }

    private func refreshNowPlayingState() {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentSeconds
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    /// 读取总时长并写入锁屏与播放栏
    private func publishDuration(asset: AVAsset, item: AVPlayerItem) {
        Task {
            guard let d = try? await asset.load(.duration) else { return }
            let s = d.seconds
            guard s.isFinite, s > 0, self.player.currentItem === item else { return }
            self.duration = s
            var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            info[MPMediaItemPropertyPlaybackDuration] = s
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = self.currentSeconds
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }

    // MARK: - 切歌期间的后台任务(防止锁屏时歌曲播完后 App 被挂起)

    private func beginTransition() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "next-track") { [weak self] in
            Task { @MainActor in self?.endTransition() }
        }
    }

    private func endTransition() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    private func observeInterruptions() {
        interruptionToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let optRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume)
            Task { @MainActor in
                guard let self else { return }
                if type == .began {
                    self.isPlaying = false
                    CoverPreloadCoordinator.shared.setPlaybackBusy(false)
                    self.lastObservedMediaTime = nil
                    self.refreshNowPlayingState()
                } else if shouldResume, self.player.currentItem != nil {
                    self.activateSession()
                    self.player.play()
                    self.isPlaying = true
                    CoverPreloadCoordinator.shared.setPlaybackBusy(true)
                    self.lastObservedMediaTime = nil
                    self.refreshNowPlayingState()
                }
            }
        }
    }

    // MARK: - 播放地址缓存（同一首歌一小时内直接命中，不再等网络）

    func address(for id: Int) async -> URL? {
        if let hit = urls[id], Date().timeIntervalSince(stamps[id] ?? .distantPast) < 3600 {
            return hit
        }
        if let job = inflight[id] { return await job.value }
        let job = Task<URL?, Never> {
            guard let url = try? await NeteaseAPI.shared.fetchSongURL(id: id) else { return nil }
            self.remember(id: id, url: url)
            return url
        }
        inflight[id] = job
        let url = await job.value
        inflight[id] = nil
        return url
    }

    private func remember(id: Int, url: URL) {
        urls[id] = url
        stamps[id] = Date()
        if urls.count > 400 {
            urls.removeAll(keepingCapacity: true)
            stamps.removeAll(keepingCapacity: true)
        }
    }

    func warmAddress(_ ids: [Int]) {
        for id in ids where urls[id] == nil && inflight[id] == nil {
            Task { _ = await address(for: id) }
        }
    }

    // MARK: - 音频资源预热（提前建立连接、读取头部信息）

    /// 解析地址后,为该歌曲预热 AVURLAsset,切歌时可更快起播
    func warmAsset(for id: Int) {
        Task {
            guard let url = await address(for: id) else { return }
            if assets[url] != nil {
                touchAsset(for: url)
                return
            }
            let asset = AVURLAsset(url: url)
            guard (try? await asset.load(.isPlayable)) == true else { return }
            retainAsset(asset, for: url)
        }
    }

    private func touchAsset(for url: URL) {
        guard assets[url] != nil else { return }
        assetOrder.removeAll { $0 == url }
        assetOrder.append(url)
    }

    private func retainAsset(_ asset: AVURLAsset, for url: URL) {
        assets[url] = asset
        assetOrder.removeAll { $0 == url }
        assetOrder.append(url)
        while assetOrder.count > maximumCachedAssets {
            let evicted = assetOrder.removeFirst()
            assets[evicted] = nil
        }
    }

    // MARK: - 播放控制

    func play(url: URL, trackID: Int? = nil, cacheSourceURL sourceURL: URL? = nil, quality: Int = 320000) {
        // 切歌前先结算上一首已真实听到的时长；短歌只有自然完整播放才会通过门槛。
        finalizePlaybackTracking(reachedNaturalEnd: false)
        activateSession()
        trackingTrackID = trackID
        cacheSourceURL = sourceURL ?? (url.isFileURL ? nil : url)
        cacheQuality = quality
        if let trackID, let cacheSourceURL {
            Task {
                await AudioFileCache.shared.setActivePlayback(
                    songID: trackID, audioURL: cacheSourceURL, quality: quality
                )
            }
        } else {
            Task { await AudioFileCache.shared.clearActivePlayback() }
        }
        lastObservedMediaTime = nil
        didReportPlaybackStart = false
        didReportPlaybackFinished = false
        trackedPlaybackSeconds = 0
        // 新歌开始,丢弃上一首未完成的拖动状态
        seekGeneration += 1
        isSeeking = false
        currentTime = 0
        duration = 0
        let asset: AVURLAsset
        if let cached = assets[url] {
            asset = cached
            touchAsset(for: url)
        } else {
            asset = AVURLAsset(url: url)
            retainAsset(asset, for: url)
        }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 20
        // 复用同一个播放器,只替换当前条目,保持音频输出不中断
        player.replaceCurrentItem(with: item)
        attachEndObserver(to: item)
        player.volume = 1.0
        player.play()
        isStopped = false
        isPlaying = true
        CoverPreloadCoordinator.shared.setPlaybackBusy(true)
        refreshNowPlayingState()
        publishDuration(asset: asset, item: item)
        // 新歌已开始播放,音频后台模式接管,释放临时后台任务
        endTransition()
    }

    func pause() {
        finalizePlaybackTracking(reachedNaturalEnd: false)
        player.pause()
        isPlaying = false
        CoverPreloadCoordinator.shared.setPlaybackBusy(false)
        lastObservedMediaTime = nil
        refreshNowPlayingState()
    }

    func resume() {
        activateSession()
        player.play()
        isStopped = false
        isPlaying = true
        CoverPreloadCoordinator.shared.setPlaybackBusy(true)
        lastObservedMediaTime = nil
        refreshNowPlayingState()
    }

    func toggle() {
        if isPlaying { pause() } else { resume() }
    }

    func stop() {
        finalizePlaybackTracking(reachedNaturalEnd: false)
        player.pause()
        player.replaceCurrentItem(with: nil)
        clearEndObserver()
        isPlaying = false
        isStopped = true
        CoverPreloadCoordinator.shared.setPlaybackBusy(false)
        trackingTrackID = nil
        lastObservedMediaTime = nil
        didReportPlaybackStart = false
        didReportPlaybackFinished = false
        trackedPlaybackSeconds = 0
        seekGeneration += 1
        isSeeking = false
        currentTime = 0
        duration = 0
        nowPlayingKey = ""
        cacheSourceURL = nil
        Task { await AudioFileCache.shared.clearActivePlayback() }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        endTransition()
    }

    // MARK: - 自动连播

    private func attachEndObserver(to item: AVPlayerItem?) {
        clearEndObserver()
        endToken = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // 先申请后台时间,再去取下一首的地址并起播
                self.beginTransition()
                self.finalizePlaybackTracking(reachedNaturalEnd: true)
                self.isPlaying = false
                self.onTrackEnded?()
            }
        }
    }

    private func clearEndObserver() {
        if let t = endToken {
            NotificationCenter.default.removeObserver(t)
            endToken = nil
        }
    }
}

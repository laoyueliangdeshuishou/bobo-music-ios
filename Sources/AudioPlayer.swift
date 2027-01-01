import AVFoundation
import Combine
import MediaPlayer
import UIKit

/// 播放进度时钟:每 0.5 秒更新一次,只让进度条/歌词等小视图观察。
/// 若挂在 AudioPlayer 上,ContentView/轮播/播放栏整体观察 player 时
/// 每次进度更新都会牵连整页重绘,是全程一卡一卡的主因之一。
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var currentTime: Double = 0
}

@MainActor
final class AudioPlayer: ObservableObject {
    static let shared = AudioPlayer()

    @Published private(set) var isPlaying = false
    @Published private(set) var isStopped = true
    @Published private(set) var duration: Double = 0
    /// 进度单独发布,观察范围隔离到进度小视图(见 PlaybackClock)。
    let clock = PlaybackClock()
    private(set) var currentTime: Double {
        get { clock.currentTime }
        set { clock.currentTime = newValue }
    }

    // 媒体服务重置后旧播放器失效，须能整体重建，故为 var
    private var player = AVPlayer()
    private var endToken: NSObjectProtocol?
    private var itemFailureToken: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var interruptionToken: NSObjectProtocol?
    private var routeChangeToken: NSObjectProtocol?
    private var mediaServicesResetToken: NSObjectProtocol?
    private var timeToken: Any?
    private var durationTask: Task<Void, Never>?
    private var durationTimeoutTask: Task<Void, Never>?
    private var watchdogLastMediaTime: Double?
    private var watchdogLastProgressAt = Date()
    private var watchdogRetryCount = 0
    private var watchdogTimer: Timer?
    private var handlingFailureItem: ObjectIdentifier?
    private let playbackStallTimeout: TimeInterval = 8
    private let bufferingStallTimeout: TimeInterval = 20
    private var urls: [Int: SongPlaybackSource] = [:]
    private var stamps: [Int: Date] = [:]
    private var inflight: [Int: Task<SongPlaybackSource?, Never>] = [:]
    /// 地址代次：淘汰/清缓存/LRU 淘汰时递增，在途请求完成时
    /// 代次已变则结果不写回缓存（取消只是协作式，请求仍可能
    /// 成功返回）。inflightGenerations 记每个在途任务的代次，
    /// 完成清理时只删自己的登记，不误删淘汰后新起的任务。
    private var addressGenerations: [Int: Int] = [:]
    private var inflightGenerations: [Int: Int] = [:]
    /// 预热 asset 纪元：任一 asset 被淘汰/全清时递增，在途预热
    /// 完成时纪元已变则不把已淘汰的 asset 写回。
    private var assetEpoch = 0
    private var assets: [URL: AVURLAsset] = [:]
    private var assetOrder: [URL] = []
    private var assetStamps: [URL: Date] = [:]
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var nowPlayingKey = ""
    private var cacheSourceURL: URL?
    // 当前 item 实际播放的地址（可能是本地缓存文件，与 cacheSourceURL 不同），
    // 媒体服务重置后靠它原样重建 item
    private var currentURL: URL?
    private var cacheQuality = 320000
    // 当前曲预期时长（秒），入队缓存时透传作落盘时长比对；未知为 nil。
    private var cacheExpectedDuration: Double?
    // 当前曲目是否在播本地缓存文件，及其是否已用远程地址自愈重试过。
    // 只有本地源硬失败才删缓存重试，每曲至多一次，防死循环。
    private var currentSourceIsLocalFile = false
    private var didRetryAfterLocalCacheFailure = false
    /// 媒体服务重置恢复代次与占位 item：恢复期间占位 item（旧
    /// 签名地址）失败不跳歌，等重新取址后原位换新 item 续播；
    /// 切歌/停止递增代次作废在途恢复。
    private var mediaResetRecoveryGeneration = 0
    private var mediaResetRecoveryItemID: ObjectIdentifier?

    // 中断结束但系统要求不自动恢复时，记录待恢复标志
    // App 切回前台后会检查并自动续播
    private var pendingResumeAfterInterruption = false

    // 中断开始前是否正在播放的快照。只有此前在播，中断结束才允许
    // 自动续播或置待恢复标志；手动暂停后接电话，挂断不能自己响起来。
    private var wasPlayingBeforeInterruption = false

    /// 进入暂停/中断的时刻。远程签名地址约 20 分钟过期、缓冲仅预取
    /// 20 秒，暂停超 10 分钟恢复时旧 item 多半已失效，须重拉续播。
    private var pausedAt: Date?
    /// 暂停中 item 失败、回前台时只标记待恢复（不擅自开播）；
    /// 下次 resume() 消费此标记，原地重拉地址并 seek 回原位置。
    private(set) var needsRecovery = false

    func markNeedsRecovery() {
        needsRecovery = true
    }

    // 拖动进度期间,以目标位置为准,避免读到 seek 尚未完成时的旧进度而被拉回
    private var isSeeking = false
    private var seekTarget: Double = 0
    private var seekGeneration = 0

    var onTrackEnded: (() -> Void)?
    /// 用户暂停/停止时通知 AppStore 作废待起播的查缓存/取址任务，
    /// 避免地址迟到返回后覆盖暂停/停止意图抢播。
    var onPauseOrStop: (() -> Void)?
    /// 起播后失败（item 失败/播到一半失败/看门狗超时）：与自然播完分开，
    /// 由 AppStore 计入自动连播失败上限后再决定跳歌或停播。
    var onPlaybackFailed: (() -> Void)?
    /// resume() 时 item 已无/已失败/已播完/暂停过久：由 AppStore
    /// 重拉地址、重建 item 并 seek 到快照位置（秒）续播，避免无声假播。
    var onResumeWithoutItem: ((Double) -> Void)?
    var onNextCommand: (() -> Void)?
    var onPreviousCommand: (() -> Void)?
    var onPlaybackStarted: ((Int) -> Void)?
    var onPlaybackFinished: ((Int, Int) -> Void)?

    /// 当前播放流的实际码率（bps，取址接口 br）；上报上下文组装时读取。
    var currentBitrate: Int { cacheQuality }

    private var trackingTrackID: Int?
    private var lastObservedMediaTime: Double?
    private var trackedPlaybackSeconds: Double = 0
    private var didReportPlaybackStart = false
    private var didReportPlaybackFinished = false

    /// 当前播放的 AVPlayerItem 是否处于失败状态。
    /// 回到前台时若为 true，需重新调用 AppStore.play() 重拉 URL 并重建 item。
    var currentItemFailed: Bool {
        guard let item = player.currentItem else { return !isStopped }
        return item.status == .failed
    }

    /// 当前 AVPlayerItem 实际对应的歌曲 id（在播或暂停中）。
    /// 已停止、item 失败或已自然播完时为 nil：这些状态下切歌取址失败
    /// 不能回滚到这首歌，应明确停播。快速连切时以此为准，避免回滚到
    /// 中间点选、从未真正播放过的歌曲。
    var currentItemTrackID: Int? {
        guard !isStopped, let item = player.currentItem,
              item.status != .failed else { return nil }
        let itemDuration = item.duration.seconds
        if itemDuration.isFinite, itemDuration > 0,
           currentSeconds >= itemDuration - 0.5 {
            return nil
        }
        return trackingTrackID
    }

    /// 当前播放进度(秒)
    var currentSeconds: Double {
        if isSeeking { return seekTarget }
        let s = player.currentTime().seconds
        return s.isFinite ? s : 0
    }

    private init() {
        // 允许 AVPlayer 在缓冲不足时自动等待，后台弱网时不会立即停止
        player.automaticallyWaitsToMinimizeStalling = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        observeInterruptions()
        observeRouteChanges()
        observeMediaServicesResets()
        setupRemoteCommands()
        setupTimeObserver()
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    /// 仅停止路径释放音频会话：通知其他 App 可恢复播放，并让系统
    /// 撤下本 App 的 Now Playing 条目。暂停不释放（锁屏条目与
    /// 续播意图都要保留），故 pause()/中断路径绝不调用这里。
    private func deactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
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

    /// 墙钟看门狗：独立于媒体时间推进的 Timer。
    /// 周期时间观察者随媒体时间触发，缓冲卡死/首帧未到时可能停来，
    /// 故看门狗改由约 2 秒的墙钟 Timer 驱动；阈值与重试/跳歌逻辑不变。
    private func startWatchdogTimer() {
        guard watchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.checkPlaybackProgress(self.player.currentTime().seconds)
            }
        }
        // .common 模式保证滚动等 RunLoop 模式切换时仍能触发
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdogTimer() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    /// 只在播放意图仍然有效时检测卡顿；缓冲状态给予更长等待时间。
    private func checkPlaybackProgress(_ mediaTime: Double) {
        guard isPlaying, !isStopped,
              let item = player.currentItem else {
            watchdogLastMediaTime = nil
            watchdogLastProgressAt = Date()
            return
        }

        let now = Date()
        // seek 中、媒体时间非有限或 item 已失败时不刷新「有进展」计时，
        // 但仍走下面的超时判定：否则 seek 回调不回、首帧未到时
        // 看门狗会被无限推迟，正是要防的无声卡死。
        if !isSeeking, mediaTime.isFinite, item.status != .failed {
            if let previous = watchdogLastMediaTime {
                if mediaTime - previous > 0.05 {
                    watchdogLastProgressAt = now
                    watchdogRetryCount = 0
                }
            }
            watchdogLastMediaTime = mediaTime
        }

        let isWaitingForMedia = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            || item.status == .unknown
        let timeout = isWaitingForMedia ? bufferingStallTimeout : playbackStallTimeout
        guard now.timeIntervalSince(watchdogLastProgressAt) >= timeout else { return }

        if watchdogRetryCount == 0 {
            watchdogRetryCount = 1
            // 重置计时器，给足一个完整超时周期再决定是否跳歌
            watchdogLastProgressAt = now
            activateSession()
            player.play()
        } else {
            advanceAfterPlaybackFailure(item)
        }
    }

    private func resetPlaybackWatchdog() {
        watchdogLastMediaTime = nil
        watchdogLastProgressAt = Date()
        watchdogRetryCount = 0
        handlingFailureItem = nil
    }

    /// 失败通知、KVO 与看门狗可能同时到达，按当前 item 做幂等保护。
    /// hardFailure 只来自 status == .failed 与 failedToPlayToEndTime；
    /// 看门狗卡顿不算硬失败，不会因此删掉好缓存（但若 item 本身已
    /// .failed，即使看门狗先到也按硬失败处理，免得幂等标记挡住 KVO）。
    private func advanceAfterPlaybackFailure(_ item: AVPlayerItem, hardFailure: Bool = false) {
        // 媒体重置恢复中：占位 item 用的是可能已过期的旧签名
        // 地址，它失败不跳下一首，等重新取址原位续播；取址也
        // 失败时由恢复任务清标记后再走这里。
        if mediaResetRecoveryItemID == ObjectIdentifier(item) { return }
        guard player.currentItem === item, isPlaying else { return }
        let identifier = ObjectIdentifier(item)
        guard handlingFailureItem != identifier else { return }
        handlingFailureItem = identifier
        stopWatchdogTimer()

        // 播放失败时清除当前歌曲的 URL 缓存，避免自动重试继续使用过期地址。
        if let trackID = trackingTrackID {
            evictAddress(for: trackID)
        }

        // 本地缓存文件硬失败：多半文件已损坏。删掉该条记录与文件，
        // 拉新鲜远程地址重试一次（带 cacheSourceURL 以便重新缓存），
        // 把「永久播不了」变成一次自动自愈；远程也失败才走跳歌。
        if hardFailure || item.status == .failed,
           currentSourceIsLocalFile,
           !didRetryAfterLocalCacheFailure,
           let trackID = trackingTrackID {
            didRetryAfterLocalCacheFailure = true
            let quality = cacheQuality
            beginTransition()
            Task { @MainActor in
                await AudioFileCache.shared.invalidate(songID: trackID, quality: quality)
                let source = await self.address(for: trackID)
                // 拉地址期间用户可能已切歌/暂停/停止，不抢播、不误跳。
                guard self.player.currentItem === item,
                      self.trackingTrackID == trackID, self.isPlaying else {
                    if self.player.currentItem === item { self.endTransition() }
                    return
                }
                guard let source else {
                    self.skipAfterPlaybackFailure()
                    return
                }
                // 重拉到试听源时只播不入缓存；非试听按实际码率重新缓存。
                self.play(url: source.url, trackID: trackID,
                          cacheSourceURL: source.isTrial ? nil : source.url,
                          quality: source.bitrate,
                          expectedDuration: self.cacheExpectedDuration,
                          isCacheFailureRetry: true)
            }
            return
        }

        skipAfterPlaybackFailure()
    }

    /// 原失败跳歌路径：结算听歌时长、暂停并通知 AppStore 计入自动连播
    /// 失败上限（本地缓存自愈重试也失败时同样走这里计数）。
    private func skipAfterPlaybackFailure() {
        beginTransition()
        finalizePlaybackTracking(reachedNaturalEnd: false)
        player.pause()
        isPlaying = false
        CoverPreloadCoordinator.shared.setPlaybackBusy(false)
        lastObservedMediaTime = nil
        refreshNowPlayingState()
        onPlaybackFailed?()
    }

    private func observePlaybackFailure(of item: AVPlayerItem) {
        clearPlaybackItemObservers()
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] observed, _ in
            guard let item else { return }
            let status = observed.status
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if status == .failed {
                    self.advanceAfterPlaybackFailure(item, hardFailure: true)
                }
            }
        }
        itemFailureToken = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            guard let item else { return }
            Task { @MainActor in
                guard let self else { return }
                self.advanceAfterPlaybackFailure(item, hardFailure: true)
            }
        }
    }

    private func clearPlaybackItemObservers() {
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let token = itemFailureToken {
            NotificationCenter.default.removeObserver(token)
            itemFailureToken = nil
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
                        // 入队前校验地址年龄：临界/已过期地址下载整曲易撞 403
                        // 静默失败。过期或与地址缓存不一致时先淘汰重拉新地址
                        // 再入队（不打扰正在播的 item）；拉取失败跳过本次缓存，
                        // 下次真实播放会重新入队。
                        let stamp = stamps[trackID]
                        let isFresh = urls[trackID]?.url == sourceURL
                            && stamp.map { Date().timeIntervalSince($0) < urlCacheTTL } == true
                        let expectedDuration = cacheExpectedDuration
                        Task { @MainActor in
                            var enqueueSource: SongPlaybackSource? = isFresh
                                ? SongPlaybackSource(url: sourceURL, bitrate: quality, isTrial: false)
                                : nil
                            if enqueueSource == nil {
                                self.evictAddress(for: trackID)
                                enqueueSource = await self.address(for: trackID)
                            }
                            // 重拉到试听源则不入缓存，避免试听片段毒化整曲缓存。
                            guard let enqueueSource, !enqueueSource.isTrial else { return }
                            await AudioFileCache.shared.enqueue(
                                songID: trackID, audioURL: enqueueSource.url,
                                quality: enqueueSource.bitrate, priority: .playing,
                                expectedDuration: expectedDuration
                            )
                        }
                    }
                }
            }
        }
        lastObservedMediaTime = mediaTime
    }

    /// 播放周期结算上报（PLD）：累计收听至少 30 秒才计入；
    /// 不足 30 秒的歌曲须自然完整播放。time 为真实累计播放秒数，
    /// 不在听满 30 秒时提前误报。暂停不结算，恢复后沿用同一周期。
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
    /// settle 为 true 时结算本周期上报；暂停只补采、不结算。
    private func finalizePlaybackTracking(reachedNaturalEnd: Bool, settle: Bool = true) {
        if isPlaying {
            updatePlaybackTracking(player.currentTime().seconds)
        }
        if settle {
            reportPlaybackIfEligible(reachedNaturalEnd: reachedNaturalEnd)
        }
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
        // seek 开始时重置看门狗计时，给 seek 一个完整超时周期；
        // seek 挂死超过阈值仍会被墙钟看门狗判定。
        resetPlaybackWatchdog()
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
                self.resetPlaybackWatchdog()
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
        // 锁屏封面复用 CoverCache 的 800px 展示图，与中心卡同一份已解码图片，
        // 不再单独下载原图、也不在主线程解码。
        let cachedImage = CoverCache.shared.cached(coverUrl)
        if let cachedImage {
            info[MPMediaItemPropertyArtwork] = Self.artwork(cachedImage)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        guard cachedImage == nil, !coverUrl.isEmpty else { return }
        Task {
            guard let img = await CoverCache.shared.load(coverUrl) else { return }
            // 歌已经切走就不再写入，避免旧封面覆盖新歌
            guard self.nowPlayingKey == key, !self.isStopped,
                  var cur = MPNowPlayingInfoCenter.default().nowPlayingInfo
            else { return }
            cur[MPMediaItemPropertyArtwork] = Self.artwork(img)
            MPNowPlayingInfoCenter.default().nowPlayingInfo = cur
        }
    }

    /// 切歌取址失败回滚时恢复旧歌的锁屏信息。
    /// setNowPlaying 把进度写成 0、速率写成 1.0（为新歌起播准备），
    /// 直接用它回滚会让锁屏进度跳回开头、暂停中的旧歌也显示为播放中，
    /// 故补回总时长并按实际进度/播放状态刷新一次。
    func restoreNowPlaying(title: String, artist: String, album: String, coverUrl: String) {
        // 已停止时不复活锁屏条目（回滚只发生在旧歌仍在播/暂停时）。
        guard !isStopped else { return }
        setNowPlaying(title: title, artist: artist, album: album, coverUrl: coverUrl)
        if duration.isFinite, duration > 0,
           var info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
        refreshNowPlayingState()
    }

    private static func artwork(_ img: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: img.size) { _ in img }
    }

    private func refreshNowPlayingState() {
        // stop 已清条目后绝不以空字典重建：只有进度/速率的空白
        // 条目会在锁屏复活。无条目或已停止时直接返回。
        guard !isStopped,
              var info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentSeconds
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    /// 读取总时长并写入锁屏与播放栏。加载失败/时长无效/超时
    /// 有限次重试（共 3 次，退避 1s/2s，每次换新 asset 避开
    /// 已取消/已坏的加载状态）；切歌/停止后旧重试按 item 守卫
    /// 放弃，不覆盖新歌时长。
    private func publishDuration(asset: AVAsset, item: AVPlayerItem) {
        publishDuration(asset: asset, item: item, attempt: 0)
    }

    private func publishDuration(asset: AVAsset, item: AVPlayerItem, attempt: Int) {
        durationTask?.cancel()
        durationTimeoutTask?.cancel()
        durationTask = Task { [weak self, weak item] in
            do {
                let loadedDuration = try await asset.load(.duration)
                guard !Task.isCancelled,
                      let self, let item,
                      self.player.currentItem === item else { return }
                let seconds = loadedDuration.seconds
                if seconds.isFinite, seconds > 0 {
                    self.duration = seconds
                    self.durationTimeoutTask?.cancel()
                    self.durationTimeoutTask = nil
                    // 时长迟到时条目可能已被 stop 清掉，不以空字典复活。
                    guard !self.isStopped,
                          var info = MPNowPlayingInfoCenter.default().nowPlayingInfo
                    else { return }
                    info[MPMediaItemPropertyPlaybackDuration] = seconds
                    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = self.currentSeconds
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                    return
                }
                // 时长无效（indefinite/NaN，远程流头部未就绪）：
                // 落到下方重试，不再一次判死留 0 时长。
            } catch {
                guard !Task.isCancelled,
                      let self, let item,
                      self.player.currentItem === item else { return }
            }
            guard let self, let item,
                  self.player.currentItem === item, !self.isStopped,
                  attempt + 1 < 3 else {
                self?.durationTimeoutTask?.cancel()
                self?.durationTimeoutTask = nil
                return
            }
            self.durationTimeoutTask?.cancel()
            self.durationTimeoutTask = nil
            try? await Task.sleep(
                nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
            guard !Task.isCancelled,
                  self.player.currentItem === item, !self.isStopped
            else { return }
            let retryAsset = (asset as? AVURLAsset)
                .map { AVURLAsset(url: $0.url) } ?? asset
            self.publishDuration(asset: retryAsset, item: item,
                                 attempt: attempt + 1)
        }
        durationTimeoutTask = Task { [weak self, weak item] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, let self, let item,
                  self.player.currentItem === item, !self.isStopped
            else { return }
            // 超时不判死：取消挂死的加载，有限次内换新 asset 重试。
            self.durationTask?.cancel()
            self.durationTask = nil
            self.durationTimeoutTask = nil
            guard attempt + 1 < 3 else { return }
            let retryAsset = (asset as? AVURLAsset)
                .map { AVURLAsset(url: $0.url) } ?? asset
            self.publishDuration(asset: retryAsset, item: item,
                                 attempt: attempt + 1)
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
                    // 先快照中断前是否在播，再清状态；中断结束只恢复此前在播的。
                    // 连续两次 began 时 isPlaying 已被首次清掉，不能覆盖首次快照。
                    if !self.wasPlayingBeforeInterruption {
                        self.wasPlayingBeforeInterruption =
                            self.isPlaying && !self.isStopped && self.player.currentItem != nil
                    }
                    // 中断开始：标记 isPlaying=false，不要在这里 pause()
                    // AVAudioSession 中断期间 player 已被系统暂停
                    self.isPlaying = false
                    // 记录中断开始时刻（连续 began 不覆盖首次；手动暂停
                    // 后来电则保留更早的暂停时刻，判定更保守）。
                    if self.pausedAt == nil { self.pausedAt = Date() }
                    self.stopWatchdogTimer()
                    CoverPreloadCoordinator.shared.setPlaybackBusy(false)
                    self.lastObservedMediaTime = nil
                    self.refreshNowPlayingState()
                } else {
                    // 中断结束：取出并复位快照，此前没在播（手动暂停/已停止）
                    // 就不自动续播，也不置待恢复标志。
                    let wasPlaying = self.wasPlayingBeforeInterruption
                    self.wasPlayingBeforeInterruption = false
                    guard wasPlaying else {
                        self.pendingResumeAfterInterruption = false
                        return
                    }
                    if shouldResume {
                        // 系统建议恢复：走 resume() 统一判定，长通话后
                        // item 已失效/暂停过久时重拉续播而非假播。
                        self.pendingResumeAfterInterruption = false
                        self.resume()
                    } else {
                        // 系统不建议自动恢复（例如用户手动挂断来电）
                        // 保存标志，等 App 进入前台后由 applicationDidBecomeActive 恢复
                        self.pendingResumeAfterInterruption = self.player.currentItem != nil
                    }
                }
            }
        }
    }

    /// 监听音频路由变化（耳机拔出等），拔出时暂停而不是直接停止
    private func observeRouteChanges() {
        routeChangeToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            Task { @MainActor in
                guard let self else { return }
                // 耳机/蓝牙断开时暂停（系统行为：老设备会自动暂停，新设备不一定）
                if reason == .oldDeviceUnavailable, self.isPlaying {
                    self.pause()
                }
            }
        }
    }

    /// 监听系统媒体服务重置（音频服务崩溃重启，罕见但真实存在）：
    /// 重置后旧 AVPlayer、item、asset 与会话全部失效，不重建就只能杀 App 恢复。
    private func observeMediaServicesResets() {
        mediaServicesResetToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleMediaServicesReset() }
        }
    }

    /// 媒体服务重置后原位重建播放器：快照位置与播放意图，换新 AVPlayer
    /// 与 item，seek 回快照位置后按原状态续播或保持暂停。
    /// 远程源另重新取址：旧签名地址可能已过期，占位 item 失败
    /// 不跳下一首，等新地址原位换 item 续播当前位置（见
    /// recoverAfterMediaReset）。不结算播放统计，当前歌曲视为
    /// 从未中断。
    private func handleMediaServicesReset() {
        mediaResetRecoveryGeneration += 1
        let recoveryGeneration = mediaResetRecoveryGeneration
        mediaResetRecoveryItemID = nil
        let resetTrackID = trackingTrackID
        let resetIsLocalFile = currentSourceIsLocalFile
        let wasPlaying = isPlaying && !isStopped
        // 拖动中以目标位置为准，否则用最近一次发布的进度（最多差约 0.5 秒）
        let position = max(0, isSeeking ? seekTarget : currentTime)
        let resumeURL = isStopped ? nil : currentURL
        let volume = player.volume

        // 先停看门狗并摘掉旧 item 的全部观察者，防止失效 item 的失败/结束
        // 通知误触发跳歌或重复上报；旧播放器的时间观察者一并移除。
        stopWatchdogTimer()
        clearPlaybackItemObservers()
        clearEndObserver()
        if let timeToken {
            player.removeTimeObserver(timeToken)
            self.timeToken = nil
        }
        durationTask?.cancel()
        durationTask = nil
        durationTimeoutTask?.cancel()
        durationTimeoutTask = nil
        // 递增代次作废旧 seek 回调，避免它回来清掉重建后的拖动状态
        seekGeneration += 1
        let gen = seekGeneration
        isSeeking = false
        lastObservedMediaTime = nil
        pendingResumeAfterInterruption = false
        wasPlayingBeforeInterruption = false
        resetPlaybackWatchdog()

        // 预热的 asset 同样已失效，全部丢弃，下次切歌重新预热
        assetEpoch += 1
        assets.removeAll()
        assetOrder.removeAll()
        assetStamps.removeAll()

        player = AVPlayer()
        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = volume
        setupTimeObserver()
        activateSession()

        guard let resumeURL else {
            // 已停止（或无当前歌曲）：只换新播放器，不重建 item，
            // 也不刷新锁屏信息，避免把 stop 清掉的 Now Playing 写回来
            isPlaying = false
            return
        }

        let asset = AVURLAsset(url: resumeURL)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 20
        player.replaceCurrentItem(with: item)
        observePlaybackFailure(of: item)
        attachEndObserver(to: item)
        publishDuration(asset: asset, item: item)

        // seek 完成前以快照位置为准；看门狗先行启动（与普通 seek 一致），
        // seek 若挂死超过缓冲超时仍会被判定，不会无声卡死。
        seekTarget = position
        currentTime = position
        isSeeking = true
        if wasPlaying { startWatchdogTimer() }
        refreshNowPlayingState()
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item,
                      self.seekGeneration == gen,
                      self.player.currentItem === item else { return }
                self.isSeeking = false
                self.resetPlaybackWatchdog()
                self.lastObservedMediaTime = nil
                self.currentTime = position
                // 原在播才续播；暂停状态保持暂停，不自己响起来。
                // 重建 seek 期间用户若手动暂停（isPlaying 已清）也不再抢播。
                if wasPlaying, self.isPlaying {
                    self.activateSession()
                    self.player.play()
                    self.isPlaying = true
                    self.startWatchdogTimer()
                    CoverPreloadCoordinator.shared.setPlaybackBusy(true)
                }
                self.refreshNowPlayingState()
            }
        }
        // 远程源重新取址续播（本地缓存文件无过期问题，不取址）。
        if !resetIsLocalFile, let resetTrackID {
            mediaResetRecoveryItemID = ObjectIdentifier(item)
            recoverAfterMediaReset(
                trackID: resetTrackID, placeholder: item,
                snapshotPosition: position,
                generation: recoveryGeneration)
        }
    }

    /// 媒体重置后重新取址：占位 item 先用旧地址顶着（健康就
    /// 不打扰，只更新缓存地址供后续入缓存），旧地址已过期
    /// 导致占位失败/久等无进展时，换新地址 item 并 seek 回
    /// 当前位置按原意图续播，而不是跳下一首。取址也失败且
    /// 占位已失败时，才回落原失败跳歌路径。
    private func recoverAfterMediaReset(
        trackID: Int, placeholder: AVPlayerItem,
        snapshotPosition: Double, generation: Int
    ) {
        Task { @MainActor [weak self, weak placeholder] in
            guard let self, let placeholder else { return }
            self.evictAddress(for: trackID)
            let source = await self.address(for: trackID)
            guard generation == self.mediaResetRecoveryGeneration
            else { return }
            self.mediaResetRecoveryItemID = nil
            guard !self.isStopped,
                  self.trackingTrackID == trackID,
                  self.player.currentItem === placeholder
            else { return }
            let placeholderFailed = placeholder.status == .failed
            guard let source else {
                if placeholderFailed {
                    self.advanceAfterPlaybackFailure(
                        placeholder, hardFailure: true)
                }
                return
            }
            let progressed = self.currentSeconds > snapshotPosition + 1
            let waiting = self.player.timeControlStatus
                == .waitingToPlayAtSpecifiedRate
                || placeholder.status == .unknown
            // 占位健康在播就不换 item 制造卡顿；失败或久等无
            // 进展才换新地址原位续播。
            guard placeholderFailed || (waiting && !progressed),
                  source.url != self.currentURL
            else { return }
            let position = placeholderFailed
                ? max(snapshotPosition, self.currentTime)
                : max(0, self.isSeeking ? self.seekTarget
                        : self.currentSeconds)
            let intentPlaying = self.isPlaying
            self.currentURL = source.url
            // 换新地址后入缓存口径同步（试听源只播不入缓存）。
            self.cacheSourceURL = source.isTrial ? nil : source.url
            self.cacheQuality = source.bitrate
            self.currentSourceIsLocalFile = false
            let asset = AVURLAsset(url: source.url)
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 20
            self.clearPlaybackItemObservers()
            self.player.replaceCurrentItem(with: item)
            self.observePlaybackFailure(of: item)
            self.attachEndObserver(to: item)
            self.publishDuration(asset: asset, item: item)
            self.seekGeneration += 1
            let gen = self.seekGeneration
            self.seekTarget = position
            self.currentTime = position
            self.isSeeking = true
            self.resetPlaybackWatchdog()
            if intentPlaying { self.startWatchdogTimer() }
            self.refreshNowPlayingState()
            self.player.seek(
                to: CMTime(seconds: position, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero
            ) { [weak self, weak item] _ in
                Task { @MainActor in
                    guard let self, let item,
                          self.seekGeneration == gen,
                          self.player.currentItem === item else { return }
                    self.isSeeking = false
                    self.resetPlaybackWatchdog()
                    self.lastObservedMediaTime = nil
                    self.currentTime = position
                    // 换址期间用户暂停了就不抢播；原在播才续播。
                    if intentPlaying, self.isPlaying {
                        self.activateSession()
                        self.player.play()
                        self.startWatchdogTimer()
                        CoverPreloadCoordinator.shared
                            .setPlaybackBusy(true)
                    }
                    self.refreshNowPlayingState()
                }
            }
        }
    }

    /// 由 AppOrientationDelegate.applicationDidBecomeActive 调用，
    /// 处理中断期间 shouldResume=false 时保存的待恢复标志
    func resumeIfPendingAfterInterruption() {
        guard pendingResumeAfterInterruption else { return }
        pendingResumeAfterInterruption = false
        // 走 resume() 统一判定：长中断后重拉地址 seek 回原位置，
        // 不对失效 item 假置 isPlaying。
        resume()
    }

    // MARK: - 播放地址缓存
    // 网易云动态签名 URL 有效期约 20 分钟；缓存 TTL 只取 12 分钟留约
    // 8 分钟余量，起播地址足够覆盖整首歌的 seek、弱网重连与缓存下载，
    // 不会命中只剩几十秒有效期的临界地址。
    private let urlCacheTTL: TimeInterval = 12 * 60

    private func addressGeneration(for id: Int) -> Int {
        addressGenerations[id] ?? 0
    }

    func address(for id: Int) async -> SongPlaybackSource? {
        if let hit = urls[id], Date().timeIntervalSince(stamps[id] ?? .distantPast) < urlCacheTTL {
            return hit
        }
        if let job = inflight[id] { return await job.value }
        let generation = addressGeneration(for: id)
        let job = Task<SongPlaybackSource?, Never> {
            guard let source = try? await NeteaseAPI.shared.fetchSongURL(id: id) else { return nil }
            // 淘汰后在途结果不写回：代次已变（淘汰/清缓存/LRU）
            // 或任务已取消时只把结果交给原调用方，不进缓存。
            if !Task.isCancelled,
               generation == self.addressGeneration(for: id) {
                self.remember(id: id, source: source)
            }
            return source
        }
        inflight[id] = job
        inflightGenerations[id] = generation
        let source = await job.value
        // 只清自己的登记：淘汰后新起的任务不能被旧任务误删。
        if inflightGenerations[id] == generation {
            inflight[id] = nil
            inflightGenerations[id] = nil
        }
        return source
    }

    /// 主动清除某首歌的 URL 缓存，下次 address(for:) 会强制重拉地址。
    /// 在回到前台检测到 item 失败时调用，确保重播时拿到新鲜 URL。
    /// 退出登录清签名地址与预热 asset，防下一账号复用旧地址。
    func clearAddressCache() {
        // 先递增全部已知 id 的代次再取消：在途请求即使成功
        // 返回也不写回。代次表不清零，清零会让旧代次重新对上。
        for id in Set(inflight.keys).union(urls.keys) {
            addressGenerations[id] = addressGeneration(for: id) + 1
        }
        for job in inflight.values { job.cancel() }
        inflight.removeAll()
        inflightGenerations.removeAll()
        urls.removeAll()
        stamps.removeAll()
        assetEpoch += 1
        assets.removeAll()
        assetOrder.removeAll()
        assetStamps.removeAll()
    }

    func evictAddress(for id: Int) {
        // 先递增代次：在途请求完成时据此放弃写回，淘汰不被
        // 迟到的成功结果撤销。
        addressGenerations[id] = addressGeneration(for: id) + 1
        // 地址失效时对应预热 asset 一并淘汰，避免 play() 复用到过期签名地址。
        if let source = urls[id] { evictAsset(for: source.url) }
        urls.removeValue(forKey: id)
        stamps.removeValue(forKey: id)
        inflight[id]?.cancel()
        inflight.removeValue(forKey: id)
        inflightGenerations.removeValue(forKey: id)
    }

    /// LRU 淘汰：超过 400 条时移除最老的 25%，保留最近预热的地址。
    private func remember(id: Int, source: SongPlaybackSource) {
        urls[id] = source
        stamps[id] = Date()
        guard urls.count > 400 else { return }
        let evictCount = urls.count / 4
        let oldest = stamps.sorted { $0.value < $1.value }.prefix(evictCount).map(\.key)
        for key in oldest {
            // LRU 淘汰同样递增代次并取消在途：被淘汰 id 的
            // 在途结果写回会立刻撤销淘汰、缓存上限失守。
            addressGenerations[key] = addressGeneration(for: key) + 1
            if let evicted = urls[key] { evictAsset(for: evicted.url) }
            urls.removeValue(forKey: key)
            stamps.removeValue(forKey: key)
            inflight[key]?.cancel()
            inflight.removeValue(forKey: key)
            inflightGenerations.removeValue(forKey: key)
        }
    }

    /// 预热播放地址：去重后只挑缺失、已过期或剩余有效期不足约 2 分钟的，
    /// 用一次批量请求拉取（旧实现逐首请求，且已过期条目因 urls 非空被跳过、
    /// 预取对旧条目不起作用）。每首仍登记 inflight，点播 address(for:) 会
    /// 直接等同一批结果，不重复请求；无地址或请求失败不缓存，下次再试。
    func warmAddress(_ ids: [Int]) {
        var seen = Set<Int>()
        let now = Date()
        let needed = ids.filter { id in
            guard seen.insert(id).inserted, inflight[id] == nil else { return false }
            guard urls[id] != nil, let stamp = stamps[id] else { return true }
            return now.timeIntervalSince(stamp) >= urlCacheTTL - 2 * 60
        }
        guard !needed.isEmpty else { return }
        let requestedAt = Date()
        let batch = Task { (try? await NeteaseAPI.shared.fetchSongURLs(ids: needed)) ?? [:] }
        for id in needed {
            let generation = addressGeneration(for: id)
            inflightGenerations[id] = generation
            inflight[id] = Task<SongPlaybackSource?, Never> {
                let fetched = await batch.value
                // 淘汰后不再回填：取消与代次双校验，避免把已
                // 清除的旧地址写回缓存；清理只删自己的登记。
                guard !Task.isCancelled,
                      generation == self.addressGeneration(for: id)
                else { return nil }
                if self.inflightGenerations[id] == generation {
                    self.inflight[id] = nil
                    self.inflightGenerations[id] = nil
                }
                // 批量请求期间若已有更新的地址写入，不用较旧的批量结果覆盖。
                if let stamp = self.stamps[id], stamp > requestedAt, let current = self.urls[id] {
                    return current
                }
                guard let source = fetched[id] else { return nil }
                self.remember(id: id, source: source)
                return source
            }
        }
    }

    // MARK: - 音频资源预热（提前建立连接、读取头部信息）

    // 预热 asset 的新鲜度上限：小于签名 URL 的 urlCacheTTL（12 分钟），
    // 超过则视为可能过期，play() 时丢弃新建。assetStamps 记的是地址
    // 本身的 stamps，预热新鲜度不会超出地址新鲜度、把临界地址「洗新」。
    private let warmedAssetTTL: TimeInterval = 10 * 60

    private func evictAsset(for url: URL) {
        assetEpoch += 1
        assets.removeValue(forKey: url)
        assetStamps.removeValue(forKey: url)
        assetOrder.removeAll { $0 == url }
    }

    /// 解析地址后,为该歌曲预热 AVURLAsset,切歌时可更快起播
    func warmAsset(for id: Int) {
        let generation = addressGeneration(for: id)
        let epoch = assetEpoch
        Task {
            guard let url = await address(for: id)?.url else { return }
            // 取址期间地址被淘汰/asset 被清：不把已淘汰的
            // asset 写回，play() 时按新地址现建。
            guard generation == addressGeneration(for: id),
                  epoch == assetEpoch,
                  urls[id]?.url == url else { return }
            if assets[url] != nil {
                // 已有新鲜预热直接复用；过期则淘汰后重新预热。
                if Date().timeIntervalSince(assetStamps[url] ?? .distantPast) < warmedAssetTTL { return }
                evictAsset(for: url)
            }
            let asset = AVURLAsset(url: url)
            assets[url] = asset
            assetStamps[url] = stamps[id] ?? Date()
            assetOrder.append(url)
            if assetOrder.count > 6 {
                evictAsset(for: assetOrder[0])
            }
            let writtenEpoch = assetEpoch
            // 预热失败或不可播时淘汰，别把坏 asset 留给 play() 复用；
            // 仅当缓存里仍是本次 asset 时才删，避免误删期间新建的。
            // 加载期间被淘汰（纪元已变）同样不留。
            let playable = (try? await asset.load(.isPlayable)) ?? false
            if (!playable || writtenEpoch != assetEpoch),
               assets[url] === asset {
                evictAsset(for: url)
            }
        }
    }

    // MARK: - 播放控制

    func play(url: URL, trackID: Int? = nil, cacheSourceURL sourceURL: URL? = nil, quality: Int = 320000, expectedDuration: Double? = nil, startAt: Double = 0, isCacheFailureRetry: Bool = false) {
        // 切歌前先结算上一首已真实听到的时长；短歌只有自然完整播放才会通过门槛。
        finalizePlaybackTracking(reachedNaturalEnd: false)
        mediaResetRecoveryGeneration += 1
        mediaResetRecoveryItemID = nil
        activateSession()
        pendingResumeAfterInterruption = false
        wasPlayingBeforeInterruption = false
        pausedAt = nil
        needsRecovery = false
        trackingTrackID = trackID
        // 不再对远程 url 兜底：试听源显式传 nil 表示可播但不入缓存，
        // 兜底会把试听片段当整曲缓存。远程整曲调用方都显式传地址。
        cacheSourceURL = sourceURL
        cacheExpectedDuration = expectedDuration
        currentURL = url
        cacheQuality = quality
        currentSourceIsLocalFile = url.isFileURL
        didRetryAfterLocalCacheFailure = isCacheFailureRetry
        // 只要有 trackID 就标记正在播放的缓存键（离线播本地文件时没有远程地址，
        // 也要防清理/淘汰误删正在播的文件）；enqueue 仍只在有远程 cacheSourceURL
        // 且真实起播后由 updatePlaybackTracking 调用。
        if let trackID {
            Task {
                await AudioFileCache.shared.setActivePlayback(
                    songID: trackID, quality: quality
                )
            }
        } else {
            Task { await AudioFileCache.shared.clearActivePlayback() }
        }
        lastObservedMediaTime = nil
        resetPlaybackWatchdog()
        durationTask?.cancel()
        durationTimeoutTask?.cancel()
        didReportPlaybackStart = false
        didReportPlaybackFinished = false
        trackedPlaybackSeconds = 0
        // 新歌开始,丢弃上一首未完成的拖动状态
        seekGeneration += 1
        let gen = seekGeneration
        isSeeking = startAt > 0
        seekTarget = max(0, startAt)
        currentTime = max(0, startAt)
        duration = 0
        // 取出即消费预热 asset：从缓存移除的同时直接用于起播，复用预热的
        // 连接与头部信息；一次性消费避免同一 asset 被后续重播反复复用。
        // 超过新鲜度上限则丢弃新建，防止复用已失效的签名地址。
        let warmed = assets.removeValue(forKey: url)
        let warmedAt = assetStamps.removeValue(forKey: url)
        assetOrder.removeAll { $0 == url }
        let asset: AVURLAsset
        if let warmed, Date().timeIntervalSince(warmedAt ?? .distantPast) < warmedAssetTTL {
            asset = warmed
        } else {
            asset = AVURLAsset(url: url)
        }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 20
        clearPlaybackItemObservers()
        // 复用同一个播放器,只替换当前条目,保持音频输出不中断
        player.replaceCurrentItem(with: item)
        observePlaybackFailure(of: item)
        attachEndObserver(to: item)
        player.volume = 1.0
        isStopped = false
        isPlaying = true
        startWatchdogTimer()
        if startAt > 0 {
            // 重建续播：先 seek 到快照位置、完成后再 play，避免先从头
            // 出声再跳。代次+item 守卫：seek 期间手动暂停（isPlaying
            // 已清）/切歌（item 已换）都不抢播；看门狗已启动作兜底，
            // seek 挂死仍会被判定。
            player.seek(to: CMTime(seconds: startAt, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
                Task { @MainActor in
                    guard let self, let item,
                          self.seekGeneration == gen,
                          self.player.currentItem === item else { return }
                    self.isSeeking = false
                    self.resetPlaybackWatchdog()
                    self.lastObservedMediaTime = nil
                    self.currentTime = startAt
                    if self.isPlaying {
                        self.activateSession()
                        self.player.play()
                    }
                    self.refreshNowPlayingState()
                }
            }
        } else {
            player.play()
        }
        CoverPreloadCoordinator.shared.setPlaybackBusy(true)
        refreshNowPlayingState()
        publishDuration(asset: asset, item: item)
        // 新歌已开始播放,音频后台模式接管,释放临时后台任务
        endTransition()
    }

    func pause() {
        finalizePlaybackTracking(reachedNaturalEnd: false, settle: false)
        stopWatchdogTimer()
        player.pause()
        isPlaying = false
        onPauseOrStop?()
        pausedAt = Date()
        pendingResumeAfterInterruption = false
        wasPlayingBeforeInterruption = false
        CoverPreloadCoordinator.shared.setPlaybackBusy(false)
        lastObservedMediaTime = nil
        refreshNowPlayingState()
    }

    func resume() {
        // 已无 currentItem（stop 后 item 已销毁）时不能假装在播：
        // 保持停止状态，回调 AppStore 重建 item 从头播。
        // 播放栏 toggle、锁屏 playCommand、playPrevious 共用此入口。
        guard let item = player.currentItem else {
            isPlaying = false
            isStopped = true
            pendingResumeAfterInterruption = false
            wasPlayingBeforeInterruption = false
            pausedAt = nil
            needsRecovery = false
            CoverPreloadCoordinator.shared.setPlaybackBusy(false)
            onResumeWithoutItem?(0)
            return
        }
        // item 已失败/已播完/暂停过久（远程源超 10 分钟，本地缓存
        // 文件豁免）/已标记待恢复时，player.play() 只会无声假播，
        // 等看门狗十几秒后跳下一首。改为清过期地址、快照位置，
        // 回调 AppStore 重拉地址重建 item 并 seek 回原位置续播；
        // 取址期间不假置 isPlaying。
        let itemDuration = item.duration.seconds
        let ended = itemDuration.isFinite && itemDuration > 0
            && currentSeconds >= itemDuration - 0.5
        let pausedTooLong = !currentSourceIsLocalFile
            && pausedAt.map { Date().timeIntervalSince($0) > 10 * 60 } == true
        if item.status == .failed || ended || pausedTooLong || needsRecovery {
            let position = ended ? 0 : max(0, currentSeconds)
            if let trackID = trackingTrackID {
                evictAddress(for: trackID)
            }
            stopWatchdogTimer()
            isPlaying = false
            pendingResumeAfterInterruption = false
            wasPlayingBeforeInterruption = false
            pausedAt = nil
            needsRecovery = false
            CoverPreloadCoordinator.shared.setPlaybackBusy(false)
            lastObservedMediaTime = nil
            refreshNowPlayingState()
            onResumeWithoutItem?(position)
            return
        }
        pausedAt = nil
        needsRecovery = false
        activateSession()
        resetPlaybackWatchdog()
        pendingResumeAfterInterruption = false
        player.play()
        isStopped = false
        isPlaying = true
        startWatchdogTimer()
        CoverPreloadCoordinator.shared.setPlaybackBusy(true)
        lastObservedMediaTime = nil
        refreshNowPlayingState()
    }

    func toggle() {
        if isPlaying { pause() } else { resume() }
    }

    func stop() {
        mediaResetRecoveryGeneration += 1
        mediaResetRecoveryItemID = nil
        finalizePlaybackTracking(reachedNaturalEnd: false)
        stopWatchdogTimer()
        player.pause()
        player.replaceCurrentItem(with: nil)
        clearEndObserver()
        clearPlaybackItemObservers()
        durationTask?.cancel()
        durationTask = nil
        durationTimeoutTask?.cancel()
        durationTimeoutTask = nil
        resetPlaybackWatchdog()
        isPlaying = false
        isStopped = true
        pendingResumeAfterInterruption = false
        wasPlayingBeforeInterruption = false
        pausedAt = nil
        needsRecovery = false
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
        cacheExpectedDuration = nil
        currentURL = nil
        currentSourceIsLocalFile = false
        didRetryAfterLocalCacheFailure = false
        Task { await AudioFileCache.shared.clearActivePlayback() }
        onPauseOrStop?()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        // 停止才释放会话（暂停不释放）：否则其他 App 被压住不恢复，
        // 系统也可能保留/复活本 App 的空白 Now Playing 条目。
        deactivateSession()
        endTransition()
    }

    // MARK: - 自动连播

    private func attachEndObserver(to item: AVPlayerItem?) {
        clearEndObserver()
        endToken = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                // 与失败通知同一守卫：旧 item 的自然结束通知迟到时
                // （已切歌/已停止）不触发自动连播、不误结算新歌。
                guard let self, let item,
                      self.player.currentItem === item else { return }
                // 先申请后台时间,再去取下一首的地址并起播
                self.beginTransition()
                self.finalizePlaybackTracking(reachedNaturalEnd: true)
                self.stopWatchdogTimer()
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

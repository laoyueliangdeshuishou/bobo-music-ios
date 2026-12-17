import AVFoundation
import Combine

@MainActor
final class AudioPlayer: ObservableObject {
    static let shared = AudioPlayer()

    @Published private(set) var isPlaying = false

    private var player: AVPlayer?
    private var endToken: NSObjectProtocol?
    private var urls: [Int: URL] = [:]
    private var stamps: [Int: Date] = [:]
    private var inflight: [Int: Task<URL?, Never>] = [:]
    private var assets: [URL: AVURLAsset] = [:]
    private var assetOrder: [URL] = []

    var onTrackEnded: (() -> Void)?

    private init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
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
            if assets[url] != nil { return }
            let asset = AVURLAsset(url: url)
            assets[url] = asset
            assetOrder.append(url)
            if assetOrder.count > 6 {
                let old = assetOrder.removeFirst()
                assets[old] = nil
            }
            _ = try? await asset.load(.isPlayable)
        }
    }

    // MARK: - 播放控制

    func play(url: URL) {
        let asset = assets[url] ?? AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 20
        let target = AVPlayer(playerItem: item)
        target.automaticallyWaitsToMinimizeStalling = false
        player = target
        attachEndObserver(to: target.currentItem)
        target.play()
        isPlaying = true
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func resume() {
        player?.play()
        isPlaying = true
    }

    func toggle() {
        if isPlaying { pause() } else { resume() }
    }

    func stop() {
        player?.pause()
        player = nil
        clearEndObserver()
        isPlaying = false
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
                self?.isPlaying = false
                self?.onTrackEnded?()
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

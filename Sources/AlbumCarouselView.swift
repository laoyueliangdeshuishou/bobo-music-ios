import SwiftUI
import UIKit
import AudioToolbox
import ImageIO

// MARK: - 滑动触感与音效

@MainActor
enum SwipeFeedback {
    private static let generator = UIImpactFeedbackGenerator(style: .medium)

    static func prepare() { generator.prepare() }

    private static var lastSoundDate = Date.distantPast

    /// 每滑过一张封面:触感 + 轻微的点击音(系统 Tock 音,遵循静音开关)。
    /// 快甩时音效保留(IHOR 要求),只按速度缩放触感强度;
    /// 音效加 35ms 最小间隔防重叠爆音,听感仍是连续咔哒声。
    static func tick(intensity: CGFloat = 1.0) {
        generator.impactOccurred(intensity: intensity)
        generator.prepare()
        let now = Date()
        if now.timeIntervalSince(lastSoundDate) >= 0.035 {
            lastSoundDate = now
            AudioServicesPlaySystemSound(1104)
        }
    }
}

// MARK: - 封面缓存与两阶段解码

/// 同一 URL 的下载任务只存在一份。调用方取消等待不会清除已完成的 URLCache 数据。
private actor CoverDataPool {
    static let shared = CoverDataPool()

    /// 520px 缩略图专用 session：无磁盘缓存。缩略图只存自有 Covers 目录
    /// （有容量上限与 LRU 淘汰），不再与 URLCache 双份存储；
    /// 800px 展示图仍走 URLSession.shared + URLCache。
    static let noDiskCacheSession: GuardedSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return GuardedSession(configuration: configuration) { _, to in
            to.host.map { !URLPolicy.isPrivateHost($0) } ?? false
        }
    }()

    /// 800px 展示图：保留共享 URLCache，但重定向终点受控。
    static let cachedSession: GuardedSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = .shared
        return GuardedSession(configuration: configuration) { _, to in
            to.host.map { !URLPolicy.isPrivateHost($0) } ?? false
        }
    }()

    private struct Waiter {
        let key: String
        let order: Int
        /// resume(true) = 已拿到槽位（activeDownloads 已为其计数）；
        /// resume(false) = 被丢弃，调用方不得发请求、不得释放槽位。
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var inFlight: [String: Task<Data?, Never>] = [:]
    private var activeDownloads = 0
    private var waiters: [Waiter] = []
    private var priorities: [String: Int] = [:]
    private var nextOrder = 0

    /// 普通状态 4 路，滑动时 8 路
    private var maximumConcurrentDownloads = 4

    /// 滑动时提升并发上限，同时清除低优先级等待（后台预加载任务），
    /// 让已占用槽位尽快释放给屏幕上的封面。
    func setDragging(_ dragging: Bool) {
        let newMax = dragging ? 8 : 4
        guard newMax != maximumConcurrentDownloads else { return }
        maximumConcurrentDownloads = newMax
        if dragging {
            // 把当前优先级 <= 100 的等待任务（屏外封面）真丢弃：resume(false)
            // 让 download 直接返回 nil，不发请求、不占槽位。优先级现查
            // priorities，而不是入队时的快照。
            let dropped = waiters.filter { priorities[$0.key, default: 0] <= 100 }
            waiters.removeAll { priorities[$0.key, default: 0] <= 100 }
            for w in dropped { w.continuation.resume(returning: false) }
            // 并发上限刚从 4 提到 8，把新增槽位补给剩余等待者
            drainWaiters()
        }
    }

    func setPriorities(_ values: [String: Int]) {
        priorities = values
    }

    /// 只走网络的下载入口，不处理磁盘缓存。磁盘命中由调用方直接返回，不经过此入口。
    /// useURLCache=false 时走无磁盘缓存 session（520px 缩略图，只落 Covers 目录）；
    /// true 时走 URLSession.shared + URLCache（800px 展示图）。
    /// 去重键带上该标记：非网易云域名下两种尺寸 URL 相同，也不会串缓存策略。
    func data(for key: String, useURLCache: Bool) async -> Data? {
        let flightKey = key + (useURLCache ? "#urlcache" : "#nocache")
        if let task = inFlight[flightKey] { return await task.value }
        guard let url = URLPolicy.normalizedExternal(key) else { return nil }
        let task = Task.detached(priority: .userInitiated) {
            await CoverDataPool.shared.download(url, key: key, useURLCache: useURLCache)
        }
        inFlight[flightKey] = task
        let result = await task.value
        inFlight[flightKey] = nil
        return result
    }

    /// 等待队列按最新视图优先级动态排序，而不是按请求创建时间 FIFO 出队。
    /// 返回 true 表示已拿到槽位（activeDownloads 已计数，结束时须释放）；
    /// 返回 false 表示等待期间被丢弃，未占槽位，调用方应直接放弃下载。
    private func acquireDownloadSlot(for key: String) async -> Bool {
        if activeDownloads < maximumConcurrentDownloads {
            activeDownloads += 1
            return true
        }
        return await withCheckedContinuation { continuation in
            nextOrder += 1
            waiters.append(Waiter(key: key, order: nextOrder, continuation: continuation))
        }
    }

    private func releaseDownloadSlot() {
        activeDownloads = max(0, activeDownloads - 1)
        drainWaiters()
    }

    /// 按当前优先级（高到低，现查 priorities）→ 入队顺序（早到晚）出队，
    /// 补满当前并发上限。放行前先为其计入 activeDownloads。
    private func drainWaiters() {
        while activeDownloads < maximumConcurrentDownloads, !waiters.isEmpty {
            waiters.sort {
                let lhs = priorities[$0.key, default: 0]
                let rhs = priorities[$1.key, default: 0]
                return lhs != rhs ? lhs > rhs : $0.order < $1.order
            }
            let next = waiters.removeFirst()
            activeDownloads += 1
            next.continuation.resume(returning: true)
        }
    }

    private func download(_ url: URL, key: String, useURLCache: Bool) async -> Data? {
        // 被丢弃（拖动时低优先级等待者）直接返回 nil：不发请求，
        // 也不执行 releaseDownloadSlot 误扣他人槽位。
        // data(for:) 完成后会清 inFlight，下次进入视图可重新请求。
        guard await acquireDownloadSlot(for: key) else { return nil }
        defer { releaseDownloadSlot() }
        var request = URLRequest(
            url: url.httpsUpgradedForNeteaseCDN,
            cachePolicy: useURLCache ? .returnCacheDataElseLoad : .reloadIgnoringLocalCacheData,
            timeoutInterval: 25)
        request.httpShouldHandleCookies = false
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        // 配对码头：只加在佬 uid 的 library 封面请求上，网易云
        // CDN 请求门禁不通过、绝不带头（见 PairingCodeStore）。
        PairingCodeStore.applyToken(to: &request)
        let session = useURLCache ? Self.cachedSession : Self.noDiskCacheSession
        guard let (data, response) = try? await session.data(
                    for: request, maxBytes: useURLCache ? 8 << 20 : 4 << 20),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else { return nil }
        return data
    }
}

@MainActor
final class CoverPreloadCoordinator {
    static let shared = CoverPreloadCoordinator()

    private var albums: [NeteaseAlbum] = []
    private var preloadTask: Task<Void, Never>?
    /// 邻卡（中心 ±15）缩略图进内存的预载任务：与 ±50 窗口落盘预载分开，
    /// 播放时也不暂停——可见范围的封面提前解码进内存，滑动/切歌时不再
    /// 逐个晚到淡入（周围封面「刷新一次」的真因）。
    private var neighborTask: Task<Void, Never>?
    private var neighborCenter: Int?
    /// 上次邻卡预载中心，用于判断滑动方向：同距时滑动方向一侧先解码。
    private var lastNeighborCenter: Int?
    /// 预载进行中又有新落点时记下待跑中心，当前批跑完再补跑；
    /// 不再取消在飞批次——取消会让已下载一半的邻卡作废，滑动停稳后
    /// 仍要晚到淡入（刷新问题残留来源之一）。
    private var neighborPendingCenter: Int?
    private var playbackBusy = false
    private var generation = 0
    private var currentCenter = 0
    private var progressHandler: (@MainActor @Sendable (Int, Int) -> Void)?

    func configure(
        albums: [NeteaseAlbum],
        onProgress: @escaping @MainActor @Sendable (Int, Int) -> Void
    ) {
        self.albums = albums
        self.progressHandler = onProgress
        restartWindow()
        neighborCenter = nil
        preloadNeighbors(center: currentCenter)
    }

    func setPlaybackBusy(_ busy: Bool) {
        playbackBusy = busy
        if busy {
            generation += 1
            preloadTask?.cancel()
            preloadTask = nil
        } else {
            restartWindow()
        }
    }

    /// 中心位置变化时更新预加载窗口，超出 5 张才重启任务，避免频繁取消重建。
    /// 邻卡进内存预载不受 5 张阈值限制：每次落点变化都跟上（同中心去重），
    /// 播放中也照常跑。
    func updateCenter(_ center: Int) {
        preloadNeighbors(center: center)
        guard abs(center - currentCenter) > 5 else { return }
        currentCenter = center
        generation += 1
        preloadTask?.cancel()
        preloadTask = nil
        restartWindow()
    }

    /// 中心 ±15 张缩略图提前下载+解码进内存缓存，按距中心近到远、
    /// 同距滑动方向一侧优先；全量同步后基本是本地 520 解码，
    /// 快速滑动不再空白。
    /// 与可见卡共用 CoverCache.loadThumbnail（下载池去重、优先级已由
    /// updatePriorities 登记），已在内存的直接跳过；新落点取消旧任务，
    /// 避免快甩时堆积无用下载。
    private func preloadNeighbors(center: Int) {
        guard !albums.isEmpty, neighborCenter != center else { return }
        if neighborTask != nil {
            neighborPendingCenter = center
            return
        }
        let direction = center >= (lastNeighborCenter ?? center) ? 1 : -1
        lastNeighborCenter = center
        neighborCenter = center
        let lo = max(0, center - 15)
        let hi = min(albums.count - 1, center + 15)
        guard lo <= hi else { return }
        let keys = Array(lo...hi)
            .sorted { lhs, rhs in
                let ld = abs(lhs - center)
                let rd = abs(rhs - center)
                if ld != rd { return ld < rd }
                // 同距：滑动方向一侧先解码。
                return (lhs - center) * direction > (rhs - center) * direction
            }
            .map { albums[$0].coverUrl }
            .filter { !$0.isEmpty }
        neighborTask = Task(priority: .utility) {
            // 4 路并发：够快又不和可见卡/音频抢带宽。
            var index = 0
            while index < keys.count {
                guard !Task.isCancelled else { return }
                let batch = Array(keys[index..<min(index + 4, keys.count)])
                index += batch.count
                await withTaskGroup(of: Void.self) { group in
                    for key in batch {
                        group.addTask {
                            guard !Task.isCancelled else { return }
                            _ = await CoverCache.shared.loadThumbnail(key)
                        }
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.neighborTask = nil
                if let pending = self.neighborPendingCenter {
                    self.neighborPendingCenter = nil
                    self.preloadNeighbors(center: pending)
                }
            }
        }
    }

    private func restartWindow() {
        guard !playbackBusy, preloadTask == nil, !albums.isEmpty else { return }
        generation += 1
        let taskGeneration = generation
        let center = currentCenter
        let windowAlbums = windowAlbums(center: center)
        let handler = progressHandler
        preloadTask = Task(priority: .utility) { [weak self] in
            await CoverCache.shared.preloadWindow(windowAlbums) { completed, total in
                handler?(completed, total)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.generation == taskGeneration else { return }
                self.preloadTask = nil
            }
        }
    }

    /// 以当前中心为基准，取 ±50 张作为预加载窗口，按距中心近到远排序。
    private func windowAlbums(center: Int) -> [NeteaseAlbum] {
        let lo = max(0, center - 50)
        let hi = min(albums.count - 1, center + 50)
        guard lo <= hi else { return [] }
        return Array(lo...hi).sorted {
            abs($0 - center) < abs($1 - center)
        }.map { albums[$0] }
    }
}

final class CoverCache {
    static let shared = CoverCache()

    /// 800px 展示图（中心卡 / 锁屏共用同一份），按原始 coverUrl 索引。
    private let displayStore = NSCache<NSString, UIImage>()
    private let thumbnailStore = NSCache<NSString, UIImage>()
    /// 同 key 缩略图加载去重：预载与可见卡同时请求同一张时只下载/解码
    /// 一份，避免重复解码抢主线程与图片二次赋值。
    private let thumbnailFlightLock = NSLock()
    private var thumbnailFlights: [String: Task<UIImage?, Never>] = [:]
    /// 带 param 的封面 URL 缓存:滑动时每过一张卡都要算 38 个
    /// URLComponents 解析,同一封面反复算纯属浪费。
    private let sizedURLLock = NSLock()
    private var sizedURLCache: [String: String] = [:]
    /// 优先级更新合并:拖动中中心连变 + onChange 与 prefetch 双路
    /// 调用,合并为约 80ms 一次的最新值下发,不逐卡建字典发任务。
    private var pendingPriorities: [String: Int]?
    private var prioritiesScheduled = false
    /// P2:上次优先级签名(中心/预测中心/模式/窗口封面序列)。
    /// 拖动每帧 onChanged 都调 updatePriorities,中心未变时
    /// 整表重构纯属浪费(每张 coverURLStrings 读 UserDefaults
    /// + 两次 SHA1);签名相同直接跳过,优先级语义不变。
    private var lastPrioritySignature: (center: Int, predicted: Int,
                                        mode: LibrarySyncService.CacheMode,
                                        keys: [String])?
    /// P2:备服封面直链缓存(coverUrl→网关/旧备用两条)。
    /// 中心逐张移动时只有新进窗口的封面要算 SHA1,其余命中
    /// 缓存;模式变化(登录/开关)时整表失效重算。
    private var backupCoverKeysCache: [String: [String]] = [:]
    private var backupCoverKeysMode: LibrarySyncService.CacheMode?
    /// 离线熔断:网络封面连续失败达阈值后冷却 20 秒,期间
    /// 不再发网络请求(磁盘/内存命中不受影响),15 张卡不再
    /// 各自重试打满弱网;任一成功即复位。
    private let breakerLock = NSLock()
    private var consecutiveCoverFailures = 0
    private var coverCooldownUntil: Date?

    private var coverNetworkCoolingDown: Bool {
        breakerLock.withLock {
            if let until = coverCooldownUntil, until > Date() {
                return true
            }
            coverCooldownUntil = nil
            return false
        }
    }
    private func noteCoverNetworkResult(success: Bool) {
        breakerLock.withLock {
            if success {
                consecutiveCoverFailures = 0
                coverCooldownUntil = nil
            } else {
                consecutiveCoverFailures += 1
                if consecutiveCoverFailures >= 12 {
                    coverCooldownUntil = Date().addingTimeInterval(20)
                    consecutiveCoverFailures = 0
                }
            }
        }
    }
    /// 卡片重试等待:原退避与熔断冷却取大,冷却期不空转烧次数。
    func coverRetryDelayNanoseconds(attempt: Int) -> UInt64 {
        let backoff = Double(min(8, attempt * attempt)) * 0.5
        let cooldown = breakerLock.withLock {
            coverCooldownUntil.map { max(0, $0.timeIntervalSinceNow) } ?? 0
        }
        return UInt64(max(backoff, min(cooldown, 20)) * 1_000_000_000)
    }

    private init() {
        // 内存封面缓存总上限 288MB 收紧到 192MB:800px 展示图
        // 解码约 2.5MB/张,96MB 约常驻 38 张;520px 缩略图约
        // 1MB/张,64MB 约 64 张,覆盖可见 15 张+邻卡预载窗口;
        // URLCache 内存 32MB 只作展示图二级缓存。磁盘缓存不变,
        // 淘汰后滑回从磁盘解码,不重新下载。
        displayStore.totalCostLimit = 96 * 1024 * 1024
        thumbnailStore.totalCostLimit = 64 * 1024 * 1024
        URLCache.shared.memoryCapacity = 32 * 1024 * 1024
        // URLCache 现在只服务 800px 展示图（520px 缩略图改走无磁盘缓存
        // session + 自有 Covers 目录），磁盘上限 300MB 收紧到 128MB
        // 只保留最近使用（URLCache 自带 LRU）；网易云 API 用自有
        // session，不受影响。全量同步规格不变(见下总预算)。
        URLCache.shared.diskCapacity = 128 * 1024 * 1024
        // 一次性清理存量双份数据：旧版本把 520px 图同时存进了 URLCache，
        // 升级首启清掉，800px 图随后按需重下（中心卡短暂先显 520px 图）。
        let purgeKey = "bobo.coverCache.urlCachePurged.v1"
        if !UserDefaults.standard.bool(forKey: purgeKey) {
            URLCache.shared.removeAllCachedResponses()
            UserDefaults.standard.set(true, forKey: purgeKey)
        }
    }

    func cached(_ key: String) -> UIImage? {
        displayStore.object(forKey: key as NSString)
    }

    func cachedThumbnail(_ key: String) -> UIImage? {
        thumbnailStore.object(forKey: key as NSString)
    }

    func clearMemoryCache() {
        displayStore.removeAllObjects()
        thumbnailStore.removeAllObjects()
    }

    /// 让当前中心、屏幕可见和滑动方向即将进入视野的封面拥有不同下载优先级。
    func updatePriorities(center: Int, predictedCenter: Int, albums: [NeteaseAlbum]) {
        // 模式只读一次(原实现每张封面 coverURLStrings 各读
        // 一遍 UserDefaults,拖动一帧几十次)。
        let mode = LibrarySyncService.currentMode
        // 相关下标与 assign 顺序一致;签名只含窗口封面序列,
        // 窗口外歌单变化不影响优先级表,不必重构。
        var indices: [Int] = [center]
        for distance in 1...15 {
            indices.append(center - distance)
            indices.append(center + distance)
        }
        for distance in 0...3 {
            indices.append(predictedCenter - distance)
            indices.append(predictedCenter + distance)
        }
        let signatureKeys = indices.map {
            albums.indices.contains($0) ? albums[$0].coverUrl : ""
        }
        let isDuplicate: Bool = sizedURLLock.withLock {
            if let last = lastPrioritySignature,
               last.center == center, last.predicted == predictedCenter,
               last.mode == mode, last.keys == signatureKeys {
                return true
            }
            lastPrioritySignature = (center, predictedCenter, mode, signatureKeys)
            return false
        }
        guard !isDuplicate else { return }

        var values: [String: Int] = [:]
        func assign(_ index: Int, _ priority: Int) {
            guard albums.indices.contains(index) else { return }
            let key = albums[index].coverUrl
            // 实际下载的是带 param 的 800px 展示图与 520px 缩略图 URL，
            // 两者都必须登记，否则下载池查不到优先级（恒为 0），拖动时会被误丢弃。
            let displayKey = sizedCoverURL(for: key, pixelSize: 800)
            values[displayKey] = max(values[displayKey, default: 0], priority)
            let previewKey = sizedCoverURL(for: key, pixelSize: 520)
            values[previewKey] = max(values[previewKey, default: 0], priority)
            // 中心 800 先走统一域名网关、旧备用兜底（library 只认
            // 备用机），两条直链都登记优先级防拖动误丢弃。
            for backupKey in backupCoverKeys(for: key, mode: mode) {
                values[backupKey] = max(values[backupKey, default: 0], priority)
            }
        }
        assign(center, 1000)
        for distance in 1...15 {
            assign(center - distance, max(120, 700 - distance * 40))
            assign(center + distance, max(120, 700 - distance * 40))
        }
        for distance in 0...3 {
            assign(predictedCenter - distance, 300 - distance * 30)
            assign(predictedCenter + distance, 300 - distance * 30)
        }
        let shouldSchedule: Bool = sizedURLLock.withLock {
            pendingPriorities = values
            if prioritiesScheduled { return false }
            prioritiesScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self else { return }
            let latest: [String: Int]? = self.sizedURLLock.withLock {
                self.prioritiesScheduled = false
                let v = self.pendingPriorities
                self.pendingPriorities = nil
                return v
            }
            if let latest {
                await CoverDataPool.shared.setPriorities(latest)
            }
        }
    }

    /// 备服封面直链(带缓存):非 owner 模式恒空,不碰后端;
    /// owner 时 coverUrl 不变则直链不变,缓存命中免 SHA1 与
    /// UserDefaults 读取。模式变化整表失效。
    private func backupCoverKeys(
        for key: String, mode: LibrarySyncService.CacheMode
    ) -> [String] {
        guard mode == .ownerSync else { return [] }
        if let cached = sizedURLLock.withLock({ () -> [String]? in
            if backupCoverKeysMode != mode {
                backupCoverKeysMode = mode
                backupCoverKeysCache.removeAll()
                return nil
            }
            return backupCoverKeysCache[key]
        }) { return cached }
        let computed = LibrarySyncService.coverURLStrings(
            coverUrl: key, pixelSize: 800)
        sizedURLLock.withLock {
            if backupCoverKeysCache.count > 4096 {
                backupCoverKeysCache.removeAll()
            }
            backupCoverKeysCache[key] = computed
        }
        return computed
    }

    /// 网易云 CDN 支持 param=宽y高，按目标像素尺寸限流下载，不再传原图；
    /// 非网易云域名无法限流，回退原始 URL（仅靠解码上限省内存）。
    /// 520 同步封面写入 Covers 目录沿用同一 key 映射，故不设 private。
    func sizedCoverURL(for key: String, pixelSize: Int) -> String {
        let cacheKey = "\(pixelSize)|\(key)"
        if let cached = sizedURLLock.withLock({ sizedURLCache[cacheKey] }) {
            return cached
        }
        let result = computeSizedCoverURL(for: key, pixelSize: pixelSize)
        sizedURLLock.withLock {
            if sizedURLCache.count > 4096 { sizedURLCache.removeAll() }
            sizedURLCache[cacheKey] = result
        }
        return result
    }

    private func computeSizedCoverURL(for key: String, pixelSize: Int) -> String {
        guard var components = URLComponents(string: key),
              let host = components.host?.lowercased(),
              host == "music.126.net"
                || host.hasSuffix(".music.126.net") else { return key }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "param" }
        items.append(URLQueryItem(name: "param", value: "\(pixelSize)y\(pixelSize)"))
        components.queryItems = items
        return components.url?.absoluteString ?? key
    }

    /// 加载封面：磁盘命中时直接返回（不经过任何并发门），未命中时走网络下载。
    /// 合并 hasCoverData + coverData 为一次 IO，磁盘命中不占下载槽位。
    func loadThumbnail(_ key: String) async -> UIImage? {
        // 1. 先检查内存缓存
        if let image = cachedThumbnail(key) { return image }
        if let image = cached(key) { return image }
        // 同 key 在飞去重：后到者等同一份结果，不重复下载/解码。
        let flight: Task<UIImage?, Never> = thumbnailFlightLock.withLock {
            if let existing = thumbnailFlights[key] { return existing }
            let task = Task<UIImage?, Never> { [weak self] in
                guard let self else { return nil }
                return await self.loadThumbnailUncached(key)
            }
            thumbnailFlights[key] = task
            return task
        }
        let result = await flight.value
        thumbnailFlightLock.withLock {
            if thumbnailFlights[key] == flight { thumbnailFlights[key] = nil }
        }
        return result
    }

    private func loadThumbnailUncached(_ key: String) async -> UIImage? {
        if let image = cachedThumbnail(key) { return image }
        if let image = cached(key) { return image }

        let previewKey = sizedCoverURL(for: key, pixelSize: 520)

        // 2. 磁盘命中：一次 IO 拿到数据，直接 decode 返回，不经过并发门
        if let diskData = await PersistentLibraryCache.coverData(for: previewKey) {
            let image = await Self.decode(data: diskData, maxPixelSize: 520)
            if let image {
                thumbnailStore.setObject(image, forKey: key as NSString,
                                         cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
                return image
            }
            // 磁盘封面已损坏（解码失败）：删坏文件后走网络重下自愈，
            // 不再每次命中坏文件直接返回 nil、永久无图。
            await PersistentLibraryCache.removeCoverData(for: previewKey)
        }

        // 3. 磁盘未命中：走网络下载（经过 CoverDataPool 并发门）
        // 熔断冷却中直接返回,等卡片退避后重试,不打网络。
        if coverNetworkCoolingDown { return nil }
        guard let downloaded = await CoverDataPool.shared.data(for: previewKey, useURLCache: false) else {
            noteCoverNetworkResult(success: false)
            return nil
        }
        noteCoverNetworkResult(success: true)

        // 4. 先解码、成功才存入磁盘（异步，不阻塞返回）：
        // 坏数据不落盘，下次仍可重下（落盘侧另有图片校验兜底）。
        let image = await Self.decode(data: downloaded, maxPixelSize: 520)
        if let image {
            Task {
                await PersistentLibraryCache.saveCoverData(downloaded, for: previewKey)
            }
            thumbnailStore.setObject(image, forKey: key as NSString,
                                     cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
        }
        return image
    }

    /// 加载 800px 展示图：中心卡（240pt@3x≈720px）、沉浸放大与锁屏共用同一份，
    /// 经下载池去重、后台解码，不再下载/解码原图。
    func load(_ key: String) async -> UIImage? {
        if let image = cached(key) { return image }
        // 混合最快版:800 手机直连网易云 CDN 优先并行本地缓存,
        // 不等 InstaBox(唤醒慢);直连失败才回退服务器封面(仅 owner)。
        let displayKey = sizedCoverURL(for: key, pixelSize: 800)
        var data = await CoverDataPool.shared.data(
            for: displayKey, useURLCache: true)
        var dataSourceKey: String? = data == nil ? nil : displayKey
        if data == nil {
        for backupKey in LibrarySyncService.coverURLStrings(
            coverUrl: key, pixelSize: 800) {
            if let backupURL = URL(string: backupKey),
               let cached = URLCache.shared.cachedResponse(
                   for: URLRequest(url: backupURL)),
               !cached.data.isEmpty {
                data = cached.data
                dataSourceKey = backupKey
                break
            }
            if let downloaded = await CoverDataPool.shared.data(
                for: backupKey, useURLCache: false) {
                data = downloaded
                dataSourceKey = backupKey
                break
            }
        }
        }
        guard let data else { return nil }
        let image = await Self.decode(data: data, maxPixelSize: 800)
        if let image {
            displayStore.setObject(image, forKey: key as NSString,
                                   cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
        } else if let dataSourceKey, let sourceURL = URL(string: dataSourceKey) {
            // 800px 数据解码失败：清掉 URLCache 里的坏响应，
            // 下次重新走网络，不被坏缓存长期命中。
            URLCache.shared.removeCachedResponse(
                for: URLRequest(url: sourceURL))
        }
        return image
    }

    /// 窗口预加载：只预加载传入的 albums（调用方负责裁剪窗口范围），批量提升到 6 路后台并发。
    /// 当前可见封面使用同一个下载池，仍可优先获得其余下载槽位。
    func preloadWindow(
        _ albums: [NeteaseAlbum],
        onProgress: @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async {
        var seen = Set<String>()
        let allKeys = albums.map { sizedCoverURL(for: $0.coverUrl, pixelSize: 520) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }

        // 并行检查磁盘缺失，一次 IO 过滤掉已缓存的 key
        let missingKeys: [String] = await withTaskGroup(of: [String].self) { group in
            let chunkSize = 50
            for chunkStart in stride(from: 0, to: allKeys.count, by: chunkSize) {
                let chunk = Array(allKeys[chunkStart..<min(chunkStart + chunkSize, allKeys.count)])
                group.addTask {
                    var missing: [String] = []
                    for key in chunk {
                        if !(await PersistentLibraryCache.hasCoverData(for: key)) {
                            missing.append(key)
                        }
                    }
                    return missing
                }
            }
            var results: [String] = []
            for await chunk in group { results.append(contentsOf: chunk) }
            return results
        }

        guard !Task.isCancelled else { return }
        await onProgress(0, missingKeys.count)
        guard !missingKeys.isEmpty else {
            // 窗口已全部缓存也要给存量超限目录一次淘汰机会（内部节流）。
            PersistentLibraryCache.trimCoverCacheIfNeeded()
            return
        }

        // 批量 6 路并发下载
        var index = 0
        while index < missingKeys.count {
            guard !Task.isCancelled else { return }
            let end = min(index + 6, missingKeys.count)
            let batch = Array(missingKeys[index..<end])
            index = end
            await withTaskGroup(of: Void.self) { group in
                for key in batch {
                    group.addTask {
                        guard !Task.isCancelled,
                              let data = await Self.downloadPreloadData(for: key),
                              !Task.isCancelled else { return }
                        await PersistentLibraryCache.saveCoverData(data, for: key)
                    }
                }
            }
            await onProgress(index, missingKeys.count)
        }
        // 预加载全部完成后触发一次容量淘汰：刚预加载的 ±50 张修改时间
        // 最新，不会被误删（内部有并发与频率节流）。
        PersistentLibraryCache.trimCoverCacheIfNeeded()
    }

    /// 独立的后台预加载请求可随预加载任务取消，不占用可见封面的共享下载池。
    private static func downloadPreloadData(for key: String) async -> Data? {
        guard let url = URLPolicy.normalizedExternal(key) else { return nil }
        // 预加载的是 520px 缩略图，只落 Covers 目录，不进 URLCache 避免双份。
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 25)
        request.httpShouldHandleCookies = false
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        // 配对码头：只加在佬 uid 的 library 封面请求上，网易云
        // CDN 请求门禁不通过、绝不带头（见 PairingCodeStore）。
        PairingCodeStore.applyToken(to: &request)
        guard !Task.isCancelled,
              let (data, response) = try? await CoverDataPool.noDiskCacheSession.data(
                    for: request, maxBytes: 4 << 20),
              !Task.isCancelled,
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else { return nil }
        return data
    }

    /// 图片解码在后台执行；缩略图限制像素尺寸，先快速完成首帧显示。
    private static func decode(data: Data, maxPixelSize: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            var options: [CFString: Any] = [
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if maxPixelSize > 0 {
                options[kCGImageSourceCreateThumbnailFromImageAlways] = true
                options[kCGImageSourceThumbnailMaxPixelSize] = maxPixelSize
                options[kCGImageSourceCreateThumbnailWithTransform] = true
                guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    return nil
                }
                return UIImage(cgImage: cgImage)
            }
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }.value
    }
}

// MARK: - 封面组件

/// 纯展示的封面图（占位底 + 图片），不持有加载任务，供主封面与倒影共用同一 UIImage。
private struct CoverImage: View {
    let image: UIImage?
    /// 占位渐变只建一次,15 卡每帧不再重建。
    private static let placeholderGradient = LinearGradient(
        colors: [
            Color.white.opacity(0.055),
            Color.white.opacity(0.018),
            Color.white.opacity(0.04)
        ], startPoint: .topLeading, endPoint: .bottomTrailing)

    var body: some View {
        ZStack {
            Rectangle().fill(Color(white: 0.13).opacity(0.32))
            if let image {
                // 不加 opacity transition:缩略图升展示图时旧图直接被新图替换,
                // 若交叉淡入会透出底下暗色占位,滑动停稳时闪黑一下。
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Self.placeholderGradient)
            }
        }
        .clipped()
    }
}

/// 轮播单卡的封面加载容器：一份加载任务同时供给主封面与倒影，避免重复下载/解码。
/// 侧卡只加载 520px 缩略图；仅中心卡在停留约 150ms 后才升级 800px 展示图，
/// 快速甩过中心不停留的卡不触发展示图下载，不与音频流抢带宽。
/// 已缓存/已加载的展示图直接显示，离开中心不降级，避免闪烁。
private struct CardCover<Content: View>: View {
    let key: String
    let isCenter: Bool
    @ViewBuilder let content: (UIImage?) -> Content
    @State private var thumbnail: UIImage?
    @State private var image: UIImage?
    /// 当前 thumbnail/image 对应的 key；key 变化（换歌单）时清掉旧图，避免串图。
    @State private var loadedKey: String?

    /// 首帧同步读内存缓存：窗口移动新建卡片时 @State 为空，若等 .task
    /// 异步赋值，已缓存的图也会先闪占位再淡入——这正是「周围封面刷新
    /// 一次」的残留真因。同步兜底后已缓存封面首帧即显示，无占位无淡入。
    private var displayedImage: UIImage? {
        if loadedKey == key, let shown = image ?? thumbnail { return shown }
        return CoverCache.shared.cached(key) ?? CoverCache.shared.cachedThumbnail(key)
    }

    var body: some View {
        content(displayedImage)
            .task(id: "\(isCenter)-\(key)") {
                let startedAt = Date()
                let cache = CoverCache.shared
                if loadedKey != key {
                    loadedKey = key
                    thumbnail = nil
                    image = nil
                }
                // 已缓存展示图直接显示（不产生新流量），侧卡也不例外。
                if let cached = cache.cached(key) {
                    if image !== cached {
                        image = cached
                        thumbnail = cached
                    }
                    return
                }
                if thumbnail == nil, let cachedThumbnail = cache.cachedThumbnail(key) {
                    thumbnail = cachedThumbnail
                }
                // 下载失败自动重试（退避）：重装后缓存全空、弱网超时
                // 不能让占位图永久挂着。任务取消（滑走）即停。
                var attempt = 0
                while thumbnail == nil, !Task.isCancelled, loadedKey == key {
                    if let quick = await cache.loadThumbnail(key) {
                        guard !Task.isCancelled, loadedKey == key else { return }
                        thumbnail = quick
                        break
                    }
                    attempt += 1
                    if attempt > 8 { break }
                    try? await Task.sleep(nanoseconds: cache.coverRetryDelayNanoseconds(attempt: attempt))
                }
                // 侧卡到此为止，只用缩略图；已加载的展示图保留不降级。
                guard isCenter, image == nil, !Task.isCancelled else { return }
                // 升展示图前等满约 150ms（从成为中心卡算起），甩过不停留则任务被取消。
                let elapsed = Date().timeIntervalSince(startedAt)
                if elapsed < 0.15 {
                    try? await Task.sleep(nanoseconds: UInt64((0.15 - elapsed) * 1_000_000_000))
                }
                guard !Task.isCancelled, loadedKey == key else { return }
                if let cached = cache.cached(key) {
                    image = cached
                    thumbnail = cached
                    return
                }
                if let display = await cache.load(key) {
                    guard !Task.isCancelled, loadedKey == key else { return }
                    // 保留缩略图直到展示图就绪后直接替换,不淡入、不露暗底。
                    image = display
                }
            }
    }
}

/// 小尺寸封面（播放栏 50pt、头像 42~88pt）：520px 缩略图已远超 @3x 所需，
/// 不再升级下载展示图；仅当展示图已在缓存中时直接复用（不产生新流量）。
struct Cover: View {
    let key: String
    var placeholderTint: Color = .white.opacity(0.5)
    @State private var thumbnail: UIImage?
    /// 当前 thumbnail 对应的 key。切歌 key 变化时必须清掉旧图，
    /// 否则下载循环因 thumbnail 非 nil 永不执行，新封面未缓存时
    /// 播放栏会一直挂着上一首的图（歌名已更新、封面没变）。
    @State private var loadedKey: String?

    var body: some View {
        // 首帧同步读缓存，切歌时已缓存封面直接显示，不闪占位不淡入。
        CoverImage(image: (loadedKey == key ? thumbnail : nil)
            ?? CoverCache.shared.cached(key)
            ?? CoverCache.shared.cachedThumbnail(key))
        .task(id: key) {
            let cache = CoverCache.shared
            if loadedKey != key {
                loadedKey = key
                thumbnail = nil
            }
            if let cached = cache.cached(key) {
                thumbnail = cached
                return
            }
            if let cachedThumbnail = cache.cachedThumbnail(key) {
                thumbnail = cachedThumbnail
            }
            var attempt = 0
            while thumbnail == nil, !Task.isCancelled, loadedKey == key {
                if let quick = await cache.loadThumbnail(key) {
                    guard !Task.isCancelled, loadedKey == key else { return }
                    thumbnail = quick
                    break
                }
                attempt += 1
                if attempt > 8 { break }
                try? await Task.sleep(nanoseconds: cache.coverRetryDelayNanoseconds(attempt: attempt))
            }
        }
    }
}

// MARK: - Coverflow 封面墙(每张封面 = 一首歌,albums 中的 id 为歌曲 id)

struct AlbumCarouselView: View {
    let albums: [NeteaseAlbum]
    var transitionStage: PlaybackTransitionStage = .idle
    /// 每次变化都表示"定位到当前播放歌曲"(点播放栏封面)
    var locateTick: Int = 0
    /// 每次变化都表示"回到第一张封面"(双击播放栏歌名/空白区)
    var homeTick: Int = 0
    var isImmersive: Bool = false
    /// 歌词状态:双击中心封面切换。歌词只占中心封面方块那一块,
    /// 两侧封面与倒影保留变暗,中心标题保留,不是单开一页。
    @Binding var showLyrics: Bool
    /// 搜索态:albums 为搜索结果。搜索态不写上次中心位置持久化,
    /// 避免污染歌单位置;点播队列为搜索结果顺序。
    var isSearchMode: Bool = false
    /// 新一轮搜索结果令牌:变化表示新关键词/新范围的首批结果到达,
    /// 中心重置到首条;续拉追加不改令牌,中心不跳。
    var searchGeneration: Int = 0
    /// 搜索态中心距尾部 ≤5 时回调,上层据此续拉下一页(全局搜索)。
    var onNearEnd: () -> Void = {}
    var onUserInteraction: () -> Void = {}
    /// 双击切换歌词时通知上层,避免同一次双击又触发沉浸 UI 切换。
    var onLyricsToggle: () -> Void = {}
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var themeManager = ThemeManager.shared
    /// 只订阅 isPlaying(标题显隐用):不整体观察 player,播放进度
    /// 每 0.5 秒发布不会牵连轮播 15 张卡重绘。
    @State private var isPlaying = AudioPlayer.shared.isPlaying
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    /// 窗口尺寸缓存:stableLayoutSize 原先每次 body 都扫描
    /// connectedScenes/windows,拖动 120Hz 下纯属浪费;只在出现/
    /// 方向变化/回前台时重取,键盘升降不触发(几何冻结不变)。
    @State private var cachedLayoutSize: CGSize?

    @State private var pos:          CGFloat = 0
    @State private var center:       Int     = 0
    @State private var isDragging:   Bool    = false
    /// 左右滑动浏览中(含松手吸附动画):标题强制可见,停稳后才按播放状态淡出。
    @State private var isBrowsing:   Bool    = false
    @State private var browseEndTask: Task<Void, Never>?
    @State private var dragStartPos: CGFloat = 0
    @State private var bounce:       Bool    = false
    @State private var lastTickDate: Date    = .distantPast
    @State private var snapTask: Task<Void, Never>?
    @State private var prefetchTask: Task<Void, Never>?
    /// 中心封面单击/双击消歧:单击动作延迟 0.32 秒待确认不是双击,
    /// 双击则取消单击动作改切歌词,不会误触发播放/暂停。
    /// 已处理过的搜索令牌:空结果->有结果分支重现时 onChange 不一定
    /// 触发,onAppear 靠它判断要不要重置中心;普通重现不跳位置。
    @State private var lastSeenSearchGeneration = -1
    @State private var lastCenterTap = Date.distantPast
    @State private var pendingCenterTap: Task<Void, Never>?
    /// 键盘升降动画进行中:此期间卡片变换屏蔽一切隐式动画,
    /// 系统键盘事务不能插值 position/rotation3D 把封面拉散。
    /// 键盘动画结束即解除,吸附弹簧/切歌动画不受影响。
    @State private var keyboardTransitioning = false
    @State private var keyboardTransitionTask: Task<Void, Never>?

    init(albums: [NeteaseAlbum],
         transitionStage: PlaybackTransitionStage = .idle,
         locateTick: Int = 0,
         homeTick: Int = 0,
         isImmersive: Bool = false,
         showLyrics: Binding<Bool>,
         isSearchMode: Bool = false,
         searchGeneration: Int = 0,
         onNearEnd: @escaping () -> Void = {},
         onUserInteraction: @escaping () -> Void = {},
         onLyricsToggle: @escaping () -> Void = {}) {
        self.albums = albums
        self.transitionStage = transitionStage
        self.locateTick = locateTick
        self.homeTick = homeTick
        self.isImmersive = isImmersive
        self._showLyrics = showLyrics
        self.isSearchMode = isSearchMode
        self.searchGeneration = searchGeneration
        self.onNearEnd = onNearEnd
        self.onUserInteraction = onUserInteraction
        self.onLyricsToggle = onLyricsToggle
        // 首次渲染就定位到上次退出的中心封面,不先闪首页再跳;
        // 上次中心已不在列表里则回退首页。
        let savedID = UserDefaults.standard.integer(forKey: "bobo_last_center_song_id")
        let idx = albums.firstIndex(where: { $0.id == savedID }) ?? 0
        _pos = State(initialValue: CGFloat(idx))
        _center = State(initialValue: idx)
    }

    private let cardSize:     CGFloat = 240
    private let reflectH:     CGFloat = 118
    private let reflectGap:   CGFloat = 0
    /// 密集 Cover Flow:侧卡转角加大到 62°,横向位置非线性压缩
    /// (见 xOffset),中心卡放大、侧卡间距收紧,左右各可见 5-6 张。
    private let maxAngle:     Double  = 62
    /// 手指移动多少 pt 走一张封面。卡间距 96，取 84 接近 1:1 跟手，
    /// 又不至于翻很多张时滑太多次（原 68 放大 1.4 倍偏飘）。
    private let ptPerUnit:    CGFloat = 84

    /// 轮播纵向偏移:横屏未隐藏 UI 时整体下移一点,封面顶部不被遮挡;
    /// 隐藏 UI(沉浸)时回到居中附近,靠现有 isImmersive 动画平滑过渡不跳变。
    private func carouselYOffset(totalH: CGFloat) -> CGFloat {
        if isImmersive { return 8 }
        if verticalSizeClass == .compact { return -totalH * 0.08 + 18 }
        return -totalH * 0.08
    }

    private var pivotY: CGFloat {
        (cardSize / 2) / (cardSize + reflectGap + reflectH)
    }

    /// 几何冻结(A 方案):卡片位置/缩放/歌词块一律按窗口尺寸算,
    /// 不用 GeometryReader 的 geo.size——键盘升降时 geo 高度被系统
    /// 动画插值,卡片 position 随之被拉歪散开(真机录屏)。窗口
    /// bounds 不随键盘变化;横竖屏/分屏时随窗口尺寸更新
    /// (verticalSizeClass 变化会触发重渲染重新取尺寸)。
    private var stableLayoutSize: CGSize {
        if let cachedLayoutSize { return cachedLayoutSize }
        return Self.currentWindowSize
    }

    private static var currentWindowSize: CGSize {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first
        if let window = scene?.windows.first(where: { $0.isKeyWindow })
            ?? scene?.windows.first {
            return window.bounds.size
        }
        return UIScreen.main.bounds.size
    }

    var body: some View {
        if albums.isEmpty {
            Color.clear
        } else {
            GeometryReader { geo in
                let layoutSize = stableLayoutSize
                ZStack {
                    ForEach(visibleIndices, id: \.self) { i in
                        cardView(i: i, layoutSize: layoutSize)
                    }

                    // 左右边缘渐隐跟随主题背景色:默认纯黑与原来一致,
                    // 浅色主题渐隐到背景色,不再是深色竖条暗角。
                    let edgeColor = themeManager.current.isDefault
                        ? Color.black : themeManager.current.backgroundColor
                    HStack(spacing: 0) {
                        LinearGradient(
                            colors: [edgeColor.opacity(0.92), edgeColor.opacity(0.58), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: min(36, layoutSize.width * 0.10))

                        Spacer(minLength: 0)

                        LinearGradient(
                            colors: [.clear, edgeColor.opacity(0.58), edgeColor.opacity(0.92)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: min(36, layoutSize.width * 0.10))
                    }
                    .frame(height: layoutSize.height)
                    .allowsHitTesting(false)

                    // 中心专辑标题:竖横屏统一叠在中心封面底部(渐变暗罩),
                    // 倒影下方不再显示;左右滑动浏览期间强制可见(播放中也看得到,
                    // 相邻两卡标题交叉淡入淡出),停稳后播放中淡出、暂停保持;
                    // 自动隐藏时一起淡出,但滑动浏览期间强制可见;歌词状态隐藏,不遮挡歌词。
                    // 不拦截手势。
                    // 歌词只占中心封面方块:与中心卡片同位置同尺寸
                    // (含沉浸缩放),背景透明纯黑,上下渐隐。
                    // 两侧封面/倒影保留变暗(见 cardView),中心标题歌词状态隐藏。
                    if showLyrics, let song = store.currentSong {
                        let totalH = cardSize + reflectGap + reflectH
                        let cardCenterY = layoutSize.height / 2 + carouselYOffset(totalH: totalH)
                        let immersiveFitScale = min(1.06, max(0.72, (layoutSize.height - 32) / totalH))
                        let cardScale = (isImmersive ? immersiveFitScale : 1) * 1.08
                        // 封面方块中心相对卡片帧中心的偏移(倒影占下半)
                        let coverCenterY = cardCenterY - (reflectGap + reflectH) / 2 * cardScale
                        LyricsView(song: song) {
                            onLyricsToggle()
                            withAnimation(.easeInOut(duration: 0.35)) { showLyrics = false }
                        }
                        .frame(width: cardSize, height: cardSize)
                        .scaleEffect(cardScale)
                        .position(x: layoutSize.width / 2, y: coverCenterY)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        .zIndex(150)
                    }

                }
                .frame(width: geo.size.width, height: geo.size.height)
                // 沉浸布局由每张封面按可用高度自适应，不再整体放大并向上偏移。
                .animation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.55), value: isImmersive)
                .animation(.easeInOut(duration: 0.35), value: showLyrics)
                // 组合防御:键盘升降事务期间屏蔽轮播子树的隐式动画,
                // 卡片 position/rotation3D/scale 只跟 pos 走,不被系统
                // 键盘动画插值散开。吸附/切歌的 withAnimation 发生在
                // 键盘动画结束后(标志已解除),不受误伤。
                .transaction { transaction in
                    if keyboardTransitioning {
                        transaction.animation = nil
                    }
                }
                .contentShape(Rectangle())
                // 歌词状态下停用轮播拖动,避免中心与歌词歌曲对不上;
                // 封面状态下拖动与原来完全一致。
                .gesture(dragGesture, including: showLyrics ? .none : .all)
            }
            .clipped()
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillShowNotification)) { note in
                markKeyboardTransition(note)
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillHideNotification)) { note in
                markKeyboardTransition(note)
            }
            .onReceive(AudioPlayer.shared.$isPlaying) { playing in
                if isPlaying != playing { isPlaying = playing }
            }
            .onChange(of: verticalSizeClass) { _ in
                // 旋转后窗口 bounds 下一轮 runloop 才稳定,异步重取。
                DispatchQueue.main.async {
                    cachedLayoutSize = Self.currentWindowSize
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    cachedLayoutSize = Self.currentWindowSize
                }
            }
            .onAppear {
                cachedLayoutSize = Self.currentWindowSize
                if isSearchMode {
                    if lastSeenSearchGeneration != searchGeneration {
                        // 从空结果切到有结果时本分支重新出现,onChange 令牌
                        // 不一定触发,这里直接定位首条结果,不走歌单位置恢复。
                        lastSeenSearchGeneration = searchGeneration
                        pos = 0
                        center = 0
                        prefetch(around: 0)
                    }
                    notifyNearEndIfNeeded()
                } else {
                    syncPos()
                }
                SwipeFeedback.prepare()
                CoverCache.shared.updatePriorities(center: center, predictedCenter: center, albums: albums)
            }
            .onChange(of: center) { newCenter in
                CoverCache.shared.updatePriorities(center: newCenter, predictedCenter: newCenter, albums: albums)
                notifyNearEndIfNeeded()
            }
            .onDisappear {
                snapTask?.cancel(); prefetchTask?.cancel()
                browseEndTask?.cancel()
                keyboardTransitionTask?.cancel()
                keyboardTransitioning = false
            }
            .onChange(of: store.currentSong?.id) { oldId, newId in
                guard let newId,
                      let idx = albums.firstIndex(where: { $0.id == newId }) else { return }
                // 切歌跟随规则:中心本来就是上一首播放歌曲时才跟到新歌;
                // 正在别处浏览(中心不是播放歌曲)时不抢位置,播放栏照常更新。
                // 歌词状态保持现有行为(跟随切歌换新词)。
                let centerWasPlayingSong = albums.indices.contains(center)
                    && albums[center].id == oldId
                guard showLyrics || centerWasPlayingSong else { return }
                // 不仅比较整数 center，也校正连续 pos，避免拖动余量导致切歌后索引回弹。
                guard abs(pos - CGFloat(idx)) > 0.001 || center != idx else { return }
                animateTo(idx)
            }
            .onChange(of: locateTick) { _ in locateCurrent() }
            .onChange(of: homeTick) { _ in goFirstCover() }
            .onChange(of: searchGeneration) { generation in
                lastSeenSearchGeneration = generation
                // 新一轮搜索结果到达:中心重置到首条结果。
                // 续拉追加只变 albums 不变令牌,不会走到这里、中心不跳。
                guard isSearchMode, !albums.isEmpty else { return }
                snapTask?.cancel()
                pos = 0
                center = 0
                prefetch(around: 0)
                notifyNearEndIfNeeded()
            }
            .onChange(of: albums) { _ in
                // 歌单变短(取消收藏/刷新缩水)时 center/pos 可能越界,
                // 可见窗口与卡片位置都够不着新列表、封面区整片空白;
                // 先钳回有效范围(空歌单归零)再报续拉。
                clampCenterToAlbums()
                // 续拉追加后若仍贴近尾部(如整页去重后条数没涨),再报一次;
                // 上层有在拉/无更多/失败冷却守卫,不会重复请求。
                notifyNearEndIfNeeded()
            }
            .onChange(of: isSearchMode) { searching in
                // 退出搜索回歌单:恢复到当前歌曲或上次中心位置。
                if !searching { syncPos() }
            }
        }
    }

    /// 把 center/pos 钳回当前歌单有效范围:歌单变短后中心越界会让
    /// 可见窗口为空、卡片位置整体偏移出屏。空歌单归零,不崩不空白
    /// 残留;拖动中的橡皮筋余量(±0.5)不在钳制内,手感不变。
    private func clampCenterToAlbums() {
        guard !albums.isEmpty else {
            center = 0
            pos = 0
            return
        }
        let maxIndex = albums.count - 1
        if center > maxIndex || center < 0 {
            center = min(max(center, 0), maxIndex)
        }
        let maxPos = CGFloat(maxIndex)
        if pos > maxPos + 0.5 || pos < -0.5 {
            pos = min(max(pos, 0), maxPos)
        }
    }

    /// 搜索态中心距尾部 ≤5 时通知上层续拉;非搜索态不报。
    private func notifyNearEndIfNeeded() {
        guard isSearchMode, !albums.isEmpty, albums.count - 1 - center <= 5 else { return }
        onNearEnd()
    }

    /// 密集版左右各可见 5-6 张,渲染范围扩大到 ±7,
    /// 按距中心由近到远创建视图;侧卡只用缩略图,阴影随距离淡出省性能。
    private var visibleIndices: [Int] {
        // 近到远的固定偏移序(同距左先),与原排序结果一致,
        // 每帧不再分配数组排序。可见范围 ±7 不变。
        var result: [Int] = []
        result.reserveCapacity(15)
        // 防御:歌单刚变短、onChange 钳制还没跑的那一帧也按钳后
        // 中心取窗口,不整片空白。空歌单 body 已走 Color.clear。
        guard !albums.isEmpty else { return result }
        let clampedCenter = min(max(center, 0), albums.count - 1)
        for distance in 0...7 {
            if distance == 0 {
                result.append(clampedCenter)
            } else {
                if albums.indices.contains(clampedCenter - distance) {
                    result.append(clampedCenter - distance)
                }
                if albums.indices.contains(clampedCenter + distance) {
                    result.append(clampedCenter + distance)
                }
            }
        }
        return result
    }

    /// 倒影渐隐蒙版只建两份(浅/深),15 卡每帧复用不重建。
    private static let reflectionMaskLight = LinearGradient(
        stops: [
            .init(color: .black.opacity(0.85), location: 0.0),
            .init(color: .black.opacity(0.45), location: 0.30),
            .init(color: .black.opacity(0.15), location: 0.62),
            .init(color: .clear, location: 0.92)
        ], startPoint: .top, endPoint: .bottom)
    private static let reflectionMaskDark = LinearGradient(
        stops: [
            .init(color: .black, location: 0.0),
            .init(color: .black.opacity(0.92), location: 0.18),
            .init(color: .black.opacity(0.55), location: 0.45),
            .init(color: .black.opacity(0.22), location: 0.72),
            .init(color: .clear, location: 1.0)
        ], startPoint: .top, endPoint: .bottom)

    // MARK: 单张卡片

    /// 卡片布局参数(显式类型拆分计算,避免 cardView 表达式过复杂
    /// 导致编译器 type-check 超时)。
    private struct CardLayout {
        let frac: CGFloat
        let af: Double
        let angle: Angle
        let totalH: CGFloat
        let near: Double
        let immersiveScale: CGFloat
        let xPos: CGFloat
        let yPos: CGFloat
        let scale: CGFloat
        let vertical: CGFloat
        let dim: CGFloat
        let saturation: CGFloat
        let pop: CGFloat
        let isCenterCard: Bool
        let isPortraitLayout: Bool
        let sideCardVisible: Bool
        let reflectionVisible: Bool
        let shadowDark: Double
        let shadowLight: Double
    }

    private func cardLayout(i: Int, layoutSize: CGSize) -> CardLayout {
        let frac: CGFloat = CGFloat(i) - pos
        let af: Double = abs(Double(frac))
        let angle = Angle(degrees: min(af, 1) * maxAngle * (frac > 0 ? -1 : 1))
        let totalH: CGFloat = cardSize + reflectGap + reflectH
        let immersiveFitScale: CGFloat = min(1.06, max(0.72, (layoutSize.height - 32) / totalH))
        let nearT: Double = min(1.0, max(0.0, 1.0 - af))
        let near: Double = nearT * nearT * (3 - 2 * nearT)
        let immersiveScale: CGFloat = isImmersive
            ? immersiveFitScale * CGFloat(0.94 + 0.06 * near)
            : 1.0
        // 非线性横向压缩:第一张侧卡离中心约 143pt,之后每张只再外移
        // 约 66pt 并逐渐收紧,形成唱片架式的密集纵深;横屏再密一点。
        let isLandscapeLayout: Bool = verticalSizeClass == .compact
        let density: Double = (isLandscapeLayout ? 0.94 : 1.0) * (isImmersive ? 0.94 : 1.0)
        let mag: Double = (66 * af + 96 * (1 - exp(-1.6 * af))) * density
        let xPos: CGFloat = layoutSize.width / 2 + CGFloat(frac >= 0 ? mag : -mag)
        let yPos: CGFloat = layoutSize.height / 2 + carouselYOffset(totalH: totalH)
        let scale: CGFloat = af <= 1
            ? CGFloat(1.08 - 0.14 * af)
            : CGFloat(max(0.78, 0.94 - 0.03 * (af - 1)))
        let depth: CGFloat = CGFloat(min(1.0, af))
        let vertical: CGFloat = depth * 6
        let dim: CGFloat = CGFloat(min(0.62, af * 0.18))
        let saturation: CGFloat = CGFloat(max(0.55, 1.0 - af * 0.09))
        let pop: CGFloat = bounce ? CGFloat(1.0 + 0.07 * near) : 1.0
        let isCenterCard: Bool = af < 0.5
        let isPortraitLayout: Bool = verticalSizeClass != .compact
        let sideCardVisible: Bool = isPortraitLayout || transitionStage == .idle
            || (af < 1.5
                ? transitionStage.rawValue >= PlaybackTransitionStage.near.rawValue
                : transitionStage.rawValue >= PlaybackTransitionStage.far.rawValue)
        let reflectionVisible: Bool = isPortraitLayout || transitionStage == .idle
            || transitionStage.rawValue >= PlaybackTransitionStage.reflection.rawValue
        let shadowFade: Double = max(0, 1 - af / 3)
        return CardLayout(
            frac: frac, af: af, angle: angle, totalH: totalH, near: near,
            immersiveScale: immersiveScale, xPos: xPos, yPos: yPos, scale: scale,
            vertical: vertical, dim: dim, saturation: saturation, pop: pop,
            isCenterCard: isCenterCard, isPortraitLayout: isPortraitLayout,
            sideCardVisible: sideCardVisible, reflectionVisible: reflectionVisible,
            shadowDark: (0.34 + 0.34 * near) * shadowFade,
            shadowLight: (0.025 + 0.05 * near) * shadowFade)
    }

    @ViewBuilder
    private func cardView(i: Int, layoutSize: CGSize) -> some View {
        let layout = cardLayout(i: i, layoutSize: layoutSize)
        let af = layout.af
        let angle = layout.angle
        let totalH = layout.totalH
        let near = layout.near
        let immersiveScale = layout.immersiveScale
        let xPos = layout.xPos
        let yPos = layout.yPos
        let scale = layout.scale
        let vertical = layout.vertical
        let dim = layout.dim
        let saturation = layout.saturation
        let pop = layout.pop
        let isCenterCard = layout.isCenterCard
        let sideCardVisible = layout.sideCardVisible
        let reflectionVisible = layout.reflectionVisible
        // A 方案:歌词状态侧卡只降亮度(黑色罩层)不降不透明度,
        // 封面保持实心变暗,不透出背景互相透叠;非歌词状态不变。
        let lyricsSideDim: CGFloat = (showLyrics && !isCenterCard) ? 0.55 : 0
        // 浅色背景下黑色压暗罩会让两侧封面发灰:非歌词状态压暗
        // 减半、饱和保留更多;歌词状态中心纯黑,侧卡压暗保持原样。
        let theme = themeManager.current
        let isLightTheme = theme.isLightBackground
        let cornerRadius = theme.coverCornerRadius
        let dimScale: CGFloat = (isLightTheme && !showLyrics) ? 0.45 : 1
        let effectiveDim: CGFloat = max(dim * dimScale, lyricsSideDim)
        let effectiveSaturation: CGFloat = isLightTheme && !showLyrics
            ? max(0.82, saturation) : saturation

        CardCover(key: albums[i].coverUrl, isCenter: isCenterCard) { coverImage in
        ZStack(alignment: .top) {
            // 主封面
            CoverImage(image: coverImage)
                .frame(width: cardSize, height: cardSize)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .saturation(effectiveSaturation)
                .brightness(-Double(effectiveDim) * 0.10)
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color.black.opacity(effectiveDim))
                        .allowsHitTesting(false)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.black.opacity(effectiveDim * 0.18),
                                    Color.clear,
                                    Color.black.opacity(effectiveDim * 0.42)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .allowsHitTesting(false)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.045 + 0.105 * near), .white.opacity(0.008)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: CGFloat(0.55 + 0.30 * near)
                        )
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(
                            layout.shadowDark * (isLightTheme ? 0.45 : 1)),
                        radius: CGFloat(15 + 13 * near),
                        x: 0,
                        y: CGFloat(8 + 8 * near))
                .shadow(color: .white.opacity(layout.shadowLight),
                        radius: CGFloat(5 + 5 * near),
                        x: 0,
                        y: -2)
                // 歌词状态下藏中心封面方块本身,歌词显示在这一块;
                // 中心倒影完全去掉(见下),两侧封面与倒影保留变暗。
                .opacity(showLyrics && isCenterCard ? 0 : 1)

            // 中心标题贴在封面卡片内部(不再是固定屏幕中心的独立浮层):
            // 跟随该卡片滑动/缩放/3D 旋转,暗罩与文字严格裁剪在
            // 封面圆角矩形内,滑动时不会露黑块压住相邻封面。
            // 相邻两卡都渲染标题,透明度按距中心距离连续交叉淡入淡出
            // (旧中心渐隐、新中心渐显),跨卡时暗罩不再硬切闪黑;
            // 暂停显示、滑动浏览强制可见、停稳后播放淡出;
            // 歌词/沉浸隐藏,不拦截手势。长标题单行省略号截断。
            if af < 1 {
                let captionVisibility = (isBrowsing || !isPlaying) ? 1.0 : 0.0
                VStack(spacing: 2) {
                    Text(albums[i].name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(albums[i].artist)
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.62))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 14)
                .frame(width: cardSize)
                .background {
                    LinearGradient(colors: [.clear, .black.opacity(0.72)],
                                   startPoint: .top, endPoint: .bottom)
                }
                .frame(width: cardSize, height: cardSize, alignment: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                // 滑动浏览时标题强制可见(界面已自动隐藏也一样),停稳后沉浸态再淡出。
                .opacity(near * captionVisibility
                         * ((isImmersive && !isBrowsing) ? 0 : 1) * (showLyrics ? 0 : 1))
                .animation(.easeInOut(duration: 0.42), value: isImmersive)
                .animation(.easeInOut(duration: 0.35), value: showLyrics)
                .animation(.easeInOut(duration: 0.35), value: isPlaying)
                .animation(.easeInOut(duration: 0.2), value: isBrowsing)
                .allowsHitTesting(false)
            }

            // 倒影（复用主封面同一 UIImage，不再单独挂加载任务）
            CoverImage(image: coverImage)
                .frame(width: cardSize, height: cardSize)
                .scaleEffect(y: -1)
                .frame(height: reflectH, alignment: .top)
                .clipped()
                // 地板倒影:紧贴封面底边(gap=0)连成反光地板,
                // 上沿方角与封面底无缝衔接,只有下角圆角;整体压暗。
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: cornerRadius,
                                                  bottomTrailingRadius: cornerRadius, topTrailingRadius: 0))
                .saturation(isLightTheme && !showLyrics
                            ? max(0.85, effectiveSaturation * 0.95)
                            : max(0.72, saturation * 0.90))
                // 歌词状态两侧倒影以亮度压暗为主(与主封面 A 方案协调),
                // 不再靠大幅降不透明度;倒影本身的地板渐隐保留。
                .brightness((isLightTheme && !showLyrics ? -0.02 : -0.06)
                            - Double(effectiveDim) * 0.06
                            - ((showLyrics && !isCenterCard) ? 0.30 : 0))
                .contrast(isLightTheme && !showLyrics ? 1.0 : 1.06)
                .blur(radius: isLightTheme && !showLyrics
                      ? min(0.8, 0.35 + af * 0.12)
                      : min(0.35, 0.10 + af * 0.08))
                // 歌词状态:中心倒影完全去掉,两侧倒影保留变暗;切回封面恢复。
                // 浅底上倒影不透明度降低、渐隐提前,避免半透明
                // 矩形硬边;默认/深色主题数值与原来完全一致。
                .opacity((isLightTheme && !showLyrics
                          ? max(0.08, 0.34 - Double(af) * 0.06)
                          : max(0.16, 0.58 - Double(af) * 0.09))
                         * (reflectionVisible ? 1 : 0)
                         * (showLyrics ? (isCenterCard ? 0 : 0.75) : 1))
                .mask {
                    isLightTheme && !showLyrics
                        ? Self.reflectionMaskLight
                        : Self.reflectionMaskDark
                }
                .padding(.top, cardSize + reflectGap)
                .allowsHitTesting(false)
        }
        }
        .frame(width: cardSize, height: totalH)
        .rotation3DEffect(angle,
                          axis: (x: 0, y: 1, z: 0),
                          anchor: UnitPoint(x: 0.5, y: pivotY),
                          perspective: 0.72)
        .scaleEffect(scale * pop * immersiveScale)
        .offset(y: isImmersive ? vertical * 0.72 : vertical)
        .contentShape(Rectangle().size(CGSize(width: cardSize, height: cardSize)))
        .onTapGesture { handleTap(i: i) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(albums[i].name)，\(albums[i].artist)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { handleTap(i: i) }
        .allowsHitTesting(!showLyrics)
        .position(x: xPos, y: yPos)
        // 整卡不透明度只管显隐;歌词侧卡压暗走亮度罩层(A 方案),不透背景。
        .opacity((isCenterCard || sideCardVisible) ? 1 : 0)
        .animation(.easeInOut(duration: 0.35), value: showLyrics)
        .animation(.easeOut(duration: af < 1.5 ? 0.34 : 0.40).delay(af < 1.5 ? 0 : 0.06), value: transitionStage)
        .zIndex(Double(100) - af * 10)
    }

    // MARK: 点击处理

    private func handleTap(i: Int) {
        // 几何冻结后键盘动画影响不到卡片位置,点按立即收键盘。
        onUserInteraction()
        let frac = CGFloat(i) - pos
        let af   = abs(Double(frac))
        guard let song = store.song(forAlbumID: albums[i].id) else { return }
        let queue = isSearchMode ? store.searchSongs : store.songs
        if af >= 0.5 {
            // 侧边封面单击立即播放,不参与双击消歧。
            pendingCenterTap?.cancel()
            lastCenterTap = .distantPast
            animateTo(i)
            store.play(song, queue: queue, queueIsLiked: !isSearchMode)
            return
        }
        // 中心封面:双击切换歌词,单击播放/暂停。
        // 用手动计时消歧,不加会拦截拖动的手势(吸取 PR #56 教训);
        // 单击因此延迟约 0.32 秒,双击不会误触发播放/暂停。
        if Date().timeIntervalSince(lastCenterTap) < 0.32 {
            pendingCenterTap?.cancel()
            pendingCenterTap = nil
            lastCenterTap = .distantPast
            // 中心不是当前播放歌曲时先播它,歌词才对得上。
            if store.currentSong?.id != song.id { store.play(song, queue: queue, queueIsLiked: !isSearchMode) }
            onLyricsToggle()
            withAnimation(.easeInOut(duration: 0.35)) { showLyrics = true }
            return
        }
        lastCenterTap = Date()
        pendingCenterTap?.cancel()
        pendingCenterTap = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled else { return }
            if store.currentSong?.id == song.id {
                AudioPlayer.shared.toggle()
            } else {
                store.play(song, queue: queue, queueIsLiked: !isSearchMode)
            }
        }
    }

    /// 标记键盘升降动画窗口:动画时长(系统给出)+80ms 余量内
    /// keyboardTransitioning 为 true,轮播子树屏蔽隐式动画。
    private func markKeyboardTransition(_ note: Notification) {
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey]
            as? Double ?? 0.25
        keyboardTransitioning = true
        keyboardTransitionTask?.cancel()
        keyboardTransitionTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64((duration + 0.08) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            keyboardTransitioning = false
        }
    }

    // MARK: 拖动手势

    private var dragGesture: some Gesture {
        // 全局坐标:键盘收起时视图 frame 变化不会让 local
        // translation 跳变、把 pos 带飞。
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { v in
                if !isDragging {
                    // 几何冻结后滑动立即收键盘/隐藏搜索框(279 手感),
                    // 卡片位置不随键盘尺寸变化,不会散开拉伸。
                    onUserInteraction()
                    // 开始滑动就取消待确认的中心单击,避免滑完又误播/误停。
                    pendingCenterTap?.cancel()
                    lastCenterTap = .distantPast
                    isDragging   = true
                    // 滑动浏览期间标题强制可见,播放中也看得到歌名歌手。
                    browseEndTask?.cancel()
                    isBrowsing   = true
                    snapTask?.cancel()
                    prefetchTask?.cancel()
                    dragStartPos = pos
                    SwipeFeedback.prepare()
                    // 进入拖动：并发从 4 提到 8，丢弃后台预加载等待
                    Task { await CoverDataPool.shared.setDragging(true) }
                }
                let raw       = dragStartPos - v.translation.width / ptPerUnit
                // 单帧限幅:pos 每帧最多变化 0.6 张(120Hz 快甩足够),
                // 任何坐标/布局跳变都不能让 pos 瞬间飞出散开。
                let newPos    = min(max(rubberBanded(raw), pos - 0.6), pos + 0.6)
                let predictedRaw = dragStartPos - v.predictedEndTranslation.width / ptPerUnit
                let predictedCenter = Int(max(0, min(CGFloat(albums.count - 1), predictedRaw)).rounded())
                let newCenter = Int(max(0, min(CGFloat(albums.count - 1), newPos)).rounded())
                CoverCache.shared.updatePriorities(center: newCenter, predictedCenter: predictedCenter, albums: albums)
                if newCenter != center {
                    let direction = newCenter > center ? 1 : -1
                    // 拖动中的状态更新绝不带动画:键盘事务的隐式动画
                    // 不能插值 pos/center 驱动的卡片变换。
                    withTransaction(Transaction(animation: nil)) {
                        center = newCenter
                    }
                    // 过卡间隔越短甩得越快,触感越轻;音效始终保留。
                    let interval = Date().timeIntervalSince(lastTickDate)
                    lastTickDate = Date()
                    SwipeFeedback.tick(intensity: interval < 0.06 ? 0.45 : interval < 0.12 ? 0.7 : 1.0)
                    prefetch(around: center, direction: direction)
                }
                withTransaction(Transaction(animation: nil)) {
                    pos = newPos
                }
            }
            .onEnded { v in
                isDragging = false
                // 拖动结束：恢复 4 路并发
                Task { await CoverDataPool.shared.setDragging(false) }
                let projected = pos - v.velocity.width / (ptPerUnit * 3.2)
                let snapped = min(max(Int(projected.rounded()), 0), albums.count - 1)
                if snapped != center { SwipeFeedback.tick(intensity: 0.8) }
                withAnimation(.interactiveSpring(response: 0.34, dampingFraction: 0.86, blendDuration: 0.12)) {
                    pos    = CGFloat(snapped)
                    center = snapped
                }
                // 吸附停稳后结束浏览态,播放中标题再淡出,暂停则保持显示。
                // 滑动停稳即持久化中心位置,退出重进恢复到这里。
                if albums.indices.contains(snapped), !isSearchMode {
                    store.persistCenterSongID(albums[snapped].id)
                }
                browseEndTask?.cancel()
                browseEndTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled else { return }
                    isBrowsing = false
                }
                prefetch(around: snapped)
                // 拖动结束后，以落点为中心更新预加载窗口
                CoverPreloadCoordinator.shared.updateCenter(snapped)
            }
    }

    // MARK: 辅助

    /// 边缘橡皮筋：越界拖动阻力渐增，松手由吸附弹簧弹回，不再硬钳住撞墙。
    private func rubberBanded(_ raw: CGFloat) -> CGFloat {
        let maxPos = CGFloat(albums.count - 1)
        if raw < 0 {
            return CGFloat(-0.5 * (1 - exp(Double(raw) / 0.5)))
        }
        if raw > maxPos {
            return maxPos + CGFloat(0.5 * (1 - exp(-Double(raw - maxPos) / 0.5)))
        }
        return raw
    }

    private func animateTo(_ idx: Int) {
        guard albums.indices.contains(idx) else { return }
        if !isSearchMode { store.persistCenterSongID(albums[idx].id) }
        snapTask?.cancel()
        withAnimation(.interactiveSpring(response: 0.42, dampingFraction: 0.84, blendDuration: 0.12)) {
            pos    = CGFloat(idx)
            center = idx
        }
        prefetch(around: idx)
    }

    /// 回到第一张封面(首页):平滑滑动到轮播第一项。
    private func goFirstCover() {
        guard !albums.isEmpty else { return }
        animateTo(0)
    }

    /// 定位到当前播放歌曲:平滑滑动,到位后轻微弹一下
    private func locateCurrent() {
        guard let cur = store.currentSong,
              let idx = albums.firstIndex(where: { $0.id == cur.id }) else { return }
        animateTo(idx)
        snapTask?.cancel()
        snapTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.25, dampingFraction: 0.5)) { bounce = true }
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { bounce = false }
        }
    }

    private func syncPos() {
        let idx: Int
        if let savedID = store.lastCenterSongID,
           let i = albums.firstIndex(where: { $0.id == savedID }) {
            idx = i
        } else if let cur = store.currentSong,
           let i = albums.firstIndex(where: { $0.id == cur.id }) {
            idx = i
        } else {
            idx = 0
        }
        pos    = CGFloat(idx)
        center = idx
        prefetch(around: idx)
        CoverPreloadCoordinator.shared.updateCenter(idx)
    }

    /// 播放地址预取防抖：拖动中中心每变化一次只重置计时、即时更新封面优先级，
    /// 停稳约 400ms 后才为 ±2 首拉地址，避免快速滑动穿过未缓存区域时
    /// 连发几十上百个注定过期用不上的请求（地址约 20 分钟过期）。
    /// 新拖动 / 新落点会取消旧任务；触发时再校验落点，旧任务不覆盖新位置。
    /// 停稳前点播邻歌由 AudioPlayer.address(for:) 即时拉取兜底。
    private func prefetch(around i: Int, direction: Int = 1) {
        guard albums.indices.contains(i) else { return }
        CoverCache.shared.updatePriorities(
            center: i,
            predictedCenter: max(0, min(albums.count - 1, i + direction * 2)),
            albums: albums
        )
        prefetchTask?.cancel()
        prefetchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, center == i, albums.indices.contains(i) else { return }
            var ids: [Int] = []
            for idx in (i - 2)...(i + 2) where albums.indices.contains(idx) {
                ids.append(albums[idx].id)
            }
            AudioPlayer.shared.warmAddress(ids)
        }
    }
}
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
    static let noDiskCacheSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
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
        guard let url = URL(string: key) else { return nil }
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
            url: url,
            cachePolicy: useURLCache ? .returnCacheDataElseLoad : .reloadIgnoringLocalCacheData,
            timeoutInterval: 25)
        request.httpShouldHandleCookies = true
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let session = useURLCache ? URLSession.shared : Self.noDiskCacheSession
        guard let (data, response) = try? await session.data(for: request),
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
    func updateCenter(_ center: Int) {
        guard abs(center - currentCenter) > 5 else { return }
        currentCenter = center
        generation += 1
        preloadTask?.cancel()
        preloadTask = nil
        restartWindow()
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

    private init() {
        displayStore.totalCostLimit = 128 * 1024 * 1024
        thumbnailStore.totalCostLimit = 48 * 1024 * 1024
        URLCache.shared.memoryCapacity = 64 * 1024 * 1024
        // URLCache 现在只服务 800px 展示图（520px 缩略图改走无磁盘缓存
        // session + 自有 Covers 目录），150MB 足够；网易云 API 用自有
        // session，不受影响。
        URLCache.shared.diskCapacity = 150 * 1024 * 1024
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
        }
        assign(center, 1000)
        for distance in 1...5 {
            assign(center - distance, 700 - distance * 40)
            assign(center + distance, 700 - distance * 40)
        }
        for distance in 0...3 {
            assign(predictedCenter - distance, 300 - distance * 30)
            assign(predictedCenter + distance, 300 - distance * 30)
        }
        Task { await CoverDataPool.shared.setPriorities(values) }
    }

    /// 网易云 CDN 支持 param=宽y高，按目标像素尺寸限流下载，不再传原图；
    /// 非网易云域名无法限流，回退原始 URL（仅靠解码上限省内存）。
    private func sizedCoverURL(for key: String, pixelSize: Int) -> String {
        guard var components = URLComponents(string: key),
              let host = components.host?.lowercased(),
              host.hasSuffix("music.126.net") else { return key }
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

        let previewKey = sizedCoverURL(for: key, pixelSize: 520)

        // 2. 磁盘命中：一次 IO 拿到数据，直接 decode 返回，不经过并发门
        if let diskData = await PersistentLibraryCache.coverData(for: previewKey) {
            let image = await Self.decode(data: diskData, maxPixelSize: 520)
            if let image {
                thumbnailStore.setObject(image, forKey: key as NSString,
                                         cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
            }
            return image
        }

        // 3. 磁盘未命中：走网络下载（经过 CoverDataPool 并发门）
        guard let downloaded = await CoverDataPool.shared.data(for: previewKey, useURLCache: false) else { return nil }

        // 4. 存入磁盘（异步，不阻塞返回）
        Task {
            await PersistentLibraryCache.saveCoverData(downloaded, for: previewKey)
        }

        // 5. 解码返回
        let image = await Self.decode(data: downloaded, maxPixelSize: 520)
        if let image {
            thumbnailStore.setObject(image, forKey: key as NSString,
                                     cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
        }
        return image
    }

    /// 加载 800px 展示图：中心卡（240pt@3x≈720px）、沉浸放大与锁屏共用同一份，
    /// 经下载池去重、后台解码，不再下载/解码原图。
    func load(_ key: String) async -> UIImage? {
        if let image = cached(key) { return image }
        let displayKey = sizedCoverURL(for: key, pixelSize: 800)
        guard let data = await CoverDataPool.shared.data(for: displayKey, useURLCache: true) else { return nil }
        let image = await Self.decode(data: data, maxPixelSize: 800)
        if let image {
            displayStore.setObject(image, forKey: key as NSString,
                                   cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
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
        guard let url = URL(string: key) else { return nil }
        // 预加载的是 520px 缩略图，只落 Covers 目录，不进 URLCache 避免双份。
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 25)
        request.httpShouldHandleCookies = true
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard !Task.isCancelled,
              let (data, response) = try? await CoverDataPool.noDiskCacheSession.data(for: request),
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

    var body: some View {
        ZStack {
            Rectangle().fill(Color(white: 0.13).opacity(0.32))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            } else {
                Rectangle()
                    .fill(
                        LinearGradient(colors: [
                            Color.white.opacity(0.055),
                            Color.white.opacity(0.018),
                            Color.white.opacity(0.04)
                        ], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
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

    private var displayedImage: UIImage? { image ?? thumbnail }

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
                        withAnimation(.easeOut(duration: 0.16)) {
                            image = cached
                            thumbnail = cached
                        }
                    }
                    return
                }
                if thumbnail == nil, let cachedThumbnail = cache.cachedThumbnail(key) {
                    withAnimation(.easeOut(duration: 0.12)) {
                        thumbnail = cachedThumbnail
                    }
                }
                // 下载失败自动重试（退避）：重装后缓存全空、弱网超时
                // 不能让占位图永久挂着。任务取消（滑走）即停。
                var attempt = 0
                while thumbnail == nil, !Task.isCancelled, loadedKey == key {
                    if let quick = await cache.loadThumbnail(key) {
                        guard !Task.isCancelled, loadedKey == key else { return }
                        withAnimation(.easeOut(duration: 0.16)) {
                            thumbnail = quick
                        }
                        break
                    }
                    attempt += 1
                    if attempt > 8 { break }
                    try? await Task.sleep(nanoseconds: UInt64(min(8, attempt * attempt)) * 500_000_000)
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
                    withAnimation(.easeOut(duration: 0.16)) {
                        image = cached
                        thumbnail = cached
                    }
                    return
                }
                if let display = await cache.load(key) {
                    guard !Task.isCancelled, loadedKey == key else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        image = display
                    }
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
        CoverImage(image: thumbnail)
        .task(id: key) {
            let cache = CoverCache.shared
            if loadedKey != key {
                loadedKey = key
                thumbnail = nil
            }
            if let cached = cache.cached(key) {
                withAnimation(.easeOut(duration: 0.16)) {
                    thumbnail = cached
                }
                return
            }
            if let cachedThumbnail = cache.cachedThumbnail(key) {
                withAnimation(.easeOut(duration: 0.12)) {
                    thumbnail = cachedThumbnail
                }
            }
            var attempt = 0
            while thumbnail == nil, !Task.isCancelled, loadedKey == key {
                if let quick = await cache.loadThumbnail(key) {
                    guard !Task.isCancelled, loadedKey == key else { return }
                    withAnimation(.easeOut(duration: 0.16)) {
                        thumbnail = quick
                    }
                    break
                }
                attempt += 1
                if attempt > 8 { break }
                try? await Task.sleep(nanoseconds: UInt64(min(8, attempt * attempt)) * 500_000_000)
            }
        }
    }
}

// MARK: - Coverflow 封面墙(每张封面 = 一首歌,albums 中的 id 为歌曲 id)

struct AlbumCarouselView: View {
    let albums: [NeteaseAlbum]
    var transitionStage: PlaybackTransitionStage = .idle
    /// 每次变化都表示"定位到当前播放歌曲"
    var locateTick: Int = 0
    var isImmersive: Bool = false
    /// 歌词状态:双击中心封面切换。歌词只占中心封面方块那一块,
    /// 两侧封面与倒影保留变暗,中心标题保留,不是单开一页。
    @Binding var showLyrics: Bool
    var onUserInteraction: () -> Void = {}
    /// 双击切换歌词时通知上层,避免同一次双击又触发沉浸 UI 切换。
    var onLyricsToggle: () -> Void = {}
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var player = AudioPlayer.shared
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var pos:          CGFloat = 0
    @State private var center:       Int     = 0
    /// 标题显示的中心索引:与 center 防抖同步,快甩时不逐张闪烁换字。
    @State private var captionCenter: Int    = 0
    @State private var captionTask:  Task<Void, Never>?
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
    @State private var lastCenterTap = Date.distantPast
    @State private var pendingCenterTap: Task<Void, Never>?

    init(albums: [NeteaseAlbum],
         transitionStage: PlaybackTransitionStage = .idle,
         locateTick: Int = 0,
         isImmersive: Bool = false,
         showLyrics: Binding<Bool>,
         onUserInteraction: @escaping () -> Void = {},
         onLyricsToggle: @escaping () -> Void = {}) {
        self.albums = albums
        self.transitionStage = transitionStage
        self.locateTick = locateTick
        self.isImmersive = isImmersive
        self._showLyrics = showLyrics
        self.onUserInteraction = onUserInteraction
        self.onLyricsToggle = onLyricsToggle
        // 首次渲染就定位到上次退出的中心封面,不先闪首页再跳;
        // 上次中心已不在列表里则回退首页。
        let savedID = UserDefaults.standard.integer(forKey: "bobo_last_center_song_id")
        let idx = albums.firstIndex(where: { $0.id == savedID }) ?? 0
        _pos = State(initialValue: CGFloat(idx))
        _center = State(initialValue: idx)
        _captionCenter = State(initialValue: idx)
    }

    private let cardSize:     CGFloat = 240
    private let reflectH:     CGFloat = 108
    private let reflectGap:   CGFloat = 6
    private let spacing:      CGFloat = 96
    private let anglePerUnit: Double  = 43
    private let maxAngle:     Double  = 68
    /// 手指移动多少 pt 走一张封面。卡间距 96，取 84 接近 1:1 跟手，
    /// 又不至于翻很多张时滑太多次（原 68 放大 1.4 倍偏飘）。
    private let ptPerUnit:    CGFloat = 84

    private var pivotY: CGFloat {
        (cardSize / 2) / (cardSize + reflectGap + reflectH)
    }

    var body: some View {
        if albums.isEmpty {
            Color.clear
        } else {
            GeometryReader { geo in
                ZStack {
                    ForEach(visibleIndices, id: \.self) { i in
                        cardView(i: i, geo: geo)
                    }

                    HStack(spacing: 0) {
                        LinearGradient(
                            colors: [.black.opacity(0.92), .black.opacity(0.58), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: min(58, geo.size.width * 0.16))

                        Spacer(minLength: 0)

                        LinearGradient(
                            colors: [.clear, .black.opacity(0.58), .black.opacity(0.92)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: min(58, geo.size.width * 0.16))
                    }
                    .frame(height: geo.size.height)
                    .allowsHitTesting(false)

                    // 中心专辑标题:竖横屏统一叠在中心封面底部(渐变暗罩),
                    // 倒影下方不再显示;左右滑动浏览期间强制可见(播放中也看得到,
                    // 文字跟随最近中心、防抖换字),停稳后播放中淡出、暂停保持;
                    // 算进 UI 隐藏:沉浸隐藏时一起淡出;歌词状态隐藏,不遮挡歌词。
                    // 不拦截手势。
                    // 歌词只占中心封面方块:与中心卡片同位置同尺寸
                    // (含沉浸缩放),背景透明纯黑,上下渐隐。
                    // 两侧封面/倒影保留变暗(见 cardView),中心标题歌词状态隐藏。
                    if showLyrics, let song = store.currentSong {
                        let totalH = cardSize + reflectGap + reflectH
                        let cardCenterY = geo.size.height / 2 + (isImmersive ? 8 : -totalH * 0.08)
                        let immersiveFitScale = min(1.06, max(0.72, (geo.size.height - 32) / totalH))
                        let cardScale = isImmersive ? immersiveFitScale : 1
                        // 封面方块中心相对卡片帧中心的偏移(倒影占下半)
                        let coverCenterY = cardCenterY - (reflectGap + reflectH) / 2 * cardScale
                        LyricsView(song: song) {
                            onLyricsToggle()
                            withAnimation(.easeInOut(duration: 0.35)) { showLyrics = false }
                        }
                        .frame(width: cardSize, height: cardSize)
                        .scaleEffect(cardScale)
                        .position(x: geo.size.width / 2, y: coverCenterY)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        .zIndex(150)
                    }

                    if albums.indices.contains(captionCenter) {
                        let totalH = cardSize + reflectGap + reflectH
                        let cardCenterY = geo.size.height / 2 + (isImmersive ? 8 : -totalH * 0.08)
                        let settled = max(0, 1 - abs(pos - CGFloat(center)) * 2)
                        let immersiveFitScale = min(1.06, max(0.72, (geo.size.height - 32) / totalH))
                        let cardScale = isImmersive ? immersiveFitScale : 1
                        // 封面下沿在卡片坐标系中的位置(卡片中心为原点)
                        let coverBottomY = cardCenterY + (cardSize - totalH / 2) * cardScale
                        VStack(spacing: 2) {
                            Text(albums[captionCenter].name)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                            Text(albums[captionCenter].artist)
                                .font(.system(size: 11))
                                .foregroundColor(.white.opacity(0.62))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 14)
                        .frame(width: cardSize * cardScale)
                        .background {
                            LinearGradient(colors: [.clear, .black.opacity(0.72)],
                                           startPoint: .top, endPoint: .bottom)
                        }
                        // 滑动浏览期间强制可见(播放中也看得到);停稳后
                        // 播放淡出、暂停保持;歌词状态隐藏(竖横屏同规则),
                        // 沉浸隐藏一并淡出。
                        .opacity((isBrowsing ? 1 : Double(settled) * (player.isPlaying ? 0 : 1))
                                 * (isImmersive ? 0 : 1) * (showLyrics ? 0 : 1))
                        .animation(.easeInOut(duration: 0.42), value: isImmersive)
                        .animation(.easeInOut(duration: 0.35), value: showLyrics)
                        .animation(.easeInOut(duration: 0.35), value: player.isPlaying)
                        .animation(.easeInOut(duration: 0.2), value: isBrowsing)
                        .position(x: geo.size.width / 2, y: coverBottomY - 24)
                        // 卡片 zIndex 为 100 起,标题必须压在卡片之上,
                        // 否则横屏叠字会被中心封面盖住。
                        .zIndex(200)
                        .allowsHitTesting(false)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                // 沉浸布局由每张封面按可用高度自适应，不再整体放大并向上偏移。
                .animation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.55), value: isImmersive)
                .animation(.easeInOut(duration: 0.35), value: showLyrics)
                .contentShape(Rectangle())
                // 歌词状态下停用轮播拖动,避免中心与歌词歌曲对不上;
                // 封面状态下拖动与原来完全一致。
                .gesture(dragGesture, including: showLyrics ? .none : .all)
            }
            .clipped()
            .onAppear {
                syncPos()
                captionCenter = center
                SwipeFeedback.prepare()
                CoverCache.shared.updatePriorities(center: center, predictedCenter: center, albums: albums)
            }
            .onChange(of: center) { newCenter in
                CoverCache.shared.updatePriorities(center: newCenter, predictedCenter: newCenter, albums: albums)
                // 标题文字防抖跟随最近中心:慢滑及时更新,快甩不逐张闪烁。
                captionTask?.cancel()
                captionTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 90_000_000)
                    guard !Task.isCancelled, center == newCenter else { return }
                    captionCenter = newCenter
                }
            }
            .onDisappear {
                snapTask?.cancel(); prefetchTask?.cancel()
                captionTask?.cancel(); browseEndTask?.cancel()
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
        }
    }

    /// 维持 ±5 张渲染范围，按距中心由近到远创建视图。
    private var visibleIndices: [Int] {
        let lo = max(0, center - 5)
        let hi = min(albums.count - 1, center + 5)
        guard lo <= hi else { return [] }
        return Array(lo...hi).sorted {
            let leftDistance = abs($0 - center)
            let rightDistance = abs($1 - center)
            if leftDistance != rightDistance { return leftDistance < rightDistance }
            return $0 < $1
        }
    }

    // MARK: 单张卡片

    @ViewBuilder
    private func cardView(i: Int, geo: GeometryProxy) -> some View {
        let frac     = CGFloat(i) - pos
        let af       = abs(Double(frac))
        let angle    = Angle(degrees: min(af * anglePerUnit, maxAngle) * (frac > 0 ? -1 : 1))
        let totalH   = cardSize + reflectGap + reflectH
        let immersiveFitScale = min(1.06, max(0.72, (geo.size.height - 32) / totalH))
        let immersiveScale = isImmersive
            ? immersiveFitScale * (af < 0.5 ? 1.0 : 0.94)
            : 1.0
        let xSpacing = isImmersive ? spacing * 0.92 : spacing
        let xPos     = geo.size.width / 2 + frac * xSpacing
        // 沉浸时以“封面 + 倒影”的完整高度作为定位基准，整体垂直居中。
        // 仅将沉浸模式的封面与倒影整体轻微下移，其他尺寸与透视参数保持不变。
        let yPos     = geo.size.height / 2 + (isImmersive ? 8 : -totalH * 0.08)
        let scale    = CGFloat(max(0.68, 1.0 - af * 0.13))
        let depth    = CGFloat(min(1.0, af))
        let vertical = depth * 9
        let dim      = CGFloat(min(0.68, af * 0.24))
        let saturation = CGFloat(max(0.48, 1.0 - af * 0.12))
        let isNear   = af < 0.5
        let pop      = (isNear && bounce) ? CGFloat(1.07) : CGFloat(1.0)
        let isCenterCard = af < 0.5
        let isPortraitLayout = verticalSizeClass != .compact
        let sideCardVisible = isPortraitLayout || transitionStage == .idle || (af < 1.5 ? transitionStage.rawValue >= PlaybackTransitionStage.near.rawValue : transitionStage.rawValue >= PlaybackTransitionStage.far.rawValue)
        let reflectionVisible = isPortraitLayout || transitionStage == .idle || transitionStage.rawValue >= PlaybackTransitionStage.reflection.rawValue

        CardCover(key: albums[i].coverUrl, isCenter: isCenterCard) { coverImage in
        ZStack(alignment: .top) {
            // 主封面
            CoverImage(image: coverImage)
                .frame(width: cardSize, height: cardSize)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .saturation(saturation)
                .brightness(-Double(dim) * 0.10)
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black.opacity(dim))
                        .allowsHitTesting(false)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.black.opacity(dim * 0.18),
                                    Color.clear,
                                    Color.black.opacity(dim * 0.42)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .allowsHitTesting(false)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(isNear ? 0.15 : 0.045), .white.opacity(0.008)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: isNear ? 0.85 : 0.55
                        )
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(isNear ? 0.68 : 0.34),
                        radius: isNear ? 28 : 15,
                        x: 0,
                        y: isNear ? 16 : 8)
                .shadow(color: .white.opacity(isNear ? 0.075 : 0.025),
                        radius: isNear ? 10 : 5,
                        x: 0,
                        y: -2)
                // 歌词状态下藏中心封面方块本身,歌词显示在这一块;
                // 中心倒影完全去掉(见下),两侧封面与倒影保留变暗。
                .opacity(showLyrics && isCenterCard ? 0 : 1)

            // 倒影（复用主封面同一 UIImage，不再单独挂加载任务）
            CoverImage(image: coverImage)
                .frame(width: cardSize, height: cardSize)
                .scaleEffect(y: -1)
                .frame(height: reflectH, alignment: .top)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .saturation(max(0.78, saturation * 0.94))
                .brightness(-Double(dim) * 0.045)
                .contrast(1.06)
                .blur(radius: 0.10 + af * 0.18)
                // 歌词状态:中心倒影完全去掉,两侧倒影保留变暗;切回封面恢复。
                .opacity(max(0.30, 0.50 - Double(af) * 0.10) * (reflectionVisible ? 1 : 0)
                         * (showLyrics ? (isCenterCard ? 0 : 0.45) : 1))
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.0),
                            .init(color: .black.opacity(0.88), location: 0.24),
                            .init(color: .black.opacity(0.48), location: 0.58),
                            .init(color: .black.opacity(0.16), location: 0.82),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint:   .bottom
                    )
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
        .allowsHitTesting(!showLyrics)
        .position(x: xPos, y: yPos)
        .opacity((isCenterCard || sideCardVisible)
                 ? (showLyrics && !isCenterCard ? 0.35 : 1) : 0)
        .animation(.easeOut(duration: af < 1.5 ? 0.34 : 0.40).delay(af < 1.5 ? 0 : 0.06), value: transitionStage)
        .zIndex(Double(100) - af * 10)
    }

    // MARK: 点击处理

    private func handleTap(i: Int) {
        onUserInteraction()
        let frac = CGFloat(i) - pos
        let af   = abs(Double(frac))
        guard let song = store.songs.first(where: { $0.id == albums[i].id }) else { return }
        if af >= 0.5 {
            // 侧边封面单击立即播放,不参与双击消歧。
            pendingCenterTap?.cancel()
            lastCenterTap = .distantPast
            animateTo(i)
            store.play(song)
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
            if store.currentSong?.id != song.id { store.play(song) }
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
                store.play(song)
            }
        }
    }

    // MARK: 拖动手势

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { v in
                if !isDragging {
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
                let newPos    = rubberBanded(raw)
                let predictedRaw = dragStartPos - v.predictedEndTranslation.width / ptPerUnit
                let predictedCenter = Int(max(0, min(CGFloat(albums.count - 1), predictedRaw)).rounded())
                let newCenter = Int(max(0, min(CGFloat(albums.count - 1), newPos)).rounded())
                CoverCache.shared.updatePriorities(center: newCenter, predictedCenter: predictedCenter, albums: albums)
                if newCenter != center {
                    let direction = newCenter > center ? 1 : -1
                    center = newCenter
                    // 过卡间隔越短甩得越快,触感越轻;音效始终保留。
                    let interval = Date().timeIntervalSince(lastTickDate)
                    lastTickDate = Date()
                    SwipeFeedback.tick(intensity: interval < 0.06 ? 0.45 : interval < 0.12 ? 0.7 : 1.0)
                    prefetch(around: center, direction: direction)
                }
                pos = newPos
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
                // 落点标题立即对齐;吸附停稳后结束浏览态,
                // 播放中标题再淡出,暂停则保持显示。
                captionTask?.cancel()
                captionCenter = snapped
                // 滑动停稳即持久化中心位置,退出重进恢复到这里。
                if albums.indices.contains(snapped) {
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
        store.persistCenterSongID(albums[idx].id)
        snapTask?.cancel()
        withAnimation(.interactiveSpring(response: 0.42, dampingFraction: 0.84, blendDuration: 0.12)) {
            pos    = CGFloat(idx)
            center = idx
        }
        prefetch(around: idx)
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
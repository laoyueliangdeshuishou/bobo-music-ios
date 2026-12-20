import SwiftUI
import UIKit
import AudioToolbox
import ImageIO
import CoreMotion

// MARK: - 滑动触感与音效

@MainActor
enum SwipeFeedback {
    private static let generator = UIImpactFeedbackGenerator(style: .medium)

    static func prepare() { generator.prepare() }

    /// 每滑过一张封面:中等强度触感 + 轻微的点击音(系统 Tock 音,遵循静音开关)
    static func tick() {
        generator.impactOccurred(intensity: 1.0)
        generator.prepare()
        AudioServicesPlaySystemSound(1104)
    }
}

// MARK: - 封面缓存与两阶段解码

/// 同一 URL 的下载任务只存在一份。调用方取消等待不会清除已完成的 URLCache 数据。
private actor CoverDataPool {
    static let shared = CoverDataPool()

    private struct Waiter {
        let key: String
        let order: Int
        let priority: Int
        let continuation: CheckedContinuation<Void, Never>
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
            // 把优先级 <= 100 的等待任务（后台预加载）直接丢弃，立刻腾出等待槽
            let dropped = waiters.filter { ($0.priority) <= 100 }
            waiters.removeAll { ($0.priority) <= 100 }
            for w in dropped { w.continuation.resume() }
            // 补充刚腾出来的活跃槽位给剩余等待者
            drainWaiters()
        }
    }

    func setPriorities(_ values: [String: Int]) {
        priorities = values
    }

    /// 只走网络的下载入口，不处理磁盘缓存。磁盘命中由调用方直接返回，不经过此入口。
    func data(for key: String) async -> Data? {
        if let task = inFlight[key] { return await task.value }
        guard let url = URL(string: key) else { return nil }
        let task = Task.detached(priority: .userInitiated) {
            await CoverDataPool.shared.download(url, key: key)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    /// 等待队列按最新视图优先级动态排序，而不是按请求创建时间 FIFO 出队。
    private func acquireDownloadSlot(for key: String) async {
        if activeDownloads < maximumConcurrentDownloads {
            activeDownloads += 1
            return
        }
        let p = priorities[key, default: 0]
        await withCheckedContinuation { continuation in
            nextOrder += 1
            waiters.append(Waiter(key: key, order: nextOrder, priority: p, continuation: continuation))
        }
    }

    private func releaseDownloadSlot() {
        activeDownloads = max(0, activeDownloads - 1)
        drainWaiters()
    }

    /// 按优先级（高到低）→ 入队顺序（早到晚）出队，补满当前并发上限。
    private func drainWaiters() {
        while activeDownloads < maximumConcurrentDownloads, !waiters.isEmpty {
            waiters.sort {
                $0.priority != $1.priority ? $0.priority > $1.priority : $0.order < $1.order
            }
            let next = waiters.removeFirst()
            activeDownloads += 1
            next.continuation.resume()
        }
    }

    private func download(_ url: URL, key: String) async -> Data? {
        await acquireDownloadSlot(for: key)
        defer { releaseDownloadSlot() }
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad,
                                 timeoutInterval: 25)
        request.httpShouldHandleCookies = true
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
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

    private let fullStore = NSCache<NSString, UIImage>()
    private let thumbnailStore = NSCache<NSString, UIImage>()

    private init() {
        fullStore.totalCostLimit = 128 * 1024 * 1024
        thumbnailStore.totalCostLimit = 48 * 1024 * 1024
        URLCache.shared.memoryCapacity = 64 * 1024 * 1024
        URLCache.shared.diskCapacity = 600 * 1024 * 1024
    }

    func cached(_ key: String) -> UIImage? {
        fullStore.object(forKey: key as NSString)
    }

    func cachedThumbnail(_ key: String) -> UIImage? {
        thumbnailStore.object(forKey: key as NSString)
    }

    func clearMemoryCache() {
        fullStore.removeAllObjects()
        thumbnailStore.removeAllObjects()
    }

    func thumbnailRequestURL(_ key: String) -> String { thumbnailURL(for: key) }

    /// 让当前中心、屏幕可见和滑动方向即将进入视野的封面拥有不同下载优先级。
    func updatePriorities(center: Int, predictedCenter: Int, albums: [NeteaseAlbum]) {
        var values: [String: Int] = [:]
        func assign(_ index: Int, _ priority: Int) {
            guard albums.indices.contains(index) else { return }
            let key = albums[index].coverUrl
            values[key] = max(values[key, default: 0], priority)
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

    /// 网易云 CDN 支持 param=宽y高；独立下载 520px 预览，不再等待原图完整传输。
    private func thumbnailURL(for key: String) -> String {
        guard var components = URLComponents(string: key),
              let host = components.host?.lowercased(),
              host.hasSuffix("music.126.net") else { return key }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "param" }
        items.append(URLQueryItem(name: "param", value: "520y520"))
        components.queryItems = items
        return components.url?.absoluteString ?? key
    }

    /// 加载封面：磁盘命中时直接返回（不经过任何并发门），未命中时走网络下载。
    /// 合并 hasCoverData + coverData 为一次 IO，磁盘命中不占下载槽位。
    func loadThumbnail(_ key: String) async -> UIImage? {
        // 1. 先检查内存缓存
        if let image = cachedThumbnail(key) { return image }
        if let image = cached(key) { return image }

        let previewKey = thumbnailURL(for: key)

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
        guard let downloaded = await CoverDataPool.shared.data(for: previewKey) else { return nil }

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

    func load(_ key: String) async -> UIImage? {
        if let image = cached(key) { return image }
        guard let data = await CoverDataPool.shared.data(for: key) else { return nil }
        let image = await Self.decode(data: data, maxPixelSize: 0)
        if let image {
            fullStore.setObject(image, forKey: key as NSString,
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
        let allKeys = albums.map { thumbnailURL(for: $0.coverUrl) }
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
        guard !missingKeys.isEmpty else { return }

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
    }

    /// 独立的后台预加载请求可随预加载任务取消，不占用可见封面的共享下载池。
    private static func downloadPreloadData(for key: String) async -> Data? {
        guard let url = URL(string: key) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad,
                                 timeoutInterval: 25)
        request.httpShouldHandleCookies = true
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard !Task.isCancelled,
              let (data, response) = try? await URLSession.shared.data(for: request),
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

struct Cover: View {
    let key: String
    var placeholderTint: Color = .white.opacity(0.5)
    @State private var thumbnail: UIImage?
    @State private var image: UIImage?

    private var displayedImage: UIImage? { image ?? thumbnail }

    var body: some View {
        ZStack {
            Rectangle().fill(Color(white: 0.13).opacity(0.32))
            if let displayedImage {
                Image(uiImage: displayedImage)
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
        .task(id: key) {
            let cache = CoverCache.shared
            if let cached = cache.cached(key) {
                withAnimation(.easeOut(duration: 0.16)) {
                    image = cached
                    thumbnail = cached
                }
                return
            }
            if let cachedThumbnail = cache.cachedThumbnail(key) {
                withAnimation(.easeOut(duration: 0.12)) {
                    thumbnail = cachedThumbnail
                }
            }
            if let quick = await cache.loadThumbnail(key) {
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    thumbnail = quick
                }
            }
            guard !Task.isCancelled else { return }
            if let highResolution = await cache.load(key) {
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    image = highResolution
                }
            }
        }
    }
}

// MARK: - Coverflow 封面墙(每张封面 = 一首歌,albums 中的 id 为歌曲 id)

 // MARK: - 重力感应驱动

@MainActor
final class GravityCarouselMotion: ObservableObject {
    @Published private(set) var sampleIndex = 0
    private(set) var drive: CGFloat = 0

    private let manager = CMMotionManager()
    private var filteredValue: Double = 0

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            guard let self else { return }
            guard error == nil, let gravity = motion?.gravity else {
                self.stop()
                return
            }
            let orientation = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })?
                .interfaceOrientation

            // 横屏时设备纵轴对应屏幕左右轴；按界面旋转方向校正左右符号。
            let direction = orientation == .landscapeLeft ? 1.0 : -1.0
            let raw = gravity.y * direction
            filteredValue += (raw - filteredValue) * 0.28

            // 更早响应轻微倾斜，并扩大有效角度区间的速度输出。
            let deadZone = 0.035
            let magnitude = abs(filteredValue)
            let mapped = magnitude <= deadZone
                ? 0
                : min(1.0, (magnitude - deadZone) / 0.36) * (filteredValue >= 0 ? 1 : -1)
            drive = CGFloat(mapped)
            sampleIndex += 1
        }
    }

    func stop() {
        if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates() }
        filteredValue = 0
        drive = 0
    }

    deinit {
        manager.stopDeviceMotionUpdates()
    }
}


struct AlbumCarouselView: View {
    let albums: [NeteaseAlbum]
    var transitionStage: PlaybackTransitionStage = .idle
    /// 每次变化都表示"定位到当前播放歌曲"
    var locateTick: Int = 0
    var isImmersive: Bool = false
    var isGravityEnabled: Bool = false
    var onUserInteraction: () -> Void = {}
    @EnvironmentObject private var store: AppStore
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var pos:          CGFloat = 0
    @State private var center:       Int     = 0
    @State private var isDragging:   Bool    = false
    @State private var dragStartPos: CGFloat = 0
    @State private var bounce:       Bool    = false
    @State private var snapTask: Task<Void, Never>?
    @State private var gravityWatchTask: Task<Void, Never>?
    @State private var gravityResumeTask: Task<Void, Never>?
    @State private var gravityTemporarilySuspended = false
    @State private var gravityVelocity: CGFloat = 0
    @StateObject private var gravityMotion = GravityCarouselMotion()

    private let cardSize:     CGFloat = 240
    private let reflectH:     CGFloat = 108
    private let reflectGap:   CGFloat = 6
    private let spacing:      CGFloat = 96
    private let anglePerUnit: Double  = 43
    private let maxAngle:     Double  = 68
    private let ptPerUnit:    CGFloat = 68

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
                }
                .frame(width: geo.size.width, height: geo.size.height)
                // 沉浸布局由每张封面按可用高度自适应，不再整体放大并向上偏移。
                .animation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.55), value: isImmersive)
                .contentShape(Rectangle())
                .gesture(dragGesture)
            }
            .clipped()
            .onAppear {
                syncPos()
                SwipeFeedback.prepare()
                updateGravityAvailability()
                startGravityAvailabilityMonitor()
            }
            .onDisappear {
                snapTask?.cancel()
                gravityWatchTask?.cancel()
                gravityWatchTask = nil
                gravityResumeTask?.cancel()
                gravityResumeTask = nil
                gravityMotion.stop()
            }
            .onChange(of: isGravityEnabled) { _ in updateGravityAvailability() }
            .onChange(of: verticalSizeClass) { _ in updateGravityAvailability() }
            .onChange(of: gravityMotion.sampleIndex) { _ in applyGravityDrive(gravityMotion.drive) }
            .onChange(of: store.currentSong?.id) { newId in
                suspendGravityBriefly()
                guard let newId,
                      let idx = albums.firstIndex(where: { $0.id == newId }) else { return }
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

        ZStack(alignment: .top) {
            // 主封面
            Cover(key: albums[i].coverUrl)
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

            // 倒影
            Cover(key: albums[i].coverUrl)
                .frame(width: cardSize, height: cardSize)
                .scaleEffect(y: -1)
                .frame(height: reflectH, alignment: .top)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .saturation(max(0.78, saturation * 0.94))
                .brightness(-Double(dim) * 0.045)
                .contrast(1.06)
                .blur(radius: 0.10 + af * 0.18)
                .opacity(max(0.30, 0.50 - Double(af) * 0.10) * (reflectionVisible ? 1 : 0))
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
        .frame(width: cardSize, height: totalH)
        .rotation3DEffect(angle,
                          axis: (x: 0, y: 1, z: 0),
                          anchor: UnitPoint(x: 0.5, y: pivotY),
                          perspective: 0.72)
        .scaleEffect(scale * pop * immersiveScale)
        .offset(y: isImmersive ? vertical * 0.72 : vertical)
        .contentShape(Rectangle().size(CGSize(width: cardSize, height: cardSize)))
        .onTapGesture { handleTap(i: i) }
        .position(x: xPos, y: yPos)
        .opacity(isCenterCard || sideCardVisible ? 1 : 0)
        .animation(.easeOut(duration: af < 1.5 ? 0.34 : 0.40).delay(af < 1.5 ? 0 : 0.06), value: transitionStage)
        .zIndex(Double(100) - af * 10)
    }

    // MARK: 点击处理

    private func handleTap(i: Int) {
        suspendGravityBriefly()
        onUserInteraction()
        let frac = CGFloat(i) - pos
        let af   = abs(Double(frac))
        if af >= 0.5 { animateTo(i) }
        guard let song = store.songs.first(where: { $0.id == albums[i].id }) else { return }
        if af < 0.5, store.currentSong?.id == song.id {
            AudioPlayer.shared.toggle()
        } else {
            store.play(song)
        }
    }

    // MARK: 拖动手势

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { v in
                if !isDragging {
                    onUserInteraction()
                    isDragging   = true
                    snapTask?.cancel()
                    dragStartPos = pos
                    SwipeFeedback.prepare()
                    // 进入拖动：并发从 4 提到 8，丢弃后台预加载等待
                    Task { await CoverDataPool.shared.setDragging(true) }
                }
                let raw       = dragStartPos - v.translation.width / ptPerUnit
                let newPos    = max(0, min(CGFloat(albums.count - 1), raw))
                let predictedRaw = dragStartPos - v.predictedEndTranslation.width / ptPerUnit
                let predictedCenter = Int(max(0, min(CGFloat(albums.count - 1), predictedRaw)).rounded())
                let newCenter = Int(newPos.rounded())
                CoverCache.shared.updatePriorities(center: newCenter, predictedCenter: predictedCenter, albums: albums)
                if newCenter != center {
                    let direction = newCenter > center ? 1 : -1
                    center = newCenter
                    SwipeFeedback.tick()
                    prefetch(around: center, direction: direction)
                }
                pos = newPos
            }
            .onEnded { v in
                isDragging = false
                updateGravityAvailability()
                // 拖动结束：恢复 4 路并发
                Task { await CoverDataPool.shared.setDragging(false) }
                let projected = pos - v.velocity.width / (ptPerUnit * 3.2)
                let snapped = min(max(Int(projected.rounded()), 0), albums.count - 1)
                if snapped != center { SwipeFeedback.tick() }
                withAnimation(.interactiveSpring(response: 0.34, dampingFraction: 0.86, blendDuration: 0.12)) {
                    pos    = CGFloat(snapped)
                    center = snapped
                }
                prefetch(around: snapped)
                // 拖动结束后，以落点为中心更新预加载窗口
                CoverPreloadCoordinator.shared.updateCenter(snapped)
            }
    }

    // MARK: 重力控制

    private func suspendGravityBriefly() {
        // 暂停期间监测器不得重新启动传感器；否则 150ms 轮询会抢先打断手动操作。
        gravityTemporarilySuspended = true
        gravityVelocity = 0
        gravityMotion.stop()
        gravityResumeTask?.cancel()
        gravityResumeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            gravityTemporarilySuspended = false
            updateGravityAvailability()
        }
    }

    private var isLandscapeInterfaceActive: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains { scene in
                (scene.activationState == .foregroundActive ||
                 scene.activationState == .foregroundInactive) &&
                scene.interfaceOrientation.isLandscape
            }
    }

    /// 持续观察真实窗口方向，而不是依赖 SwiftUI 尺寸类别回调。
    /// 自动播放首次从竖屏切换横屏时，即使视图没有重建，也能及时启动传感器。
    private func startGravityAvailabilityMonitor() {
        gravityWatchTask?.cancel()
        gravityWatchTask = Task { @MainActor in
            while !Task.isCancelled {
                updateGravityAvailability()
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }

    private func updateGravityAvailability() {
        guard isGravityEnabled, isLandscapeInterfaceActive, !isDragging,
              !gravityTemporarilySuspended else {
            gravityMotion.stop()
            gravityVelocity = 0
            return
        }
        gravityMotion.start()
    }

    private func applyGravityDrive(_ value: CGFloat) {
        guard isGravityEnabled, isLandscapeInterfaceActive, !isDragging,
              !gravityTemporarilySuspended, albums.count > 1 else { return }

        if abs(value) < 0.001 {
            // 按手动快速滑动的结束逻辑估算惯性落点，再使用同一套弹性吸附动画。
            let projected = pos + gravityVelocity / 3.2
            let snapped = min(max(Int(projected.rounded()), 0), albums.count - 1)
            gravityVelocity = 0
            let previousCenter = center
            guard abs(pos - CGFloat(snapped)) > 0.001 || previousCenter != snapped else { return }
            if snapped != previousCenter { SwipeFeedback.tick() }
            withAnimation(.interactiveSpring(response: 0.34, dampingFraction: 0.86, blendDuration: 0.12)) {
                pos = CGFloat(snapped)
                center = snapped
            }
            prefetch(around: snapped, direction: snapped >= previousCenter ? 1 : -1)
            CoverPreloadCoordinator.shared.updateCenter(snapped)
            return
        }

        // 重力输入直接驱动与手指拖动相同的连续 pos，不改变封面布局、透视或倒影参数。
        // 30Hz 下的推进系数保留快速滑动速度，并用于估算松开时的惯性投射。
        let previous = pos
        let delta = value * 0.32
        let next = min(max(previous + delta, 0), CGFloat(albums.count - 1))
        guard abs(next - previous) > 0.0001 else { return }
        gravityVelocity = (next - previous) * 30.0

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            pos = next
            let nextCenter = Int(next.rounded())
            if nextCenter != center {
                let direction = nextCenter > center ? 1 : -1
                center = nextCenter
                SwipeFeedback.tick()
                prefetch(around: nextCenter, direction: direction)
            }
        }
    }

    // MARK: 辅助

    private func animateTo(_ idx: Int) {
        guard albums.indices.contains(idx) else { return }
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
        if let cur = store.currentSong,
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

    private func prefetch(around i: Int, direction: Int = 1) {
        guard albums.indices.contains(i) else { return }
        var ids: [Int] = []
        for idx in (i - 4)...(i + 4) where albums.indices.contains(idx) {
            ids.append(albums[idx].id)
        }
        AudioPlayer.shared.warmAddress(ids)
        CoverCache.shared.updatePriorities(
            center: i,
            predictedCenter: max(0, min(albums.count - 1, i + direction * 2)),
            albums: albums
        )
    }
}
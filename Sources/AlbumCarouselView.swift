import SwiftUI
import UIKit
import AudioToolbox
import ImageIO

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
        let continuation: CheckedContinuation<Void, Never>
    }

    private var inFlight: [String: Task<Data?, Never>] = [:]
    private var activeDownloads = 0
    private var waiters: [Waiter] = []
    private var priorities: [String: Int] = [:]
    private var nextOrder = 0
    /// 静止时 4 路，滑动时 8 路
    private var isDragging = false
    private var maximumConcurrentDownloads: Int { isDragging ? 8 : 4 }

    func setPriorities(_ values: [String: Int]) {
        priorities = values
    }

    /// 滑动开始时调用 setDragging(true) 提升并发；手势结束时调用 setDragging(false) 恢复。
    func setDragging(_ dragging: Bool) {
        isDragging = dragging
    }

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
        await withCheckedContinuation { continuation in
            nextOrder += 1
            waiters.append(Waiter(key: key, order: nextOrder, continuation: continuation))
        }
    }

    private func releaseDownloadSlot() {
        // 滑动时把低优先级等待任务（预加载）直接丢弃，给可见封面让路
        if isDragging {
            let stale = waiters.filter { priorities[$0.key, default: 0] < 200 }
            waiters.removeAll { priorities[$0.key, default: 0] < 200 }
            for w in stale { w.continuation.resume() }
        }

        guard !waiters.isEmpty else {
            activeDownloads = max(0, activeDownloads - 1)
            return
        }
        waiters.sort {
            let left  = priorities[$0.key, default: 0]
            let right = priorities[$1.key, default: 0]
            return left == right ? $0.order < $1.order : left > right
        }
        waiters.removeFirst().continuation.resume()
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
    private var lastPreloadCenter = -1
    private var progressHandler: (@MainActor @Sendable (Int, Int) -> Void)?

    func configure(
        albums: [NeteaseAlbum],
        onProgress: @escaping @MainActor @Sendable (Int, Int) -> Void
    ) {
        self.albums = albums
        self.progressHandler = onProgress
        lastPreloadCenter = -1
        restartIfIdle()
    }

    func setPlaybackBusy(_ busy: Bool) {
        playbackBusy = busy
        if busy {
            generation += 1
            preloadTask?.cancel()
            preloadTask = nil
        } else {
            restartIfIdle()
        }
    }

    /// 滑动到新位置时调用；中心距上次预加载窗口中心超过阈值时重启预加载。
    func updateCenter(_ center: Int) {
        guard abs(center - lastPreloadCenter) > 10 else { return }
        restartPreload(center: center)
    }

    private func restartIfIdle() {
        guard !playbackBusy, !albums.isEmpty else { return }
        let center = lastPreloadCenter < 0 ? 0 : lastPreloadCenter
        restartPreload(center: center)
    }

    private func restartPreload(center: Int) {
        guard !playbackBusy, !albums.isEmpty else { return }
        generation += 1
        let taskGeneration = generation
        let currentAlbums = albums
        let handler = progressHandler
        lastPreloadCenter = center
        preloadTask?.cancel()
        preloadTask = Task(priority: .utility) { [center] in
            await CoverCache.shared.preloadWindow(currentAlbums, center: center, radius: 50) { completed, total in
                handler?(completed, total)
            }
            guard !Task.isCancelled, self.generation == taskGeneration else { return }
            self.preloadTask = nil
        }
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

    func loadThumbnail(_ key: String) async -> UIImage? {
        if let image = cachedThumbnail(key) { return image }
        if let image = cached(key) { return image }
        let previewKey = thumbnailURL(for: key)
        let data: Data
        if let diskData = await PersistentLibraryCache.coverData(for: previewKey) {
            data = diskData
        } else {
            guard let downloaded = await CoverDataPool.shared.data(for: previewKey) else { return nil }
            data = downloaded
            await PersistentLibraryCache.saveCoverData(downloaded, for: previewKey)
        }
        let image = await Self.decode(data: data, maxPixelSize: 520)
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

    /// 低优先级预加载以 center 为中心 ±radius 范围内缺失的封面，2 路后台并发。
    /// 窗口外的歌曲不预加载，避免排满等待队列影响可见封面。
    func preloadWindow(
        _ albums: [NeteaseAlbum],
        center: Int,
        radius: Int,
        onProgress: @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async {
        let lo = max(0, center - radius)
        let hi = min(albums.count - 1, center + radius)
        guard lo <= hi else { return }

        // 窗口内按距中心近到远排列，优先加载最可能滑到的封面
        let windowAlbums = Array(lo...hi).sorted { abs($0 - center) < abs($1 - center) }
            .map { albums[$0] }

        var seen = Set<String>()
        let allKeys = windowAlbums.map { thumbnailURL(for: $0.coverUrl) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }

        var missingKeys: [String] = []
        for key in allKeys {
            if !(await PersistentLibraryCache.hasCoverData(for: key)) {
                missingKeys.append(key)
            }
        }
        guard !Task.isCancelled else { return }
        await onProgress(0, missingKeys.count)
        guard !missingKeys.isEmpty else { return }

        var index = 0
        while index < missingKeys.count {
            guard !Task.isCancelled else { return }
            let end = min(index + 2, missingKeys.count)
            let batch = Array(missingKeys[index..<end])
            index = end
            await withTaskGroup(of: Void.self) { group in
                for key in batch {
                    group.addTask {
                        guard !Task.isCancelled,
                              !(await PersistentLibraryCache.hasCoverData(for: key)),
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

    // 不在滑动过程中主动创建后台封面下载任务。
    // 所有封面请求由当前渲染范围内的 Cover 按可见优先顺序发起，
    // 避免远距离预取占满 FIFO 等待队列，使屏幕上的封面反而排队。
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
                // 低对比柔和占位，避免深灰底上突兀的大音符。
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

struct AlbumCarouselView: View {
    let albums: [NeteaseAlbum]
    var transitionStage: PlaybackTransitionStage = .idle
    /// 每次变化都表示"定位到当前播放歌曲"
    var locateTick: Int = 0
    @EnvironmentObject private var store: AppStore
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var pos:          CGFloat = 0
    @State private var center:       Int     = 0
    @State private var isDragging:   Bool    = false
    @State private var dragStartPos: CGFloat = 0
    @State private var bounce:       Bool    = false
    @State private var snapTask: Task<Void, Never>?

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

                    // 左右边缘柔和渐隐：只覆盖视图边缘，不影响拖动与点击。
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
                // 方向变化由 UIKit 原生旋转过渡协调；这里不叠加独立的尺寸动画，避免布局追赶和迟滞。
                .contentShape(Rectangle())
                .gesture(dragGesture)   // 改为 .gesture，让子视图 onTapGesture 优先
            }
            .clipped()
            .onAppear {
                syncPos()
                SwipeFeedback.prepare()
            }
            .onDisappear { snapTask?.cancel() }
            .onChange(of: store.currentSong?.id) { newId in
                guard let newId,
                      let idx = albums.firstIndex(where: { $0.id == newId }),
                      idx != center else { return }
                animateTo(idx)
            }
            .onChange(of: locateTick) { _ in locateCurrent() }
        }
    }

    /// 维持原有 ±5 张渲染范围，但按距中心由近到远创建视图。
    /// Cover 的异步加载因此先启动当前封面，再启动相邻封面。
    private var visibleIndices: [Int] {
        let lo = max(0, center - 5)
        let hi = min(albums.count - 1, center + 5)
        guard lo <= hi else { return [] }
        return Array(lo...hi).sorted {
            let leftDistance  = abs($0 - center)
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
        let xPos     = geo.size.width  / 2 + frac * spacing
        let totalH   = cardSize + reflectGap + reflectH
        let yPos     = geo.size.height / 2 - totalH * 0.08
        let scale    = CGFloat(max(0.68, 1.0 - af * 0.13))
        let depth    = CGFloat(min(1.0, af))
        let vertical = depth * 9
        // 距中心越远，封面越暗、越低饱和；中心封面保持原始色彩与亮度。
        let dim      = CGFloat(min(0.68, af * 0.24))
        let saturation = CGFloat(max(0.48, 1.0 - af * 0.12))
        let isNear   = af < 0.5
        let pop      = (isNear && bounce) ? CGFloat(1.07) : CGFloat(1.0)
        let isCenterCard = af < 0.5
        let isPortraitLayout = verticalSizeClass != .compact
        // 竖屏始终显示完整 Coverflow；关闭自动横屏时即使过渡阶段仍停留在 center，也不能只剩中心封面。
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
                    // 轻微纵向渐变压暗，避免两侧封面颜色过于跳脱。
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
                    // 仅保留克制的中心边缘光，不形成生硬亮边框。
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
                // 增强倒影质感：中心清晰明亮，两侧仅适度收敛，不削弱整体存在感。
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
        .scaleEffect(scale * pop)
        .offset(y: vertical)
        // contentShape 和 onTapGesture 必须在 position 之前，保证坐标系正确
        .contentShape(Rectangle().size(CGSize(width: cardSize, height: cardSize)))
        .onTapGesture { handleTap(i: i) }
        .position(x: xPos, y: yPos)
        .opacity(isCenterCard || sideCardVisible ? 1 : 0)
        .animation(.easeOut(duration: af < 1.5 ? 0.34 : 0.40).delay(af < 1.5 ? 0 : 0.06), value: transitionStage)
        .zIndex(Double(100) - af * 10)
    }

    // MARK: 点击处理

    private func handleTap(i: Int) {
        let frac = CGFloat(i) - pos
        let af   = abs(Double(frac))
        if af >= 0.5 { animateTo(i) }
        guard let song = store.songs.first(where: { $0.id == albums[i].id }) else { return }
        // 点击的是正在播放的歌曲封面:暂停/继续;否则播放该歌曲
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
                    isDragging   = true
                    snapTask?.cancel()
                    dragStartPos = pos
                    SwipeFeedback.prepare()
                    // 滑动开始：提升下载并发至 8 路，丢弃低优先级等待任务
                    Task { await CoverDataPool.shared.setDragging(true) }
                }
                let raw          = dragStartPos - v.translation.width / ptPerUnit
                let newPos       = max(0, min(CGFloat(albums.count - 1), raw))
                let predictedRaw = dragStartPos - v.predictedEndTranslation.width / ptPerUnit
                let predictedCenter = Int(max(0, min(CGFloat(albums.count - 1), predictedRaw)).rounded())
                let newCenter    = Int(newPos.rounded())
                CoverCache.shared.updatePriorities(center: newCenter, predictedCenter: predictedCenter, albums: albums)
                if newCenter != center {
                    let direction = newCenter > center ? 1 : -1
                    center = newCenter
                    SwipeFeedback.tick()   // 每滑过一张:触感 + 音效
                    prefetch(around: center, direction: direction)
                    CoverPreloadCoordinator.shared.updateCenter(newCenter)
                }
                pos = newPos
            }
            .onEnded { v in
                isDragging = false
                // 手势结束：恢复 4 路并发
                Task { await CoverDataPool.shared.setDragging(false) }
                let projected = pos - v.velocity.width / (ptPerUnit * 3.2)
                let snapped = min(max(Int(projected.rounded()), 0), albums.count - 1)
                if snapped != center { SwipeFeedback.tick() }
                withAnimation(.interactiveSpring(response: 0.34, dampingFraction: 0.86, blendDuration: 0.12)) {
                    pos    = CGFloat(snapped)
                    center = snapped
                }
                prefetch(around: snapped)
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

    /// 封面不再在这里启动后台预取；由可见 Cover 按距中心顺序自行加载。
    /// 这里只预热中心附近歌曲的播放地址，避免封面请求队列被滑动预取污染。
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

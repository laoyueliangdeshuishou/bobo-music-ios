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
    private var inFlight: [String: Task<Data?, Never>] = [:]
    private var activeDownloads = 0
    private var downloadWaiters: [CheckedContinuation<Void, Never>] = []
    private let maximumConcurrentDownloads = 4

    func data(for key: String) async -> Data? {
        if let task = inFlight[key] { return await task.value }
        guard let url = URL(string: key) else { return nil }
        let task = Task.detached(priority: .utility) {
            await CoverDataPool.shared.download(url)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    /// 全局限制网络并发，避免快速滑动时为每张封面同时创建大量连接。
    private func acquireDownloadSlot() async {
        if activeDownloads < maximumConcurrentDownloads {
            activeDownloads += 1
            return
        }
        await withCheckedContinuation { continuation in
            downloadWaiters.append(continuation)
        }
    }

    private func releaseDownloadSlot() {
        if downloadWaiters.isEmpty {
            activeDownloads = max(0, activeDownloads - 1)
        } else {
            downloadWaiters.removeFirst().resume()
        }
    }

    private func download(_ url: URL) async -> Data? {
        await acquireDownloadSlot()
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

final class CoverCache {
    static let shared = CoverCache()

    private let fullStore = NSCache<NSString, UIImage>()
    private let thumbnailStore = NSCache<NSString, UIImage>()
    private var farTask: Task<Void, Never>?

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

    func thumbnailRequestURL(_ key: String) -> String { thumbnailURL(for: key) }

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
        guard let data = await CoverDataPool.shared.data(for: previewKey) else { return nil }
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

    /// 预取阶段只请求 CDN 独立低清图；原图只由当前可见 Cover 在预览出现后升级。
    func warm(_ keys: [String]) {
        for key in Set(keys) where cached(key) == nil && cachedThumbnail(key) == nil {
            Task(priority: .utility) {
                _ = await loadThumbnail(key)
            }
        }
    }

    /// 远处只预取原始数据到 URLCache，限流且使用低优先级。
    /// 取消旧预取只停止队列，不清理内存或磁盘中已完成的缓存。
    @MainActor
    func warmFar(_ keys: [String]) {
        farTask?.cancel()
        var seen = Set<String>()
        let uniqueKeys = keys.filter { seen.insert($0).inserted }
        farTask = Task.detached(priority: .utility) {
            // 远距离预取只取低清版本，并在每项之间检查取消，避免挤占可视封面的原图请求。
            for key in uniqueKeys {
                guard !Task.isCancelled else { break }
                let previewURL = await CoverCache.shared.thumbnailRequestURL(key)
                _ = await CoverDataPool.shared.data(for: previewURL)
            }
        }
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
    /// 每次变化都表示“定位到当前播放歌曲”
    var locateTick: Int = 0
    @EnvironmentObject private var store: AppStore

    @State private var pos:          CGFloat = 0
    @State private var center:       Int     = 0
    @State private var isDragging:   Bool    = false
    @State private var dragStartPos: CGFloat = 0
    @State private var bounce:       Bool    = false
    @State private var snapTask: Task<Void, Never>?

    private let cardSize:     CGFloat = 240
    private let reflectH:     CGFloat = 108
    private let reflectGap:   CGFloat = 6
    private let spacing:      CGFloat = 88
    private let anglePerUnit: Double  = 54
    private let maxAngle:     Double  = 66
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
                    ForEach(visibleRange, id: \.self) { i in
                        cardView(i: i, geo: geo)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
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

    private var visibleRange: ClosedRange<Int> {
        let lo = max(0, center - 5)
        let hi = min(albums.count - 1, center + 5)
        return lo...max(lo, hi)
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
        let scale    = CGFloat(max(0.76, 1.0 - af * 0.1))
        let dim      = CGFloat(min(0.6, af * 0.3))
        let isNear   = af < 0.5
        let pop      = (isNear && bounce) ? CGFloat(1.07) : CGFloat(1.0)

        ZStack(alignment: .top) {
            // 主封面
            Cover(key: albums[i].coverUrl)
                .frame(width: cardSize, height: cardSize)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black.opacity(dim))
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(isNear ? 0.55 : 0.2),
                        radius: isNear ? 20 : 8,
                        y:      isNear ?  8 : 3)

            // 倒影
            Cover(key: albums[i].coverUrl)
                .frame(width: cardSize, height: cardSize)
                .scaleEffect(y: -1)
                .frame(height: reflectH, alignment: .top)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .opacity(0.38)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.0),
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
                          perspective: 0.001)
        .scaleEffect(scale * pop)
        // contentShape 和 onTapGesture 必须在 position 之前，保证坐标系正确
        .contentShape(Rectangle().size(CGSize(width: cardSize, height: cardSize)))
        .onTapGesture { handleTap(i: i) }
        .position(x: xPos, y: yPos)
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
                }
                let raw       = dragStartPos - v.translation.width / ptPerUnit
                let newPos    = max(0, min(CGFloat(albums.count - 1), raw))
                let newCenter = Int(newPos.rounded())
                if newCenter != center {
                    let direction = newCenter > center ? 1 : -1
                    center = newCenter
                    SwipeFeedback.tick()   // 每滑过一张:触感 + 音效
                    prefetch(around: center, direction: direction)
                }
                pos = newPos
            }
            .onEnded { v in
                isDragging = false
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
    }

    /// 分层预取:
    /// - 近处 ±5:解码进内存,滑到即显示
    /// - 远处 ±150:后台限流拉进磁盘缓存,按离中心由近到远排序
    /// - 播放地址:中心 ±4 首歌曲
    private func prefetch(around i: Int, direction: Int = 1) {
        guard albums.indices.contains(i) else { return }
        let lo = max(0, i - 5)
        let hi = min(albums.count - 1, i + 5)
        var nearKeys = (lo...hi).map { albums[$0].coverUrl }

        // 沿当前滑动方向扩展高优先级预取，反方向保留较小缓冲区便于快速回滑。
        let forward = direction >= 0 ? 1 : -1
        for distance in 6...16 {
            let next = i + distance * forward
            if albums.indices.contains(next) { nearKeys.append(albums[next].coverUrl) }
        }
        for distance in 6...8 {
            let previous = i - distance * forward
            if albums.indices.contains(previous) { nearKeys.append(albums[previous].coverUrl) }
        }
        CoverCache.shared.warm(nearKeys)

        var far: [String] = []
        for distance in 17...100 {
            let next = i + distance * forward
            if albums.indices.contains(next) { far.append(albums[next].coverUrl) }
        }
        if !far.isEmpty { CoverCache.shared.warmFar(far) }

        var ids: [Int] = []
        for idx in (i - 4)...(i + 4) where albums.indices.contains(idx) {
            ids.append(albums[idx].id)
        }
        AudioPlayer.shared.warmAddress(ids)
    }
}

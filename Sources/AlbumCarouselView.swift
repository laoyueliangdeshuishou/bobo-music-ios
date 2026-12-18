import SwiftUI
import UIKit
import AudioToolbox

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

// MARK: - 封面缓存

final class CoverCache {
    static let shared = CoverCache()
    private let store = NSCache<NSString, UIImage>()
    private var farTask: Task<Void, Never>?

    private init() {
        store.totalCostLimit = 160 * 1024 * 1024
        URLCache.shared.memoryCapacity = 64 * 1024 * 1024
        URLCache.shared.diskCapacity = 600 * 1024 * 1024
    }
    func cached(_ key: String) -> UIImage? { store.object(forKey: key as NSString) }
    func load(_ key: String) async -> UIImage? {
        if let img = cached(key) { return img }
        guard let url = URL(string: key) else { return nil }
        let req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let img = UIImage(data: data) else { return nil }
        store.setObject(img, forKey: key as NSString, cost: data.count)
        return img
    }
    /// 近处:直接解码进内存缓存
    func warm(_ keys: [String]) {
        for k in keys where cached(k) == nil {
            Task { _ = await load(k) }
        }
    }
    /// 远处:只把数据拉进磁盘缓存(不解码、不占内存),限流 4 路并发。
    /// keys 需按优先级(离当前位置由近到远)排序;新的调用会取消上一次未完成的预取。
    @MainActor
    func warmFar(_ keys: [String]) {
        farTask?.cancel()
        farTask = Task.detached(priority: .utility) {
            var index = 0
            while index < keys.count, !Task.isCancelled {
                let batch = keys[index..<min(index + 4, keys.count)]
                index += 4
                await withTaskGroup(of: Void.self) { group in
                    for k in batch {
                        group.addTask {
                            guard let url = URL(string: k) else { return }
                            let req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
                            _ = try? await URLSession.shared.data(for: req)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 封面组件

struct Cover: View {
    let key: String
    var placeholderTint: Color = .white.opacity(0.5)
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Rectangle().fill(Color(white: 0.13))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 40, weight: .light))
                    .foregroundColor(placeholderTint)
            }
        }
        .task(id: key) { image = await CoverCache.shared.load(key) }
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
                    center = newCenter
                    SwipeFeedback.tick()   // 每滑过一张:触感 + 音效
                    prefetch(around: center)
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
    private func prefetch(around i: Int) {
        guard albums.indices.contains(i) else { return }
        let lo = max(0, i - 5)
        let hi = min(albums.count - 1, i + 5)
        CoverCache.shared.warm((lo...hi).map { albums[$0].coverUrl })

        var far: [String] = []
        for d in 6...150 {
            if i + d < albums.count { far.append(albums[i + d].coverUrl) }
            if i - d >= 0 { far.append(albums[i - d].coverUrl) }
        }
        if !far.isEmpty { CoverCache.shared.warmFar(far) }

        var ids: [Int] = []
        for idx in (i - 4)...(i + 4) where albums.indices.contains(idx) {
            ids.append(albums[idx].id)
        }
        AudioPlayer.shared.warmAddress(ids)
    }
}

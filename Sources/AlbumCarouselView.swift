import SwiftUI
import UIKit

// MARK: - 封面缓存

final class CoverCache {
    static let shared = CoverCache()
    private let store = NSCache<NSString, UIImage>()
    private init() {
        store.totalCostLimit = 160 * 1024 * 1024
        URLCache.shared.memoryCapacity = 64 * 1024 * 1024
        URLCache.shared.diskCapacity   = 256 * 1024 * 1024
    }
    func get(_ key: String) -> UIImage? { store.object(forKey: key as NSString) }
    func set(_ img: UIImage, for key: String) {
        store.setObject(img, forKey: key as NSString, cost: img.pngData()?.count ?? 0)
    }
}

// MARK: - 异步封面图

struct CoverImage: View {
    let url: String
    @State private var image: UIImage? = nil

    var body: some View {
        Group {
            if let img = image {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Rectangle()
                    .fill(Color.white.opacity(0.07))
                    .overlay(ProgressView().tint(.white.opacity(0.4)))
            }
        }
        .task(id: url) { await load() }
    }

    private func load() async {
        if let cached = CoverCache.shared.get(url) { image = cached; return }
        guard let u = URL(string: url),
              let (data, _) = try? await URLSession.shared.data(from: u),
              let img = UIImage(data: data) else { return }
        CoverCache.shared.set(img, for: url)
        image = img
    }
}

// MARK: - 3D Coverflow 轮播

struct AlbumCarouselView: View {
    @EnvironmentObject var store: AppStore
    @GestureState private var dragOffset: CGFloat = 0

    private let cardW: CGFloat = 260
    private let cardH: CGFloat = 400
    // 相邻卡片中心间距（小于卡宽产生叠压扇形感）
    private let xStep: CGFloat = 92
    // 每步 Y 轴旋转角度
    private let anglePerStep: Double = 50

    var body: some View {
        let idx    = store.currentAlbumIndex
        let albums = store.albums

        ZStack {
            ForEach(Array(albums.enumerated()), id: \.element.id) { i, album in
                // rawOffset: 连续值，0 = 居中，+n = 右侧第 n 张，-n = 左侧第 n 张
                // dragOffset > 0 (向右滑) → 所有卡片向右移，左侧卡片趋近中心
                let raw    = CGFloat(i - idx) + dragOffset / xStep
                let absRaw = abs(raw)

                CoverImage(url: album.coverUrl)
                    .frame(width: cardW, height: cardH)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    // 越远越小
                    .scaleEffect(max(0.60, 1.0 - absRaw * 0.06))
                    // 3D Y 轴旋转：右侧卡正转，左侧卡反转
                    .rotation3DEffect(
                        .degrees(raw * anglePerStep),
                        axis: (x: 0, y: 1, z: 0),
                        perspective: 0.38
                    )
                    // 水平平移（旋转后 SwiftUI 坐标系中的偏移）
                    .offset(x: raw * xStep)
                    // 越远越透明
                    .opacity(absRaw < 4.5 ? max(0, 1.0 - absRaw * 0.28) : 0)
                    // 中心卡在最上层，使用整数位置决定 z 层避免拖动时闪烁
                    .zIndex(Double(-abs(i - idx)))
                    // 超出 3.5 格的卡片不响应点击
                    .allowsHitTesting(absRaw < 3.5)
                    .onTapGesture {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.80)) {
                            store.currentAlbumIndex = i
                        }
                        // 单击即播，index 在 withAnimation 中已同步更新
                        store.playCurrentAlbum()
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 8)
                .updating($dragOffset) { v, state, _ in
                    state = v.translation.width
                }
                .onEnded { v in
                    let predicted = v.predictedEndTranslation.width
                    let next: Int
                    if predicted < -60, idx < albums.count - 1 {
                        next = idx + 1
                    } else if predicted > 60, idx > 0 {
                        next = idx - 1
                    } else {
                        next = idx
                    }
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.80)) {
                        store.currentAlbumIndex = next
                    }
                    if next != idx { store.preloadCurrentAlbum() }
                }
        )
        .onAppear { store.preloadCurrentAlbum() }
        .onChange(of: store.currentAlbumIndex) { _ in
            store.preloadCurrentAlbum()
            store.warmUpNeighbors()
        }
    }
}

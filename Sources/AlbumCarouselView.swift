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
                Rectangle().fill(Color.white.opacity(0.08))
                    .overlay(ProgressView().tint(.white))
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

// MARK: - 专辑卡片

struct AlbumCard: View {
    let album: AlbumGroup
    let isCenter: Bool

    private let W: CGFloat = 160
    private let H: CGFloat = 220
    private let spineW: CGFloat = 28

    var body: some View {
        if isCenter {
            frontFace
        } else {
            spineFace
        }
    }

    // 正面（居中专辑）
    private var frontFace: some View {
        ZStack(alignment: .bottom) {
            CoverImage(url: album.coverUrl)
                .frame(width: W, height: W)
                .clipped()
            // 底部信息条
            VStack(spacing: 2) {
                Text(album.albumName)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Text(album.artistName)
                    .font(.system(size: 10))
                    .opacity(0.7)
                    .lineLimit(1)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(width: W)
            .background(.ultraThinMaterial.opacity(0.85))
        }
        .frame(width: W, height: W)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .shadow(color: .black.opacity(0.5), radius: 12, y: 6)
    }

    // 书脊面（非居中专辑）
    private var spineFace: some View {
        ZStack {
            CoverImage(url: album.coverUrl)
                .frame(width: spineW, height: H)
                .clipped()
            // 半透明遮罩
            LinearGradient(
                colors: [.black.opacity(0.35), .clear, .black.opacity(0.2)],
                startPoint: .leading, endPoint: .trailing
            )
            // 竖排文字
            VStack(spacing: 0) {
                Spacer()
                Text(album.albumName)
                    .font(.system(size: 8, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
                    .lineLimit(1)
                    .rotationEffect(.degrees(-90))
                    .frame(width: H - 20)
                    .fixedSize()
                Spacer()
            }
        }
        .frame(width: spineW, height: H)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .shadow(color: .black.opacity(0.4), radius: 4, x: 2)
    }
}

// MARK: - 轮播主视图

struct AlbumCarouselView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        GeometryReader { geo in
            let albums = store.albums
            let idx    = store.currentAlbumIndex

            HStack(alignment: .center, spacing: 0) {
                ForEach(Array(albums.enumerated()), id: \.element.id) { i, album in
                    AlbumCard(album: album, isCenter: i == idx)
                        .onTapGesture {
                            if i == idx {
                                // 再次点击居中专辑 → 播放
                                store.playCurrentAlbum()
                            } else {
                                // 点击书脊 → 切换居中
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                                    store.currentAlbumIndex = i
                                }
                                store.preloadCurrentAlbum()
                            }
                        }
                        .animation(.spring(response: 0.35, dampingFraction: 0.75), value: idx)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
        }
        .frame(height: 240)
        .onAppear { store.preloadCurrentAlbum() }
        .onChange(of: store.currentAlbumIndex) { _ in
            store.preloadCurrentAlbum()
            store.warmUpNeighbors()
        }
    }
}

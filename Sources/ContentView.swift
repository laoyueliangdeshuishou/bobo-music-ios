import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @State private var showLogin = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if store.isLoggedIn {
                // 封面墙铺满全屏（安全区内）
                AlbumCarouselView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // 右上角账户按钮（半透明叠加）
                VStack {
                    HStack {
                        Spacer()
                        Button { showLogin = true } label: {
                            Image(systemName: "person.crop.circle")
                                .font(.system(size: 22))
                                .foregroundColor(.white.opacity(0.55))
                        }
                        .padding(.trailing, 24)
                    }
                    .padding(.top, 8)
                    Spacer()
                }

                // 底部悬浮播放胶囊
                VStack {
                    Spacer()
                    NowPlayingBar()
                        .padding(.bottom, 20)
                }

            } else {
                // 未登录提示
                VStack(spacing: 20) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 60))
                        .foregroundColor(.white.opacity(0.2))
                    Text("BOBO MUSIC")
                        .font(.system(size: 24, weight: .heavy, design: .rounded))
                        .foregroundColor(.white.opacity(0.5))
                    Button("登录网易云") { showLogin = true }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 36)
                        .padding(.vertical, 14)
                        .background(Color.white)
                        .clipShape(Capsule())
                }
            }
        }
        .sheet(isPresented: $showLogin) {
            LoginView()
                .environmentObject(store)
                .onDisappear {
                    if store.isLoggedIn {
                        Task { await store.loadSongs() }
                    }
                }
        }
        .task {
            if store.isLoggedIn {
                await store.loadSongs()
            }
        }
    }
}

// MARK: - 悬浮播放胶囊（对齐效果图）

struct NowPlayingBar: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var player = AudioPlayer.shared

    var body: some View {
        if let song = store.currentSong {
            HStack(spacing: 12) {
                // 专辑缩略图
                CoverImage(url: song.albumCoverUrl)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                // 歌名 · 艺人
                Text("\(song.name) · \(song.artist)")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                // 暂停 / 播放
                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 32)
                }

                // 下一首
                Button { store.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 32)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                Capsule()
                    .fill(Color(white: 0.14))
            )
            .padding(.horizontal, 24)
        }
    }
}

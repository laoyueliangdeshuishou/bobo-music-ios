import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @State private var showLogin = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("BOBO MUSIC")
                    .font(.system(size: 18, weight: .heavy, design: .rounded))
                    .foregroundColor(.white)
                Spacer()
                Button {
                    showLogin = true
                } label: {
                    Image(systemName: store.isLoggedIn ? "person.crop.circle.fill" : "person.crop.circle")
                        .font(.system(size: 22))
                        .foregroundColor(.white)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 8)

            if store.isLoggedIn {
                AlbumCarouselView()
                    .padding(.vertical, 12)
                NowPlayingBar()
            } else {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 48))
                        .foregroundColor(.white.opacity(0.3))
                    Text("登录网易云音乐，开始听歌")
                        .foregroundColor(.white.opacity(0.5))
                    Button("登录") { showLogin = true }
                        .buttonStyle(.borderedProminent)
                        .tint(.white.opacity(0.2))
                }
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.08, green: 0.06, blue: 0.1).ignoresSafeArea())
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

// MARK: - 播放状态栏

struct NowPlayingBar: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var player = AudioPlayer.shared

    var body: some View {
        if let song = store.currentSong {
            HStack(spacing: 12) {
                CoverImage(url: song.albumCoverUrl)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 2) {
                    Text(song.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text(song.artist)
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.6))
                        .lineLimit(1)
                }
                Spacer()

                Button { store.previous() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.white)
                }

                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 24))
                        .foregroundColor(.white)
                }

                Button { store.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.white)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
            .padding(.horizontal, 14)
        }
    }
}

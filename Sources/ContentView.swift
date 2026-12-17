import SwiftUI

struct GlassBarBackground: View {
    var radius: CGFloat = 18
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Color.clear
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.stroke(Color.white.opacity(0.18), lineWidth: 0.5))
    }
}

struct NowPlayingBar: View {
    let song: NeteaseSong
    var onLocate: () -> Void = {}
    @EnvironmentObject var store: AppStore
    @ObservedObject var player = AudioPlayer.shared
    private var total: Double { max(player.duration, 0.01) }
    var body: some View {
        HStack(spacing: 7) {
            Button { onLocate() } label: {
                Cover(key: song.albumCoverUrl)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }.buttonStyle(.plain)
            VStack(spacing: 1) {
                Text(song.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, alignment: .center)
                Slider(value: Binding(get: { min(max(player.currentTime, 0), total) }, set: { player.seek(to: $0) }), in: 0...total)
                    .tint(.white)
                    .controlSize(.small)
                    .frame(maxWidth: 150, height: 12)
                    .disabled(player.duration <= 0)
                HStack(spacing: 24) {
                    Button { store.playPrevious() } label: { Image(systemName: "backward.fill") }
                    Button { player.toggle() } label: { Image(systemName: player.isPlaying ? "pause.fill" : "play.fill") }
                    Button { store.playNext() } label: { Image(systemName: "forward.fill") }
                }
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .frame(maxWidth: 300)
        .background { GlassBarBackground() }
    }
}

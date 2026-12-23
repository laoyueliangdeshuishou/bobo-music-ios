import SwiftUI

// MARK: - 歌词数据

struct LyricLine: Identifiable, Equatable {
    let time: Double
    let text: String
    var id: Double { time }
}

enum LyricsState: Equatable {
    case loading
    case synced([LyricLine])
    case plain(String)
    case none
}

/// 歌词来源：网易云第一来源（用已有登录态与歌曲 ID），
/// 查不到/无歌词/请求失败时再查 LRCLIB 兜底。失败不影响播放。
@MainActor
final class LyricsService {
    static let shared = LyricsService()
    private var cache: [Int: LyricsState] = [:]

    func lyrics(for song: NeteaseSong) async -> LyricsState {
        if let hit = cache[song.id] { return hit }
        var state = await neteaseLyrics(id: song.id)
        if state == .none {
            state = await lrclibLyrics(for: song)
        }
        // 只缓存查到的结果；查不到不缓存，下次打开可重试。
        if state != .none { cache[song.id] = state }
        return state
    }

    // MARK: 网易云

    private func neteaseLyrics(id: Int) async -> LyricsState {
        guard let res = try? await NeteaseAPI.shared.post(
            path: "/song/lyric",
            body: ["id": id, "lv": -1, "kv": -1, "tv": -1],
            timeout: 10) else { return .none }
        if (res["nolyric"] as? Bool) == true { return .none }
        let lrc = (res["lrc"] as? [String: Any])?["lyric"] as? String ?? ""
        let lines = Self.parseLRC(lrc)
        if !lines.isEmpty { return .synced(lines) }
        // 无时间轴时退回纯文本（去掉时间标签后的非空行）。
        let plain = lrc.split(separator: "\n")
            .map { Self.stripTags(String($0)) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return plain.isEmpty ? .none : .plain(plain)
    }

    // MARK: LRCLIB 兜底

    private struct LRCLIBTrack: Decodable {
        let syncedLyrics: String?
        let plainLyrics: String?
        let instrumental: Bool?
    }

    private func lrclibLyrics(for song: NeteaseSong) async -> LyricsState {
        var comps = URLComponents(string: "https://lrclib.net/api/get")!
        comps.queryItems = [
            URLQueryItem(name: "track_name", value: song.name),
            URLQueryItem(name: "artist_name", value: song.artist),
            URLQueryItem(name: "album_name", value: song.albumName),
        ]
        if let d = song.durationSeconds, d > 0 {
            comps.queryItems?.append(
                URLQueryItem(name: "duration", value: String(Int(d.rounded()))))
        }
        if let track = await fetchLRCLIB(comps.url), let state = state(from: track) {
            return state
        }
        // 精确匹配查不到时搜索，优先带同步歌词的一条。
        var search = URLComponents(string: "https://lrclib.net/api/search")!
        search.queryItems = [
            URLQueryItem(name: "track_name", value: song.name),
            URLQueryItem(name: "artist_name", value: song.artist),
        ]
        guard let url = search.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let list = try? JSONDecoder().decode([LRCLIBTrack].self, from: data)
        else { return .none }
        let picked = list.first { !($0.syncedLyrics ?? "").isEmpty } ?? list.first
        guard let picked, let state = state(from: picked) else { return .none }
        return state
    }

    private func fetchLRCLIB(_ url: URL?) async -> LRCLIBTrack? {
        guard let url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return try? JSONDecoder().decode(LRCLIBTrack.self, from: data)
    }

    private func state(from track: LRCLIBTrack) -> LyricsState? {
        if track.instrumental == true { return nil }
        let lines = Self.parseLRC(track.syncedLyrics ?? "")
        if !lines.isEmpty { return .synced(lines) }
        let plain = (track.plainLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return plain.isEmpty ? nil : .plain(plain)
    }

    // MARK: LRC 解析

    /// 解析 [mm:ss.xx] 时间轴；一行可带多个时间标签，元数据行跳过。
    static func parseLRC(_ raw: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        for row in raw.split(separator: "\n") {
            let s = String(row)
            var times: [Double] = []
            var rest = Substring(s)
            while rest.hasPrefix("["),
                  let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                guard let t = parseTimeTag(tag) else { break }
                times.append(t)
                rest = rest[rest.index(after: close)...]
            }
            let text = rest.trimmingCharacters(in: .whitespaces)
            guard !times.isEmpty, !text.isEmpty else { continue }
            for t in times { lines.append(LyricLine(time: t, text: text)) }
        }
        return lines.sorted { $0.time < $1.time }
    }

    private static func parseTimeTag(_ tag: Substring) -> Double? {
        let parts = tag.split(separator: ":")
        guard parts.count == 2,
              let minutes = Double(parts[0]),
              let seconds = Double(parts[1]) else { return nil }
        return minutes * 60 + seconds
    }

    private static func stripTags(_ line: String) -> String {
        var rest = Substring(line)
        while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
            rest = rest[rest.index(after: close)...]
        }
        return rest.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - 封面区歌词

/// 歌词直接显示在封面轮播区域内（与轮播同一块 bounds），背景透明、
/// 氛围光透出，没有页眉/把手/关闭按钮，不是单开一页。
/// 下滑封面切进来，上滑切回封面：列表已滚到顶部时上滑关闭，
/// 或明显快速上滑（甩动）关闭；正常翻歌词不会误关。
struct LyricsView: View {
    let song: NeteaseSong
    var onClose: () -> Void

    @ObservedObject private var player = AudioPlayer.shared
    @State private var state: LyricsState = .loading
    @State private var lastManualScroll = Date.distantPast
    @State private var listAtTop = true

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 与列表滚动并行判定上滑切回封面，不拦截滚动与点行。
            .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { v in
                let dy = v.translation.height
                let dx = abs(v.translation.width)
                guard dy < -70, -dy > dx * 1.6 else { return }
                let fling = v.predictedEndTranslation.height < -320 && dy < -110
                if listAtTop || fling || state == .none || state == .loading {
                    onClose()
                }
            })
            .task(id: song.id) {
                state = .loading
                listAtTop = true
                state = await LyricsService.shared.lyrics(for: song)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            VStack(spacing: 14) {
                ProgressView()
                    .tint(Color(red: 0.82, green: 1.0, blue: 0.01))
                Text("正在加载歌词…")
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .none:
            VStack(spacing: 14) {
                Image(systemName: "music.note")
                    .font(.system(size: 40, weight: .light))
                    .foregroundColor(.white.opacity(0.4))
                Text("暂无歌词")
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .plain(let text):
            ScrollView {
                VStack(spacing: 0) {
                    topSentinel
                    Text(text)
                        .font(.body)
                        .foregroundColor(.white.opacity(0.85))
                        .lineSpacing(8)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 36)
                        .padding(.vertical, 24)
                }
            }
            .coordinateSpace(name: "lyricsScroll")
            .scrollIndicators(.hidden)
        case .synced(let lines):
            syncedList(lines)
        }
    }

    /// 列表顶部哨兵：判断是否已滚到顶部（上滑关闭判定用）。
    private var topSentinel: some View {
        Color.clear.frame(height: 1)
            .background(GeometryReader { geo in
                Color.clear
                    .onChange(of: geo.frame(in: .named("lyricsScroll")).minY) { y in
                        listAtTop = y >= -4
                    }
                    .onAppear {
                        listAtTop = geo.frame(in: .named("lyricsScroll")).minY >= -4
                    }
            })
    }

    private func currentIndex(in lines: [LyricLine]) -> Int {
        let t = player.currentTime
        var idx = 0
        for (i, line) in lines.enumerated() {
            if line.time <= t { idx = i } else { break }
        }
        return idx
    }

    private func syncedList(_ lines: [LyricLine]) -> some View {
        let current = currentIndex(in: lines)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .center, spacing: 18) {
                    topSentinel
                    ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                        Text(line.text)
                            .font(.system(size: i == current ? 22 : 17,
                                          weight: i == current ? .bold : .regular))
                            .foregroundColor(i == current
                                ? .white : .white.opacity(0.45))
                            .lineSpacing(4)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture { player.seek(to: line.time) }
                            .id(i)
                    }
                }
                .padding(.horizontal, 36)
                .padding(.vertical, 24)
            }
            .coordinateSpace(name: "lyricsScroll")
            .scrollIndicators(.hidden)
            // 手动滚动后 4 秒内不自动跟随，避免跟用户抢滚动。
            .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { _ in
                lastManualScroll = Date()
            })
            .onChange(of: current) { idx in
                guard Date().timeIntervalSince(lastManualScroll) > 4 else { return }
                withAnimation(.easeInOut(duration: 0.45)) {
                    proxy.scrollTo(idx, anchor: .center)
                }
            }
            .onAppear {
                proxy.scrollTo(current, anchor: .center)
            }
        }
    }
}

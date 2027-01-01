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

/// 歌词来源：本地同步（备服务器全量同步落盘，override 优先）
/// → 网易云直连 → LRCLIB 兜底。失败不影响播放。
@MainActor
final class LyricsService {
    static let shared = LyricsService()
    private var cache: [Int: LyricsState] = [:]

    func lyrics(for song: NeteaseSong) async -> LyricsState {
        // 本地同步歌词优先于内存缓存：后台同步刚落盘的 override
        // 不等重启即可生效。
        if let local = await LibrarySyncService.shared.localLyrics(
            songID: song.id) {
            let lines = Self.parseLRC(local.text)
            if !lines.isEmpty {
                cache[song.id] = .synced(lines)
                return .synced(lines)
            }
            let plain = local.text
                .split(separator: "\n")
                .map { Self.stripTags(String($0)) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if !plain.isEmpty {
                cache[song.id] = .plain(plain)
                return .plain(plain)
            }
            // 服务器明确 override 为空（无歌词）：不再查其他来源。
            if local.override { return .none }
        }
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
        // 非 owner 开缓存:网易云歌词只落本地(服务内按模式门禁)。
        LibrarySyncService.shared.saveLocalLyrics(songID: id, text: lrc)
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
              let data = await lrclibData(url, maxBytes: 4 << 20),
              let list = try? JSONDecoder().decode([LRCLIBTrack].self, from: data)
        else { return .none }
        let picked = list.first { !($0.syncedLyrics ?? "").isEmpty } ?? list.first
        guard let picked, let state = state(from: picked) else { return .none }
        return state
    }

    /// LRCLIB 请求：8 秒超时、大小上限、重定向只许 lrclib.net。
    /// 注：歌名/歌手发往第三方目前无界面告知（可见变化待预览）。
    private static let lrclibSession = GuardedSession(
        configuration: .ephemeral
    ) { _, to in URLPolicy.host(to, isUnder: "lrclib.net") }

    private func lrclibData(_ url: URL, maxBytes: Int) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await Self.lrclibSession.data(
                for: request, maxBytes: maxBytes),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return data
    }

    private func fetchLRCLIB(_ url: URL?) async -> LRCLIBTrack? {
        guard let url,
              let data = await lrclibData(url, maxBytes: 1 << 20)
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
    /// [offset:±毫秒] 全局偏移生效：正值歌词提前（有效时间 =
    /// 标签时间 - offset），负值延后；与高亮提前 0.35 秒是两回事，
    /// 互不影响。点行 seek 用偏移后的时间，与显示一致。
    static func parseLRC(_ raw: String) -> [LyricLine] {
        let offset = parseOffsetSeconds(raw)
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
            for t in times {
                lines.append(LyricLine(time: max(0, t - offset), text: text))
            }
        }
        return lines.sorted { $0.time < $1.time }
    }

    /// 提取 [offset:] 标签（毫秒，可带正负号，大小写不敏感），
    /// 多个时以最后一个为准；缺失/不合法为 0。钳制 ±60 秒，
    /// 防坏数据把全部歌词压到 0 秒或推到曲终之后。
    private static func parseOffsetSeconds(_ raw: String) -> Double {
        var offsetMs: Double = 0
        for row in raw.split(separator: "\n") {
            let line = row.trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix("[offset:"),
                  let close = line.firstIndex(of: "]") else { continue }
            let value = line[line.index(line.startIndex, offsetBy: 8)..<close]
                .trimmingCharacters(in: .whitespaces)
            if let parsed = Double(value), parsed.isFinite {
                offsetMs = min(60_000, max(-60_000, parsed))
            }
        }
        return offsetMs / 1000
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

/// 歌词只显示在中心封面方块那一块（由轮播按中心卡片同位置同尺寸
/// 摆放），背景透明、氛围光透出，上下渐隐，没有页眉/把手/关闭按钮，
/// 不是单开一页。双击中心封面切进来，双击歌词方块切回封面。
struct LyricsView: View {
    let song: NeteaseSong
    var onClose: () -> Void

    @ObservedObject private var clock = AudioPlayer.shared.clock
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var state: LyricsState = .loading
    @State private var lastManualScroll = Date.distantPast
    /// 点行 seek 与双击切回消歧：单击延迟 0.32 秒待确认不是双击，
    /// 双击取消待执行的 seek 并切回封面，不会误跳两次。
    @State private var lastTap = Date.distantPast
    @State private var pendingSeek: Task<Void, Never>?

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: themeManager.current.coverCornerRadius))
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.16),
                        .init(color: .black, location: 0.84),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .task(id: song.id) {
                // 切歌保持歌词状态显示新歌词；旧的待执行 seek 作废。
                pendingSeek?.cancel()
                lastTap = .distantPast
                state = .loading
                state = await LyricsService.shared.lyrics(for: song)
            }
            .onDisappear { pendingSeek?.cancel() }
    }

    /// 方块内点按统一入口：time 非 nil 为点行 seek，nil 为点空白。
    /// 0.32 秒内第二次点按判为双击切回封面。
    private func handleTap(seekTo time: Double?) {
        if Date().timeIntervalSince(lastTap) < 0.32 {
            pendingSeek?.cancel()
            pendingSeek = nil
            lastTap = .distantPast
            onClose()
            return
        }
        lastTap = Date()
        guard let time else { return }
        pendingSeek?.cancel()
        pendingSeek = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled else { return }
            AudioPlayer.shared.seek(to: time)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                    .tint(themeManager.current.isDefault
                          ? Color(red: 0.82, green: 1.0, blue: 0.01)
                          : themeManager.current.accent)
                Text("正在加载歌词…")
                    .font(.footnote)
                    .foregroundColor(themeManager.current.foreground.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { handleTap(seekTo: nil) }
        case .none:
            VStack(spacing: 12) {
                Image(systemName: "music.note")
                    .font(.system(size: 32, weight: .light))
                    .foregroundColor(themeManager.current.foreground.opacity(0.4))
                Text("暂无歌词")
                    .font(.footnote)
                    .foregroundColor(themeManager.current.foreground.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { handleTap(seekTo: nil) }
        case .plain(let text):
            ScrollView {
                Text(text)
                    .font(themeManager.current.font(size: 15))
                    .foregroundColor(themeManager.current.foreground.opacity(0.85))
                    .lineSpacing(7)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 20)
                    .contentShape(Rectangle())
                    .onTapGesture { handleTap(seekTo: nil) }
            }
            .scrollIndicators(.hidden)
        case .synced(let lines):
            syncedList(lines)
        }
    }

    /// 高亮提前量(秒):播放进度每 0.5 秒才发布一次,判定天然滞后
    /// 平均约 0.25 秒,再加滚动动画,高亮会迟于歌声;提前 0.35 秒补偿。
    /// 只影响高亮/自动滚动判定,点行 seek 目标时间不偏移。
    private static let highlightLead: Double = 0.35

    private func currentIndex(in lines: [LyricLine]) -> Int {
        let t = clock.currentTime + Self.highlightLead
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
                LazyVStack(alignment: .center, spacing: 14) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                        Text(line.text)
                            .font(themeManager.current.font(
                                size: i == current ? 20 : 15,
                                weight: i == current ? .bold : .regular))
                            .foregroundColor(i == current
                                ? themeManager.current.lyricHighlight
                                : themeManager.current.foreground.opacity(0.45))
                            .lineSpacing(3)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture { handleTap(seekTo: line.time) }
                            .id(i)
                    }
                }
                .padding(.horizontal, 16)
                // 上下留半个方块高，首尾行也能滚到方块中央高亮。
                .padding(.vertical, 96)
            }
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

import Foundation

struct NeteaseAlbum: Identifiable, Hashable, Codable, Sendable {
    let id: Int
    let name: String
    let coverUrl: String
    let artist: String
}

struct NeteaseSong: Identifiable, Hashable, Codable, Sendable {
    let id: Int
    let name: String
    let artist: String
    let albumId: Int
    let albumName: String
    let albumCoverUrl: String
    /// 歌曲时长（秒），来自接口 dt；可选以兼容旧持久化缓存解码，
    /// 缺失时音频缓存落盘不做时长比对。
    var durationSeconds: Double? = nil
}

/// 底部播放栏样式，设置里可切换，默认玻璃流光（原样式）。
enum PlayerBarStyle: String, CaseIterable {
    case glass
    case vinyl
    case capsule

    var title: String {
        switch self {
        case .glass: return "玻璃流光"
        case .vinyl: return "黑胶唱片"
        case .capsule: return "悬浮胶囊"
        }
    }
}

/// 播放模式:顺序 / 随机 / 单曲循环。长按播放栏播放键循环切换,
/// 持久保存、重启保留;平时播放栏不留模式角标,只在切换时弹小提示。
enum PlaybackMode: String, CaseIterable {
    case sequential
    case shuffle
    case repeatOne

    var title: String {
        switch self {
        case .sequential: return "顺序播放"
        case .shuffle: return "随机播放"
        case .repeatOne: return "单曲循环"
        }
    }
    var systemImage: String {
        switch self {
        case .sequential: return "list.number"
        case .shuffle: return "shuffle"
        case .repeatOne: return "repeat.1"
        }
    }
    var next: PlaybackMode {
        switch self {
        case .sequential: return .shuffle
        case .shuffle: return .repeatOne
        case .repeatOne: return .sequential
        }
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published var isLoggedIn = false
    /// 登录成功但凭证没能存进 Keychain:本次会话可用,下次打开
    /// 可能需重新扫码。账号页明示,不能静默当作已保存。
    @Published var loginSaveWarning = false
    @Published var username = ""
    @Published var avatarUrl = ""
    @Published var uid = 0
    @Published var albums: [NeteaseAlbum] = []
    @Published var songs: [NeteaseSong] = [] {
        didSet { rebuildSearchIndexInBackground() }
    }
    /// 搜索结果:搜索态下轮播数据源切到这里,退出切回喜欢列表。
    @Published var searchSongs: [NeteaseSong] = [] {
        didSet {
            // 搜索封面列表只在结果变化时算一次,不再每次界面重绘
            // 都对结果全量去重重建数组。
            var seen = Set<Int>()
            searchAlbums = searchSongs.compactMap { s in
                seen.insert(s.id).inserted
                    ? NeteaseAlbum(id: s.id, name: s.name, coverUrl: s.albumCoverUrl, artist: s.artist)
                    : nil
            }
        }
    }
    @Published private(set) var searchAlbums: [NeteaseAlbum] = []
    /// 当前播放队列:从搜索结果点播时为搜索顺序,从歌单点播时为喜欢
    /// 列表;上一首/下一首/自动下一首/预加载都按它走。当前歌曲不在
    /// 队列里时回退喜欢列表。
    private var playbackQueue: [NeteaseSong] = []
    /// 队列来源是否为喜欢列表：刷新喜欢列表时只同步这类队列，
    /// 搜索队列保持搜索顺序不动。
    private var playbackQueueIsLiked = false
    private var effectiveQueue: [NeteaseSong] {
        if let cur = currentSong, playbackQueue.contains(where: { $0.id == cur.id }) {
            return playbackQueue
        }
        return songs
    }
    /// 轮播封面 id 查歌曲:先搜索结果后喜欢列表。
    func song(forAlbumID id: Int) -> NeteaseSong? {
        searchSongs.first(where: { $0.id == id }) ?? songs.first(where: { $0.id == id })
    }
    /// 退出搜索时:当前歌曲在喜欢列表里就切回歌单顺序;不在则保留
    /// 搜索队列,让正在放的歌播完后仍能顺着接下去,不中断播放。
    func exitSearchPlaybackQueue() {
        if let cur = currentSong, songs.contains(where: { $0.id == cur.id }) {
            playbackQueue = []
            playbackQueueIsLiked = false
        }
    }
    @Published var currentSong: NeteaseSong? = nil {
        didSet {
            // 持久化当前歌曲,退出重进后播放栏恢复为这首(暂停态,不自动播放)。
            if let song = currentSong,
               let data = try? JSONEncoder().encode(song) {
                UserDefaults.standard.set(data, forKey: Self.lastCurrentSongKey)
            }
        }
    }
    private static let lastCurrentSongKey = "bobo_last_current_song"
    private static let lastCenterSongIDKey = "bobo_last_center_song_id"
    /// 上次退出时轮播中心封面的歌曲 ID;列表里找不到时回退首页。
    var lastCenterSongID: Int? {
        let id = UserDefaults.standard.integer(forKey: Self.lastCenterSongIDKey)
        return id > 0 ? id : nil
    }
    func persistCenterSongID(_ id: Int) {
        UserDefaults.standard.set(id, forKey: Self.lastCenterSongIDKey)
    }
    private var didRestoreLastSong = false

    /// 退出登录清账号态内存与恢复点；缓存/设置/主题/配对码保留。
    func clearAccountState(oldUID: Int) {
        searchSongs = []
        playbackQueue = []
        playbackQueueIsLiked = false
        currentReportContext = nil
        errorText = ""
        likedRefreshFailedAt[oldUID] = nil
        didRestoreLastSong = false
        let d = UserDefaults.standard
        d.removeObject(forKey: Self.lastCurrentSongKey)
        d.removeObject(forKey: Self.lastCenterSongIDKey)
    }
    /// 列表加载后恢复上次播放歌曲到播放栏(暂停态,不自动播放);
    /// 上次歌曲已不在列表里则不恢复。只恢复一次,后续刷新不覆盖。
    func restoreLastSongIfNeeded() {
        guard !didRestoreLastSong, currentSong == nil else { return }
        // 首次列表为空（缓存未到/刷新未回）不消费恢复机会：
        // 等非空列表 apply 时再恢复，不被空列表吞掉。
        guard !songs.isEmpty else { return }
        didRestoreLastSong = true
        guard let data = UserDefaults.standard.data(forKey: Self.lastCurrentSongKey),
              let saved = try? JSONDecoder().decode(NeteaseSong.self, from: data),
              let match = songs.first(where: { $0.id == saved.id }) else { return }
        currentSong = match
    }
    @Published var isLoading = false
    @Published var errorText = ""
    /// 播放历史自动同步在后台始终开启，不提供界面开关，也不读取旧的关闭状态。
    let autoSyncPlayHistory = true
    @Published var autoLandscapePlayback = UserDefaults.standard.object(forKey: "bobo_auto_landscape_playback") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoLandscapePlayback, forKey: "bobo_auto_landscape_playback") }
    }
    @Published var autoHideLandscapeUI = UserDefaults.standard.object(forKey: "bobo_auto_hide_landscape_ui") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoHideLandscapeUI, forKey: "bobo_auto_hide_landscape_ui") }
    }
    /// 暂停时隐藏界面:只管暂停状态(隐藏全部 UI、保留封面与标题),
    /// 不改变自动隐藏界面在播放中的原有效果。默认关。
    @Published var hideUIWhenPaused = UserDefaults.standard.object(forKey: "bobo_hide_ui_when_paused") as? Bool ?? false {
        didSet { UserDefaults.standard.set(hideUIWhenPaused, forKey: "bobo_hide_ui_when_paused") }
    }
    /// 播放时底部播放栏的流光边框（BorderBeam），默认开，可在设置里关。
    @Published var playbackGlowEnabled = UserDefaults.standard.object(forKey: "bobo_playback_glow") as? Bool ?? true {
        didSet { UserDefaults.standard.set(playbackGlowEnabled, forKey: "bobo_playback_glow") }
    }
    /// 播放栏样式（玻璃流光 / 黑胶唱片 / 悬浮胶囊），设置里切换并持久化。
    @Published var playerBarStyle = PlayerBarStyle(rawValue: UserDefaults.standard.string(forKey: "bobo_player_bar_style") ?? "") ?? .glass {
        didSet { UserDefaults.standard.set(playerBarStyle.rawValue, forKey: "bobo_player_bar_style") }
    }
    /// 播放模式(顺序/随机/单曲循环),长按播放键切换并持久化。
    @Published var playbackMode = PlaybackMode(rawValue: UserDefaults.standard.string(forKey: "bobo_playback_mode") ?? "") ?? .sequential {
        didSet { UserDefaults.standard.set(playbackMode.rawValue, forKey: "bobo_playback_mode") }
    }

    /// 本地搜索归一化索引:歌单约数千首,歌名/歌手/专辑的归一化结果
    /// 与拼音全拼/首字母只算一次并缓存,songs 变化时失效,避免每次
    /// 按键对全歌单重复 folding 与拼音转换,保证打字即出不卡。
    private struct SearchIndexEntry: Sendable {
        let song: NeteaseSong
        let name: String
        let artist: String
        let album: String
        /// 拼音全拼(无空格无声调),如晴天 -> qingtian;英文原样并入。
        let namePinyin: String
        let artistPinyin: String
        let albumPinyin: String
        /// 拼音首字母串,如周杰伦 -> zjl,晴天 -> qt。
        let nameInitials: String
        let artistInitials: String
        let albumInitials: String
        /// 英文容错的候选词:原文拉丁词 + 拼音音节/全拼。
        let latinWords: [String]
    }
    private var searchIndex: [SearchIndexEntry]?
    /// 后台建索引任务与代次:歌单变化即在后台预建拼音索引,
    /// 首次搜索不用在主线程同步算数千首的 CFStringTransform;
    /// 代次防止旧歌单的索引覆盖新歌单。
    private var searchIndexTask: Task<[SearchIndexEntry], Never>?
    /// detached 扫描任务的取消桥:父任务取消时转发取消。
    private final class SearchScanBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<[NeteaseSong], Never>?
        private var cancelled = false
        func set(_ task: Task<[NeteaseSong], Never>) {
            lock.lock(); self.task = task
            let already = cancelled; lock.unlock()
            if already { task.cancel() }
        }
        func cancel() {
            lock.lock(); cancelled = true
            let task = self.task; lock.unlock()
            task?.cancel()
        }
    }
    private var searchIndexGeneration = 0

    private func rebuildSearchIndexInBackground() {
        searchIndexGeneration += 1
        let generation = searchIndexGeneration
        let list = songs
        searchIndex = nil
        searchIndexTask?.cancel()
        guard !list.isEmpty else { searchIndexTask = nil; return }
        let task = Task.detached(priority: .utility) {
            Self.buildSearchIndex(list)
        }
        searchIndexTask = task
        Task { @MainActor [weak self] in
            let index = await task.value
            guard let self, self.searchIndexGeneration == generation else { return }
            self.searchIndex = index
        }
    }

    /// 归一化:繁转简 + 大小写/全半角/音调符号 folding,查询词与字段同口径。
    private nonisolated static func normalizedForSearch(_ text: String) -> String {
        let simplified = text.applyingTransform(
            StringTransform(rawValue: "Traditional-Simplified"), reverse: false) ?? text
        return simplified.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: nil)
    }

    /// 拼音形态:原生 CFStringTransform 汉字转拼音再去声调,不引第三方库。
    /// 输入为已归一化字段;音节以空格分隔,全拼为音节连写,首字母为
    /// 每音节首字母连写。英文/数字原样保留为音节。
    private nonisolated static func pinyinForms(_ normalized: String)
        -> (full: String, initials: String, syllables: [String]) {
        let mutable = NSMutableString(string: normalized)
        CFStringTransform(mutable as CFMutableString, nil,
                          kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable as CFMutableString, nil,
                          kCFStringTransformStripDiacritics, false)
        let syllables = (mutable as String).lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        return (full: syllables.joined(),
                initials: syllables.compactMap { $0.first }
                    .map(String.init).joined(),
                syllables: syllables)
    }

    /// 跳字(子序列)匹配:token 的字符按顺序出现在 target 中即命中,
    /// 如 qtn 命中 qingtian、周伦命中周杰伦。
    private nonisolated static func isSubsequence(_ token: String, of target: String) -> Bool {
        guard token.count <= target.count else { return false }
        var index = target.startIndex
        for ch in token {
            var found = false
            while index < target.endIndex {
                let current = target[index]
                index = target.index(after: index)
                if current == ch { found = true; break }
            }
            if !found { return false }
        }
        return true
    }

    /// 有界编辑距离:只判是否在 limit 内,行最小值超限即提前放弃,
    /// 全歌单逐词比对也不拖慢打字。
    private nonisolated static func editDistanceWithin(_ token: String, _ word: String,
                                           limit: Int) -> Bool {
        let a = Array(token)
        let b = Array(word)
        guard abs(a.count - b.count) <= limit else { return false }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            var rowMin = cur[0]
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1,
                             prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                rowMin = min(rowMin, cur[j])
            }
            if rowMin > limit { return false }
            swap(&prev, &cur)
        }
        return prev[b.count] <= limit
    }

    /// 单个查询词对一条索引的模糊等级(精确命中不走这里):
    /// 1 拼音全拼前缀 > 2 拼音包含/首字母 > 3 跳字 > 4 英文编辑距离。
    /// 无模糊命中返回 nil。中文打错字不强求,只有跳字能兜。
    private nonisolated static func fuzzyLevel(token: String,
                                   entry: SearchIndexEntry) -> Int? {
        let isLatinToken = token.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber)
        }
        let pinyins = [entry.namePinyin, entry.artistPinyin, entry.albumPinyin]
        if isLatinToken {
            if pinyins.contains(where: { $0.hasPrefix(token) }) { return 1 }
            let initials = [entry.nameInitials, entry.artistInitials,
                            entry.albumInitials]
            if pinyins.contains(where: { $0.contains(token) })
                || initials.contains(where: { $0.contains(token) }) {
                return 2
            }
        }
        if isSubsequence(token, of: entry.name)
            || isSubsequence(token, of: entry.artist)
            || isSubsequence(token, of: entry.album)
            || (isLatinToken && pinyins.contains {
                isSubsequence(token, of: $0)
            }) {
            return 3
        }
        if isLatinToken, token.count >= 4 {
            let limit = token.count >= 7 ? 2 : 1
            if entry.latinWords.contains(where: {
                editDistanceWithin(token, $0, limit: limit)
            }) {
                return 4
            }
        }
        return nil
    }

    /// 我的歌单本地搜索:空格分词多关键词 AND(每个词都要在歌名/歌手/
    /// 专辑任一字段命中,如「周杰伦 晴天」),归一化后匹配(繁简/全半角/
    /// 大小写/音调不敏感)。精确命中之外有模糊层:拼音全拼/首字母
    /// (qingtian、qt、zjl)、跳字(qtn)、英文编辑距离容错,每个词独立
    /// 判定精确或模糊,全部命中才入选。排序:精确永远在模糊前面
    /// (歌名精确或前缀 > 歌名全命中 > 歌名+歌手命中 > 含专辑命中 >
    /// 拼音前缀 > 拼音包含/首字母 > 跳字 > 编辑距离),多词以最差词
    /// 等级为准,同级保持歌单原顺序,按 id 去重。
    /// 无匹配返回空数组(界面不弹文字提示)。
    func searchMyPlaylist(keyword: String) async -> [NeteaseSong] {
        let tokens = Self.normalizedForSearch(keyword)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return [] }
        // 索引未就绪时等后台构建完成(不阻塞主线程,界面不顿);
        // 扫描本身也放后台逐字全量跑,打字不卡。歌单中途变化则
        // 用新索引重跑一次,结果口径与排序与原来完全一致。
        while true {
            let generation = searchIndexGeneration
            let index: [SearchIndexEntry]
            if let ready = searchIndex {
                index = ready
            } else if let task = searchIndexTask {
                index = await task.value
                if searchIndexGeneration == generation { searchIndex = index }
            } else {
                return []
            }
            // 取消传播:打字连按时旧扫描(detached 不继承取消)
            // 必须真停,不能每键都把全歌单扫完。
            let scanBox = SearchScanBox()
            let results = await withTaskCancellationHandler {
                let scan = Task.detached(priority: .userInitiated) {
                    Self.rankSearchResults(index: index, tokens: tokens)
                }
                scanBox.set(scan)
                return await scan.value
            } onCancel: {
                scanBox.cancel()
            }
            if Task.isCancelled { return [] }
            if searchIndexGeneration == generation { return results }
        }
    }

    /// 后台构建归一+拼音索引:歌手/专辑大量重复,拼音形态按字段串
    /// 缓存只算一次。纯计算不碰界面状态,可在后台线程跑。
    private nonisolated static func buildSearchIndex(
        _ songs: [NeteaseSong]
    ) -> [SearchIndexEntry] {
        // 歌手/专辑大量重复,拼音形态按字段串缓存,只算一次。
        var formsCache: [String: (full: String, initials: String,
                                   syllables: [String])] = [:]
        func forms(_ normalized: String)
            -> (full: String, initials: String, syllables: [String]) {
            if let cached = formsCache[normalized] { return cached }
            let made = Self.pinyinForms(normalized)
            formsCache[normalized] = made
            return made
        }
        var entries: [SearchIndexEntry] = []
        entries.reserveCapacity(songs.count)
        for (offset, song) in songs.enumerated() {
            if offset & 127 == 0, Task.isCancelled { return [] }
            let name = Self.normalizedForSearch(song.name)
            let artist = Self.normalizedForSearch(song.artist)
            let album = Self.normalizedForSearch(song.albumName)
            let nameForms = forms(name)
            let artistForms = forms(artist)
            let albumForms = forms(album)
            var words = Set<String>()
            for field in [name, artist, album] {
                for word in field.split(
                    whereSeparator: { !$0.isLetter && !$0.isNumber })
                where word.count >= 3 && word.allSatisfy({
                    $0.isASCII && ($0.isLetter || $0.isNumber)
                }) {
                    words.insert(String(word))
                }
            }
            for form in [nameForms, artistForms, albumForms] {
                words.formUnion(form.syllables.filter { $0.count >= 3 })
                if form.full.count >= 3 { words.insert(form.full) }
            }
            entries.append(SearchIndexEntry(
                song: song,
                name: name, artist: artist, album: album,
                namePinyin: nameForms.full,
                artistPinyin: artistForms.full,
                albumPinyin: albumForms.full,
                nameInitials: nameForms.initials,
                artistInitials: artistForms.initials,
                albumInitials: albumForms.initials,
                latinWords: Array(words)))
        }
        return entries
    }

    /// 后台扫描排序:精确等级 0-3 永远在模糊 4-7 前面,多词以最差
    /// 词等级为准,同级保持歌单原顺序,按 id 去重(与原实现一致)。
    private nonisolated static func rankSearchResults(
        index: [SearchIndexEntry], tokens: [String]
    ) -> [NeteaseSong] {
    let joined = tokens.joined(separator: " ")
    var seen = Set<Int>()
    var ranked: [(Int, Int, NeteaseSong)] = []
    for (position, entry) in index.enumerated() {
        if position & 255 == 0, Task.isCancelled { return [] }
        guard seen.insert(entry.song.id).inserted else { continue }
        var allInName = true
        var allInNameOrArtist = true
        var matched = true
        /// 最差的模糊等级;全词精确时为 nil,走原精确分级。
        var worstFuzzy: Int?
        for token in tokens {
            let inName = entry.name.contains(token)
            let inArtist = inName || entry.artist.contains(token)
            if inArtist || entry.album.contains(token) {
                if !inName { allInName = false }
                if !inArtist { allInNameOrArtist = false }
                continue
            }
            allInName = false
            allInNameOrArtist = false
            guard let level = Self.fuzzyLevel(token: token,
                                              entry: entry) else {
                matched = false
                break
            }
            worstFuzzy = max(worstFuzzy ?? level, level)
        }
        guard matched else { continue }
        let tier: Int
        if let worstFuzzy {
            // 模糊整体排在全部精确等级(0-3)之后,内部按等级。
            tier = 3 + worstFuzzy
        } else if entry.name == joined || entry.name.hasPrefix(joined)
            || (allInName && entry.name.hasPrefix(tokens[0])) {
            tier = 0
        } else if allInName {
            tier = 1
        } else if allInNameOrArtist {
            tier = 2
        } else {
            tier = 3
        }
        ranked.append((tier, position, entry.song))
    }
        return ranked
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
            .map { $0.2 }
    }
    /// 服务器下发的远程配置（开关/公告/最低版本）。启动先用缓存，后台刷新；
    /// 服务器暂停或断网时保持缓存/默认值，绝不影响播放。
    @Published var remoteConfig = BackendService.cachedConfig()
    /// 已关闭的横幅文案（公告或版本提醒）；同一条关闭后不再重复弹，
    /// 内容变化（新公告/新最低版本）会重新出现。
    @Published var dismissedBanner = UserDefaults.standard.string(forKey: "bobo_dismissed_banner") ?? "" {
        didSet { UserDefaults.standard.set(dismissedBanner, forKey: "bobo_dismissed_banner") }
    }

    /// 首页顶部横幅文案：版本过低提醒优先，其次是公告；已关闭的同一条不再显示。
    var bannerText: String {
        let text: String
        if let minVersion = remoteConfig.minAppVersion, !minVersion.isEmpty,
           Self.appVersion.compare(minVersion, options: .numeric) == .orderedAscending {
            text = "当前版本较旧，建议更新到 \(minVersion) 或更高版本"
        } else {
            text = remoteConfig.announcement ?? ""
        }
        return text == dismissedBanner ? "" : text
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    func dismissBanner() {
        dismissedBanner = bannerText
    }

    /// 后台拉取远程配置；失败静默保持现有配置。
    func refreshRemoteConfig() {
        Task { @MainActor in
            if let config = await BackendService.fetchConfig() {
                remoteConfig = config
            }
        }
    }
    /// 仅手动切歌递增；自然播放结束触发的自动连播不会改变此值。
    @Published private(set) var manualTrackChangeToken = 0
    /// 播放意图代次：每次 play() 递增；查缓存/取址期间用户暂停、
    /// 停止或新切歌都会使旧任务失效，地址回来时校验代次+歌曲 id
    /// 才起播，避免暂停被迟到的起播覆盖、连切时旧任务抢播重启。
    private var playbackIntentGeneration = 0
    /// 自动连播连续跳过无法播放歌曲的次数，成功起播或手动切歌清零；设上限防快速连跳失控。
    private var consecutiveAutoSkipFailures = 0
    enum TrackChangeOrigin { case manual, automatic }

    init() {
        // 锁屏/控制中心的"下一首""上一首"
        AudioPlayer.shared.onNextCommand = { [weak self] in
            self?.playNext()
        }
        AudioPlayer.shared.onPreviousCommand = { [weak self] in
            self?.playPrevious()
        }
        // 取址期间暂停/停止（播放栏、锁屏、耳机拔出、登出停播）使
        // 待起播任务失效：地址迟到返回时不再覆盖暂停/停止意图。
        AudioPlayer.shared.onPauseOrStop = { [weak self] in
            self?.playbackIntentGeneration += 1
        }
        // stop 后点播放（已无 currentItem）或长暂停/失败恢复：有当前
        // 歌曲就重拉地址、重建 item 并 seek 回快照位置续播；
        // 无当前歌曲则保持停止。取址期间切歌由 play 内守卫防抢播。
        AudioPlayer.shared.onResumeWithoutItem = { [weak self] position in
            guard let self, let song = self.currentSong else { return }
            self.play(song, startAt: position)
        }
        // 播放上报：回调内只做最轻量的前置检查，详细校验交由 submitPlayHistory 内部处理。
        AudioPlayer.shared.onPlaybackStarted = { [weak self] songID in
            guard let self else { return }
            // 真实起播（媒体时间已前进）才清零自动连播失败计数；必须在下面的
            // 登录/同步 guard 之前，否则未登录时永不清零会误停连播。
            if songID == self.currentSong?.id {
                self.consecutiveAutoSkipFailures = 0
            }
            guard self.autoSyncPlayHistory, self.isLoggedIn, self.uid > 0 else { return }
            let expectedUID = self.uid
            Task { @MainActor in
                await self.submitPlayHistory(songID: songID, expectedUID: expectedUID)
            }
        }
        // 起播后失败与拉地址失败共用同一计数与上限，避免坏缓存/CDN 批量
        // 失败时整列连跳。手动点播的歌起播后失败同样计入（保持原自动跳歌行为）。
        AudioPlayer.shared.onPlaybackFailed = { [weak self] in
            guard let self else { return }
            self.handleAutoSkipFailure(songName: self.currentSong?.name)
        }
        AudioPlayer.shared.onPlaybackFinished = { [weak self] songID, playedSeconds in
            guard let self, self.autoSyncPlayHistory, self.isLoggedIn, self.uid > 0 else { return }
            let expectedUID = self.uid
            Task { @MainActor in
                await self.submitPlayCompletion(songID: songID, playedSeconds: playedSeconds, expectedUID: expectedUID)
            }
        }
    }

    /// 当前播放周期的上报上下文：起播时组装，PLV/PLD 共用；
    /// 切歌后新周期覆盖，结算回调按 songID 对齐防串话。
    private var currentReportContext: PlayReportContext?

    private func submitPlayHistory(songID: Int, expectedUID: Int) async {
        guard autoSyncPlayHistory,
              isLoggedIn,
              uid == expectedUID,
              NeteaseAPI.shared.savedUID == expectedUID,
              NeteaseAPI.shared.isLoggedIn(),
              let song = song(forAlbumID: songID) ?? (currentSong?.id == songID ? currentSong : nil)
        else { return }
        let context = makeReportContext(song: song, uid: expectedUID)
        currentReportContext = context
        // 失败不打扰用户：已入短暂重试队列，由 retryPendingPlayHistory 后续触发。
        await NeteasePlayReporter.shared.reportPlaybackStarted(context: context)
    }

    private func submitPlayCompletion(songID: Int, playedSeconds: Int, expectedUID: Int) async {
        guard autoSyncPlayHistory,
              isLoggedIn,
              uid == expectedUID,
              NeteaseAPI.shared.savedUID == expectedUID,
              NeteaseAPI.shared.isLoggedIn() else { return }
        let context: PlayReportContext
        if let current = currentReportContext, current.songID == songID, current.uid == expectedUID {
            context = current
        } else if let song = song(forAlbumID: songID) ?? (currentSong?.id == songID ? currentSong : nil) {
            // 起播上下文缺失（如起播时未登录、结算时已登录）时现场组装兜底。
            context = makeReportContext(song: song, uid: expectedUID)
        } else { return }
        await NeteasePlayReporter.shared.reportPlaybackFinished(
            context: context, playedSeconds: playedSeconds
        )
    }

    /// 组装上报上下文：来源优先喜欢歌单 id（歌单播放），
    /// 搜索播放用专辑 id，拿不到用歌曲 id，绝不留空；
    /// 码率取实际流 br，等级由码率推导；fee 接口未提供，记 0。
    private func makeReportContext(song: NeteaseSong, uid: Int) -> PlayReportContext {
        let fromSearch = searchSongs.contains(where: { $0.id == song.id })
            && !songs.contains(where: { $0.id == song.id })
        let sourceID: Int
        let sourceType: String
        if !fromSearch, let playlistID = NeteaseAPI.shared.likedPlaylistID(uid: uid) {
            sourceID = playlistID
            sourceType = "list"
        } else if song.albumId > 0 {
            sourceID = song.albumId
            sourceType = "album"
        } else {
            sourceID = song.id
            sourceType = "track"
        }
        let bitrate = AudioPlayer.shared.currentBitrate
        let level = bitrate >= 320000 ? "exhigh" : (bitrate >= 192000 ? "higher" : "standard")
        let total = song.durationSeconds.map { Int($0.rounded()) }
            ?? Int(AudioPlayer.shared.duration.rounded())
        return PlayReportContext(
            uid: uid, songID: song.id, songName: song.name, artist: song.artist,
            sourceID: sourceID, sourceType: sourceType,
            bitrate: bitrate, level: level, fee: 0,
            totalSeconds: max(total, 0), startedAt: Date()
        )
    }

    func retryPendingPlayHistory() {
        guard autoSyncPlayHistory, isLoggedIn, uid > 0,
              NeteaseAPI.shared.savedUID == uid,
              NeteaseAPI.shared.isLoggedIn() else { return }
        let expectedUID = uid
        Task { @MainActor in
            await NeteasePlayReporter.shared.retryPending(uid: expectedUID)
        }
    }

    // MARK: - 本地缓存(先显示缓存,再后台刷新)

    /// 把歌曲列表应用到界面(每首歌一张封面)
    func apply(songs list: [NeteaseSong]) {
        // 空列表不覆盖已有曲库/队列，也不消费首次恢复（与
        // loadLiked 的空结果保护口径一致）。
        guard !list.isEmpty else { return }
        var seen = Set<Int>()
        var result: [NeteaseAlbum] = []
        for s in list where seen.insert(s.id).inserted {
            result.append(NeteaseAlbum(id: s.id, name: s.name,
                                       coverUrl: s.albumCoverUrl, artist: s.artist))
        }
        songs = list
        albums = result
        syncPlaybackQueueAfterLikedRefresh(list)
        // 当前歌曲元数据随刷新更新（歌名/歌手/封面），只换对象
        // 不动播放器，正在播的歌与位置不受影响。
        if let cur = currentSong,
           let match = list.first(where: { $0.id == cur.id }),
           match != cur {
            currentSong = match
        }
        restoreLastSongIfNeeded()
        // 打开 App（本地缓存先显示）/喜欢列表刷新后，后台全量同步
        // 歌词+520 封面到备服务器清单；不阻塞、不弹错误，
        // 流量与 WiFi 都全量，当前播放与邻近优先。
        LibrarySyncService.shared.sync(
            songs: list, currentSongID: currentSong?.id, uid: uid)
    }

    /// 喜欢列表刷新后同步播放队列：喜欢来源的队列换成新列表
    /// （增删/重排即时生效于上一首/下一首/自动连播/预载），
    /// 搜索来源队列不动。当前歌曲已被移出喜欢时不打断播放：
    /// 把它按旧位置插入新列表，播完后顺新列表接下去。
    private func syncPlaybackQueueAfterLikedRefresh(_ list: [NeteaseSong]) {
        guard playbackQueueIsLiked, !playbackQueue.isEmpty else { return }
        guard let cur = currentSong,
              !list.contains(where: { $0.id == cur.id }) else {
            playbackQueue = list
            return
        }
        let oldIndex = playbackQueue.firstIndex(where: { $0.id == cur.id })
            ?? list.count
        var merged = list
        merged.insert(cur, at: min(oldIndex, merged.count))
        playbackQueue = merged
    }

    /// 读取本地缓存,成功则立即显示
    func restoreCache(uid: Int) {
        guard albums.isEmpty,
              let list = PersistentLibraryCache.loadSongs(uid: uid),
              !list.isEmpty else { return }
        apply(songs: list)
    }

    func saveCache(uid: Int, songs list: [NeteaseSong]) {
        PersistentLibraryCache.saveSongs(list, uid: uid)
    }

    // MARK: - 喜欢列表刷新节流
    // 回前台自动刷新距上次成功不足 10 分钟则跳过，避免锁屏解锁/切回
    // App 反复全量拉千首列表；失败后 60 秒内不自动重试，防风控。
    // 登录/设置页关闭等强制刷新不受节流限制。
    private var likedRefreshFailedAt: [Int: Date] = [:]

    private static func likedRefreshKey(uid: Int) -> String {
        "bobo_liked_refreshed_at_\(uid)"
    }

    func shouldRefreshLiked(uid: Int, force: Bool) -> Bool {
        if force { return true }
        let now = Date()
        if let failedAt = likedRefreshFailedAt[uid],
           now.timeIntervalSince(failedAt) < 60 {
            return false
        }
        let last = UserDefaults.standard.double(forKey: Self.likedRefreshKey(uid: uid))
        guard last > 0 else { return true }
        let elapsed = now.timeIntervalSince1970 - last
        // 未来时间戳（时钟回拨/数据异常）视为过期，允许刷新。
        return elapsed < 0 || elapsed >= 10 * 60
    }

    func markLikedRefreshSucceeded(uid: Int) {
        UserDefaults.standard.set(Date().timeIntervalSince1970,
                                  forKey: Self.likedRefreshKey(uid: uid))
        likedRefreshFailedAt[uid] = nil
    }

    func markLikedRefreshFailed(uid: Int) {
        likedRefreshFailedAt[uid] = Date()
    }

    func play(_ song: NeteaseSong, origin: TrackChangeOrigin = .manual, startAt: Double = 0,
              queue: [NeteaseSong]? = nil, queueIsLiked: Bool? = nil) {
        if let queue {
            playbackQueue = queue
            // 来源未明示时按与喜欢列表是否同序推断；内部切歌
            // 明示沿用原来源（当前歌被移出喜欢后队列含插入的
            // 当前歌，与新列表不同序，不能误判成搜索队列）。
            playbackQueueIsLiked = queueIsLiked
                ?? (queue.map(\.id) == songs.map(\.id))
        }
        if origin == .manual {
            manualTrackChangeToken += 1
            consecutiveAutoSkipFailures = 0
        }
        playbackIntentGeneration += 1
        let intentGeneration = playbackIntentGeneration
        // 快照切歌前的歌曲：手动切歌取址失败时回滚到它（仍在播/暂停中），
        // 避免界面与锁屏已是新歌、实际却还在播旧歌。token 防快速连切时
        // 旧任务的失败处理覆盖用户最新选择。
        let previousSong = currentSong
        let trackChangeToken = manualTrackChangeToken
        CoverPreloadCoordinator.shared.setPlaybackBusy(true)
        currentSong = song
        AudioPlayer.shared.setNowPlaying(title: song.name, artist: song.artist,
                                         album: song.albumName, coverUrl: song.albumCoverUrl)
        Task { @MainActor in
            // 先查本地缓存：命中直接播本地文件、不拉网络地址，断网/接口失败也能播已缓存的歌。
            // setActivePlayback 由 AudioPlayer.play 内部统一调用，此处不重复。
            // 按歌曲查最高码率缓存记录（实际码率分键后低码率整曲也要命中）；
            // 存量试听片段会在查询时被时长校验删除并改走远程取址自愈。
            if let cached = await AudioFileCache.shared.cachedFileURL(
                songID: song.id, expectedDuration: song.durationSeconds
            ) {
                guard intentGeneration == playbackIntentGeneration,
                      currentSong?.id == song.id else { return }
                // 命中缓存不等于起播成功，不在此清零失败计数（见 onPlaybackStarted）。
                AudioPlayer.shared.play(
                    url: cached.url, trackID: song.id, quality: cached.quality,
                    expectedDuration: song.durationSeconds, startAt: startAt
                )
                return
            }
            guard intentGeneration == playbackIntentGeneration,
                  currentSong?.id == song.id else { return }
            guard let source = await AudioPlayer.shared.address(for: song.id) else {
                // 已被更新的切歌取代时不做任何回滚/停播，交给新任务处理。
                guard intentGeneration == playbackIntentGeneration,
                      currentSong?.id == song.id,
                      trackChangeToken == manualTrackChangeToken else { return }
                CoverPreloadCoordinator.shared.setPlaybackBusy(false)
                // 自动连播到无版权/失效歌曲时跳过继续，避免静默停住；
                // 手动点播只提示不跳歌。连续跳过设上限，防整列失效时快速连跳。
                if origin == .automatic {
                    handleAutoSkipFailure(songName: song.name)
                } else {
                    errorText = "暂时无法播放这首歌"
                    // 回滚目标以播放器当前 item 实际对应的歌曲为准：
                    // 快速连切时 previousSong 可能只是中间点选、从未播放，
                    // 此时应回到真正在播的那首；旧歌已停止/播完/失败或
                    // 无旧歌时明确停播，清掉新歌的锁屏信息。
                    var rollbackSong: NeteaseSong?
                    if let playingID = AudioPlayer.shared.currentItemTrackID {
                        rollbackSong = (previousSong?.id == playingID)
                            ? previousSong
                            : (playbackQueue + songs).first { $0.id == playingID }
                    }
                    if let rollbackSong {
                        currentSong = rollbackSong
                        AudioPlayer.shared.restoreNowPlaying(
                            title: rollbackSong.name, artist: rollbackSong.artist,
                            album: rollbackSong.albumName, coverUrl: rollbackSong.albumCoverUrl
                        )
                        CoverPreloadCoordinator.shared.setPlaybackBusy(AudioPlayer.shared.isPlaying)
                    } else {
                        AudioPlayer.shared.stop()
                    }
                }
                return
            }
            guard intentGeneration == playbackIntentGeneration,
                  currentSong?.id == song.id else { return }
            // 拿到地址不等于起播成功，不在此清零失败计数（见 onPlaybackStarted）。
            // 试听源可播但 cacheSourceURL 传 nil 不入整曲缓存；
            // 非试听以实际码率为 quality 入缓存。
            AudioPlayer.shared.play(
                url: source.url, trackID: song.id,
                cacheSourceURL: source.isTrial ? nil : source.url,
                quality: source.bitrate, expectedDuration: song.durationSeconds,
                startAt: startAt
            )
        }
    }

    /// 自动连播失败统一入口：拉地址失败与起播后失败共用计数。
    /// 最多连跳 5 首，超限停播并提示；真实起播或手动切歌清零。
    private func handleAutoSkipFailure(songName: String?) {
        consecutiveAutoSkipFailures += 1
        if consecutiveAutoSkipFailures <= 5 {
            if let songName {
                errorText = "《\(songName)》无法播放，已自动跳过"
            } else {
                errorText = "当前歌曲无法播放，已自动跳过"
            }
            playNext(origin: .automatic, fromFailure: true)
        } else {
            errorText = "连续多首无法播放，已停止自动连播"
            // 明确停播：结束切歌后台任务并清锁屏播放状态，
            // 不再等系统过期回收（锁屏无声挂起）。
            AudioPlayer.shared.stop()
        }
    }

    /// 长按播放键循环切换模式:顺序→随机→单曲循环,返回新模式供小提示显示。
    @discardableResult
    func cyclePlaybackMode() -> PlaybackMode {
        playbackMode = playbackMode.next
        return playbackMode
    }

    // 下一首:顺序按队列走(搜索态为搜索结果顺序);随机从队列随机抽一首
    // (不抽当前这首,队列只有一首时重播它);单曲循环只在自然播完的
    // 自动连播时重播本曲,手动点下一首仍切到下一首。
    func playNext(origin: TrackChangeOrigin = .manual, fromFailure: Bool = false) {
        let queue = effectiveQueue
        guard let cur = currentSong,
              let i = queue.firstIndex(where: { $0.id == cur.id }) else { return }
        if playbackMode == .repeatOne && origin == .automatic && !fromFailure {
            play(cur, origin: .automatic, queue: queue, queueIsLiked: playbackQueueIsLiked)
            return
        }
        if playbackMode == .shuffle {
            guard queue.count > 1 else {
                play(cur, origin: origin, queue: queue, queueIsLiked: playbackQueueIsLiked)
                return
            }
            var j = Int.random(in: 0..<queue.count)
            while j == i { j = Int.random(in: 0..<queue.count) }
            play(queue[j], origin: origin, queue: queue, queueIsLiked: playbackQueueIsLiked)
            return
        }
        guard i + 1 < queue.count else {
            AudioPlayer.shared.stop()
            return
        }
        play(queue[i + 1], origin: origin, queue: queue, queueIsLiked: playbackQueueIsLiked)
    }

    // 上一首:已播放超过 3 秒,或已经是第一首时,回到本曲开头
    func playPrevious() {
        let queue = effectiveQueue
        guard let cur = currentSong,
              let i = queue.firstIndex(where: { $0.id == cur.id }) else { return }
        if AudioPlayer.shared.currentSeconds > 3 || i == 0 {
            // 回到本曲开头视为新意图：作废可能在途的取址任务，
            // 避免它迟到返回后抢播覆盖本次操作。
            playbackIntentGeneration += 1
            AudioPlayer.shared.seek(to: 0)
            AudioPlayer.shared.resume()
            return
        }
        play(queue[i - 1], queue: queue, queueIsLiked: playbackQueueIsLiked)
    }

    func nextSongAfter(_ song: NeteaseSong) -> NeteaseSong? {
        // 随机/单曲循环时下一首不是队列下一首,不预载以免载错。
        guard playbackMode == .sequential else { return nil }
        let queue = effectiveQueue
        guard let i = queue.firstIndex(where: { $0.id == song.id }), i + 1 < queue.count else { return nil }
        return queue[i + 1]
    }
}

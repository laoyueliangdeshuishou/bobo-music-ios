import Foundation
import CryptoKit
import ImageIO

/// BOBO MUSIC 本地持久化资料与封面存储。
/// 歌曲列表按网易云 UID 隔离；公开封面按请求 URL 的 SHA-256 去重。
enum PersistentLibraryCache {
    /// 敏感/可重下数据不进设备备份（账本/队列/清单/缓存均在此列）。
    static func excludeFromBackup(_ url: URL) {
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }

    private static let rootName = "BOBOMusic"
    private static let libraryName = "LibraryCache"
    private static let coverName = "Covers"

    /// 封面目录容量上限：超过后按修改时间 LRU 淘汰到目标值留滞回，
    /// 避免每次写入都全量扫描。命中时 touch（节流到天级）更新修改时间。
    /// 520 封面全量同步（约 5000 首）后上限 1.2GB，
    /// 超限 LRU 淘汰到约 1.05GB 留滞回。
    /// 磁盘缓存总预算(上限一致性口径):音频 2GB(AudioFileCache)
    /// + 520 封面 1.2GB(本目录,全量同步佬定不改)
    /// + 800 展示图 URLCache 128MB ≈ 3.33GB 封顶。
    private static let coverCacheLimitBytes = 1_200_000_000
    private static let coverCacheTrimTargetBytes = 1_050_000_000
    private static let trimState = CoverTrimState()

    /// 保存代次：clear 时递增，clear 之前发起、尚未落盘的保存
    /// （歌曲列表/封面）在串行队列里复查代次后放弃，不把已清掉
    /// 的数据写回。clear 之后新发起的保存用新代次、正常落盘。
    private final class SaveGenerationState: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func current() -> Int {
            lock.lock(); defer { lock.unlock() }
            return value
        }

        func bump() {
            lock.lock(); defer { lock.unlock() }
            value += 1
        }
    }

    private static let saveGeneration = SaveGenerationState()

    /// trim 的并发与节流状态，全部经锁保护。
    private final class CoverTrimState: @unchecked Sendable {
        private let lock = NSLock()
        private var isTrimming = false
        private var lastTrimDate: Date?
        private var savesSinceLastTrim = 0

        /// 每次写入计数：累计 100 次或距上次 trim 超 10 分钟才触发扫描。
        func recordSave() -> Bool {
            lock.lock(); defer { lock.unlock() }
            savesSinceLastTrim += 1
            let stale = lastTrimDate.map { Date().timeIntervalSince($0) > 600 } ?? true
            guard savesSinceLastTrim >= 100 || stale else { return false }
            savesSinceLastTrim = 0
            return true
        }

        /// 抢占 trim 名额。外部触发（预加载完成）受 10 分钟间隔节流；
        /// 写入计数触发已节流过，可绕过间隔。进行中一律不重复。
        func beginTrim(bypassInterval: Bool) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !isTrimming else { return false }
            if !bypassInterval, let last = lastTrimDate,
               Date().timeIntervalSince(last) <= 600 { return false }
            isTrimming = true
            lastTrimDate = Date()
            savesSinceLastTrim = 0
            return true
        }

        func endTrim() {
            lock.lock(); defer { lock.unlock() }
            isTrimming = false
        }
    }

    /// 根目录只初始化一次：原计算属性每次读写都 createDirectory
    /// + setResourceValues，全量同步上万次系统调用。static let
    /// 线程安全地懒初始化一次，纯路径常量无 actor 隔离问题
    /// （本 enum 本就 nonisolated）。clear 不删根目录，无需重建。
    private static let rootDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent(Self.rootName, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        Self.excludeFromBackup(url)
        return url
    }()

    private static func libraryDirectory(uid: Int) -> URL {
        let url = rootDirectory
            .appendingPathComponent(libraryName, isDirectory: true)
            .appendingPathComponent(String(uid), isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 封面目录同样只初始化一次（建目录只在首次访问时做）。
    /// clear 删除该目录后在同一串行队列里立即重建空目录，
    /// 后续保存仍可直接写，不依赖每次访问时建目录。
    private static let coverDirectory: URL = {
        let url = Self.rootDirectory.appendingPathComponent(Self.coverName, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static func coverFileURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return coverDirectory.appendingPathComponent(digest).appendingPathExtension("img")
    }

    static func loadSongs(uid: Int) -> [NeteaseSong]? {
        let destination = libraryDirectory(uid: uid).appendingPathComponent("liked_songs.json")
        if let data = try? Data(contentsOf: destination),
           let songs = try? JSONDecoder().decode([NeteaseSong].self, from: data) {
            return songs
        }

        // 迁移旧版本 Caches 目录中的歌曲 JSON，避免升级后首次启动必须等待网络。
        let legacy = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("liked_songs_\(uid).json")
        guard let data = try? Data(contentsOf: legacy),
              let songs = try? JSONDecoder().decode([NeteaseSong].self, from: data) else {
            return nil
        }
        // 迁移写盘走串行队列并复查代次：与 clear 并发时不把
        // 已清掉的列表写回（歌曲本身照常返回给调用方显示）。
        let generation = saveGeneration.current()
        saveQueue.async {
            guard saveGeneration.current() == generation else { return }
            try? data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        return songs
    }

    /// 写盘串行队列：歌曲列表、封面保存与 clear 删除共用一条，
    /// 串行保证多次保存不乱序，且 clear 的删除不会被在途保存
    /// 穿插写回；配合保存代次双重防复活。
    private static let saveQueue = DispatchQueue(
        label: "bobo.library-cache.save", qos: .utility
    )

    static func saveSongs(_ songs: [NeteaseSong], uid: Int) {
        let generation = saveGeneration.current()
        saveQueue.async {
            guard saveGeneration.current() == generation,
                  let data = try? JSONEncoder().encode(songs) else { return }
            let destination = libraryDirectory(uid: uid).appendingPathComponent("liked_songs.json")
            try? data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static func clear(uid: Int) async {
        // 先递增代次作废在途保存，再把删除排进同一串行队列：
        // 排在删除前的保存先落盘后被删，排在删除后但代次已旧的
        // 保存复查时放弃，清掉的数据不被写回。
        saveGeneration.bump()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            saveQueue.async {
                let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent(rootName, isDirectory: true)
                let library = base.appendingPathComponent(libraryName, isDirectory: true)
                    .appendingPathComponent(String(uid), isDirectory: true)
                try? FileManager.default.removeItem(at: library)
                try? FileManager.default.removeItem(at: base.appendingPathComponent(coverName, isDirectory: true))
                // coverDirectory 是 static let 只建一次：删后立即
                // 重建空目录，后续封面保存不因目录缺失写失败。
                try? FileManager.default.createDirectory(
                    at: base.appendingPathComponent(coverName, isDirectory: true),
                    withIntermediateDirectories: true)
                // 同步歌词与 hash 清单随清除缓存一并删除。
                try? FileManager.default.removeItem(
                    at: base.appendingPathComponent("LibrarySync", isDirectory: true))
                // 旧版 Caches 歌单文件一并删，否则 loadSongs 会迁移回来。
                let legacy = FileManager.default.urls(
                    for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("liked_songs_\(uid).json")
                try? FileManager.default.removeItem(at: legacy)
                continuation.resume()
            }
        }
    }

    /// 同步存在检查(调用方须已在后台):供批量循环复用,
    /// 不再每张封面各起一个 Task.detached(P8)。
    static func coverDataExists(for key: String) -> Bool {
        FileManager.default.fileExists(atPath: coverFileURL(for: key).path)
    }

    static func hasCoverData(for key: String) async -> Bool {
        await existingCoverKeys(for: [key]).contains(key)
    }

    /// P8:批量存在检查,一个 detached 任务循环全部 key,
    /// 返回已存在的 key 集合。原实现每张一个 detached
    /// (窗口预载上百、全量同步数千个任务)。
    static func existingCoverKeys(for keys: [String]) async -> Set<String> {
        await Task.detached(priority: .utility) {
            var existing = Set<String>()
            for key in keys where coverDataExists(for: key) {
                existing.insert(key)
            }
            return existing
        }.value
    }

    static func coverData(for key: String) async -> Data? {
        await Task.detached(priority: .utility) {
            let url = coverFileURL(for: key)
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                return nil
            }
            // 空文件是坏封面：删掉并按未命中处理，调用方走网络重下，
            // 不再每次命中空文件返回空数据。
            guard !data.isEmpty else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            // LRU touch 节流：修改时间早于约 1 天才更新，避免每次命中都写盘。
            if let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
               Date().timeIntervalSince(modified) > 86_400 {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()], ofItemAtPath: url.path)
            }
            return data
        }.value
    }

    /// 落盘前校验图片数据：能被 ImageIO 识别出类型且至少一帧
    /// 才写入。错误页 HTML、截断到只剩残片等坏数据不落盘，
    /// 避免坏封面入目录后每次命中都解码失败、永不重下。
    /// 只验头部不全量解码，全量同步数千张也不拖慢；
    /// 头部完好但正文截断的由读取侧解码失败删文件兜底。
    private static func isDecodableImageData(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) != nil else { return false }
        return CGImageSourceGetCount(source) > 0
    }

    /// 删除指定封面文件（读取解码失败时清坏文件）。
    /// 与保存/clear 共用串行队列，删除与在途保存不穿插。
    static func removeCoverData(for key: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            saveQueue.async {
                try? FileManager.default.removeItem(at: coverFileURL(for: key))
                continuation.resume()
            }
        }
    }

    static func saveCoverData(_ data: Data, for key: String) async {
        guard !data.isEmpty, isDecodableImageData(data) else { return }
        // 与 clear 共用串行队列并复查代次：在途封面保存不把
        // 已清掉的封面目录写回。
        let generation = saveGeneration.current()
        let written = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            saveQueue.async {
                guard saveGeneration.current() == generation else {
                    continuation.resume(returning: false)
                    return
                }
                let ok = (try? data.write(to: coverFileURL(for: key), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
                continuation.resume(returning: ok)
            }
        }
        if written, trimState.recordSave() {
            trimCoverCacheIfNeeded(bypassInterval: true)
        }
    }

    /// 封面目录超上限时按修改时间从旧到新删除至目标容量。
    /// 后台 utility 队列执行、不阻塞调用方；并发与频率由 trimState 节流。
    /// 删除最旧文件与正在读取/原子写入并发是安全的：已映射数据不受影响，
    /// 刚写入的文件修改时间最新、不会被优先删除。
    static func trimCoverCacheIfNeeded() {
        trimCoverCacheIfNeeded(bypassInterval: false)
    }

    private static func trimCoverCacheIfNeeded(bypassInterval: Bool) {
        guard trimState.beginTrim(bypassInterval: bypassInterval) else { return }
        Task.detached(priority: .utility) {
            defer { trimState.endTrim() }
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: coverDirectory, includingPropertiesForKeys: keys) else { return }
            var entries: [(url: URL, size: Int, modified: Date)] = []
            var total = 0
            for url in urls {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isDirectory != true else { continue }
                let size = values.fileSize ?? 0
                total += size
                entries.append((url, size, values.contentModificationDate ?? .distantPast))
            }
            guard total > coverCacheLimitBytes else { return }
            for entry in entries.sorted(by: { $0.modified < $1.modified }) {
                guard total > coverCacheTrimTargetBytes else { break }
                if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                    total -= entry.size
                }
            }
        }
    }
}

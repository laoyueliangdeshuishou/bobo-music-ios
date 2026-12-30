import Foundation
import CryptoKit

/// BOBO MUSIC 本地持久化资料与封面存储。
/// 歌曲列表按网易云 UID 隔离；公开封面按请求 URL 的 SHA-256 去重。
enum PersistentLibraryCache {
    private static let rootName = "BOBOMusic"
    private static let libraryName = "LibraryCache"
    private static let coverName = "Covers"

    /// 封面目录容量上限：超过后按修改时间 LRU 淘汰到目标值留滞回，
    /// 避免每次写入都全量扫描。命中时 touch（节流到天级）更新修改时间。
    /// 520 封面全量同步（约 5000 首）后上限 1.2GB，
    /// 超限 LRU 淘汰到约 1.05GB 留滞回。
    private static let coverCacheLimitBytes = 1_200_000_000
    private static let coverCacheTrimTargetBytes = 1_050_000_000
    private static let trimState = CoverTrimState()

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

    private static var rootDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent(rootName, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
        return url
    }

    private static func libraryDirectory(uid: Int) -> URL {
        let url = rootDirectory
            .appendingPathComponent(libraryName, isDirectory: true)
            .appendingPathComponent(String(uid), isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static var coverDirectory: URL {
        let url = rootDirectory.appendingPathComponent(coverName, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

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
        try? data.write(to: destination, options: .atomic)
        return songs
    }

    /// 歌曲列表写盘串行队列：JSON 编码与 atomic 写盘移出主线程，
    /// 串行保证多次保存不乱序、后写覆盖先写。
    private static let saveQueue = DispatchQueue(
        label: "bobo.library-cache.save", qos: .utility
    )

    static func saveSongs(_ songs: [NeteaseSong], uid: Int) {
        saveQueue.async {
            guard let data = try? JSONEncoder().encode(songs) else { return }
            let destination = libraryDirectory(uid: uid).appendingPathComponent("liked_songs.json")
            try? data.write(to: destination, options: .atomic)
        }
    }

    static func clear(uid: Int) async {
        await Task.detached(priority: .utility) {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(rootName, isDirectory: true)
            let library = base.appendingPathComponent(libraryName, isDirectory: true)
                .appendingPathComponent(String(uid), isDirectory: true)
            try? FileManager.default.removeItem(at: library)
            try? FileManager.default.removeItem(at: base.appendingPathComponent(coverName, isDirectory: true))
            // 同步歌词与 hash 清单随清除缓存一并删除。
            try? FileManager.default.removeItem(
                at: base.appendingPathComponent("LibrarySync", isDirectory: true))
        }.value
    }

    static func hasCoverData(for key: String) async -> Bool {
        await Task.detached(priority: .utility) {
            FileManager.default.fileExists(atPath: coverFileURL(for: key).path)
        }.value
    }

    static func coverData(for key: String) async -> Data? {
        await Task.detached(priority: .utility) {
            let url = coverFileURL(for: key)
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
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

    static func saveCoverData(_ data: Data, for key: String) async {
        guard !data.isEmpty else { return }
        await Task.detached(priority: .utility) {
            try? data.write(to: coverFileURL(for: key), options: .atomic)
        }.value
        if trimState.recordSave() {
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

import Foundation
import CryptoKit

struct LibraryCacheSnapshot: Equatable {
    let cachedSongCount: Int
    let likedSongCount: Int
    let cachedCoverCount: Int
    let totalCoverCount: Int
    let diskBytes: Int64
}

/// BOBO MUSIC 本地持久化资料与封面存储。
/// 歌曲列表按网易云 UID 隔离；公开封面按请求 URL 的 SHA-256 去重。
enum PersistentLibraryCache {
    private static let rootName = "BOBOMusic"
    private static let libraryName = "LibraryCache"
    private static let coverName = "Covers"

    /// 封面磁盘上限：500 MB。超出时按文件修改时间 FIFO 淘汰最老的文件。
    private static let coverDiskLimit: Int64 = 500 * 1024 * 1024

    /// 轻量计数器：只在写入/淘汰时更新，避免每次写入都扫描全目录。
    /// 进程启动后第一次写入时通过 measureCoverBytes() 惰性初始化。
    private static var coverTotalBytes: Int64 = -1
    private static let coverBytesLock = NSLock()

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

    static func saveSongs(_ songs: [NeteaseSong], uid: Int) {
        guard let data = try? JSONEncoder().encode(songs) else { return }
        let destination = libraryDirectory(uid: uid).appendingPathComponent("liked_songs.json")
        try? data.write(to: destination, options: .atomic)
    }

    static func snapshot(uid: Int, songs: [NeteaseSong], albums: [NeteaseAlbum]) async -> LibraryCacheSnapshot {
        let cachedSongs = loadSongs(uid: uid)?.count ?? 0
        let keys = Set(albums.map { CoverCache.shared.thumbnailRequestURL($0.coverUrl) }.filter { !$0.isEmpty })
        let cachedCovers = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for key in keys {
                group.addTask { FileManager.default.fileExists(atPath: coverFileURL(for: key).path) }
            }
            var count = 0
            for await exists in group where exists { count += 1 }
            return count
        }
        let bytes = await Task.detached(priority: .utility) {
            guard let enumerator = FileManager.default.enumerator(
                at: rootDirectory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
            ) else { return Int64(0) }
            var total: Int64 = 0
            for case let url as URL in enumerator {
                total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            return total
        }.value
        return LibraryCacheSnapshot(
            cachedSongCount: cachedSongs, likedSongCount: songs.count,
            cachedCoverCount: cachedCovers, totalCoverCount: keys.count, diskBytes: bytes
        )
    }

    static func clear(uid: Int) async {
        await Task.detached(priority: .utility) {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(rootName, isDirectory: true)
            let library = base.appendingPathComponent(libraryName, isDirectory: true)
                .appendingPathComponent(String(uid), isDirectory: true)
            try? FileManager.default.removeItem(at: library)
            try? FileManager.default.removeItem(at: base.appendingPathComponent(coverName, isDirectory: true))
            // 清空后重置计数器
            coverBytesLock.lock()
            coverTotalBytes = 0
            coverBytesLock.unlock()
        }.value
    }

    static func hasCoverData(for key: String) async -> Bool {
        await Task.detached(priority: .utility) {
            FileManager.default.fileExists(atPath: coverFileURL(for: key).path)
        }.value
    }

    static func coverData(for key: String) async -> Data? {
        await Task.detached(priority: .utility) {
            try? Data(contentsOf: coverFileURL(for: key), options: .mappedIfSafe)
        }.value
    }

    static func saveCoverData(_ data: Data, for key: String) async {
        guard !data.isEmpty else { return }
        await Task.detached(priority: .utility) {
            let fileURL = coverFileURL(for: key)
            // 文件已存在时不重复写入，也不更新计数器
            guard !FileManager.default.fileExists(atPath: fileURL.path) else { return }
            try? data.write(to: fileURL, options: .atomic)

            let written = Int64(data.count)
            coverBytesLock.lock()
            if coverTotalBytes < 0 {
                // 惰性初始化：首次写入时扫描一次目录获取真实大小
                coverTotalBytes = measureCoverBytes()
            } else {
                coverTotalBytes += written
            }
            let needsEviction = coverTotalBytes > coverDiskLimit
            coverBytesLock.unlock()

            if needsEviction {
                evictOldestCoverFiles()
            }
        }.value
    }

    // MARK: - 私有辅助

    /// 扫描封面目录，返回总字节数。仅在进程首次写入时调用一次。
    private static func measureCoverBytes() -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: coverDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    /// 按修改时间升序淘汰最老的封面文件，直到总大小降至上限的 80% 以下。
    private static func evictOldestCoverFiles() {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: coverDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        for case let url as URL in enumerator {
            let res = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(res?.fileSize ?? 0)
            let date = res?.contentModificationDate ?? .distantPast
            entries.append((url, size, date))
        }
        // 按修改时间升序（最老的在前）
        entries.sort { $0.date < $1.date }

        let targetBytes = Int64(Double(coverDiskLimit) * 0.80)
        coverBytesLock.lock()
        var current = coverTotalBytes
        coverBytesLock.unlock()

        var freed: Int64 = 0
        for entry in entries {
            guard current - freed > targetBytes else { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                freed += entry.size
            }
        }
        coverBytesLock.lock()
        coverTotalBytes = max(0, coverTotalBytes - freed)
        coverBytesLock.unlock()
    }
}

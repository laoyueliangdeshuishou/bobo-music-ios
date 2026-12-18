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
            try? data.write(to: coverFileURL(for: key), options: .atomic)
        }.value
    }
}

import Foundation
import CryptoKit

struct AudioCacheSnapshot: Equatable {
    let fileCount: Int
    let diskBytes: Int64
}

enum AudioCachePriority: Int, Sendable {
    case background = 0
    case playing = 10
}

private struct AudioCacheEntry: Codable {
    let key: String
    let songID: Int
    let audioURL: String
    let quality: Int
    let fileName: String
    var fileSize: Int64
    let cachedAt: Date
}

private struct AudioCacheJob: Sendable {
    let key: String
    let songID: Int
    let audioURL: URL
    let quality: Int
    let priority: AudioCachePriority
    let enqueuedAt: Date
}

/// 只缓存已经真正开始播放的音频文件；索引与文件采用原子落盘。
actor AudioFileCache {
    static let shared = AudioFileCache()
    static let maximumBytes: Int64 = 2 * 1024 * 1024 * 1024

    private let fileManager = FileManager.default
    private let directory: URL
    private let indexURL: URL
    private var records: [String: AudioCacheEntry] = [:]
    private var pending: [AudioCacheJob] = []
    private var inFlight = Set<String>()
    private var workerRunning = false
    private var activePlaybackKey: String?
    private var clearRequested = false

    // 维护一个增量计数器，避免每次下载前都扫全量文件大小。
    // 仅在 reconcileFiles 时从磁盘精确初始化，之后随 records 变化而增减。
    private var totalCachedBytes: Int64 = 0

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = support.appendingPathComponent("BOBOMusic/Audio", isDirectory: true)
        indexURL = directory.appendingPathComponent("audio-cache-index.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        reconcileFiles()
    }

    private static func makeKey(songID: Int, audioURL: URL, quality: Int) -> String {
        let identity = "\(songID)|\(audioURL.absoluteString)|\(quality)"
        return SHA256.hash(data: Data(identity.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func fileURL(for entry: AudioCacheEntry) -> URL {
        directory.appendingPathComponent(entry.fileName)
    }

    private func actualSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private func reconcileFiles() {
        if let data = try? Data(contentsOf: indexURL),
           let entries = try? JSONDecoder().decode([AudioCacheEntry].self, from: data) {
            for entry in entries { records[entry.key] = entry }
        }

        var total: Int64 = 0
        for entry in Array(records.values) {
            let url = fileURL(for: entry)
            guard fileManager.fileExists(atPath: url.path) else {
                records[entry.key] = nil
                continue
            }
            let size = actualSize(at: url)
            records[entry.key] = AudioCacheEntry(
                key: entry.key, songID: entry.songID, audioURL: entry.audioURL,
                quality: entry.quality, fileName: entry.fileName,
                fileSize: size, cachedAt: entry.cachedAt
            )
            total += size
        }
        totalCachedBytes = total

        let referencedFiles = Set(records.values.map(\.fileName))
        let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files {
            let name = url.lastPathComponent
            if name.hasSuffix(".tmp") || (url.pathExtension == "audio" && !referencedFiles.contains(name)) {
                try? fileManager.removeItem(at: url)
            }
        }
        saveIndex()
    }

    private func saveIndex() {
        let entries = records.values.sorted { $0.cachedAt < $1.cachedAt }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    func cachedFileURL(songID: Int, audioURL: URL, quality: Int) -> URL? {
        let key = Self.makeKey(songID: songID, audioURL: audioURL, quality: quality)
        guard let entry = records[key] else { return nil }
        let url = fileURL(for: entry)
        guard fileManager.fileExists(atPath: url.path) else {
            totalCachedBytes -= entry.fileSize
            records[key] = nil
            saveIndex()
            notifyChanged()
            return nil
        }
        let size = actualSize(at: url)
        if size != entry.fileSize {
            totalCachedBytes += (size - entry.fileSize)
            records[key] = AudioCacheEntry(
                key: entry.key, songID: entry.songID, audioURL: entry.audioURL,
                quality: entry.quality, fileName: entry.fileName,
                fileSize: size, cachedAt: entry.cachedAt
            )
            saveIndex()
            notifyChanged()
        }
        return url
    }

    func setActivePlayback(songID: Int, audioURL: URL, quality: Int) {
        let key = Self.makeKey(songID: songID, audioURL: audioURL, quality: quality)
        guard activePlaybackKey != key else { return }
        activePlaybackKey = key
        if clearRequested {
            removeAllExceptActivePlayback()
            clearRequested = false
        }
    }

    func clearActivePlayback() {
        activePlaybackKey = nil
        if clearRequested {
            removeAllExceptActivePlayback()
            clearRequested = false
        }
    }

    func enqueue(songID: Int, audioURL: URL, quality: Int, priority: AudioCachePriority) {
        guard !clearRequested,
              let scheme = audioURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        let key = Self.makeKey(songID: songID, audioURL: audioURL, quality: quality)
        guard records[key] == nil,
              !inFlight.contains(key),
              !pending.contains(where: { $0.key == key }) else { return }
        // 按优先级插入正确位置，保证 processQueue 取出时无需再排序。
        let job = AudioCacheJob(
            key: key, songID: songID, audioURL: audioURL,
            quality: quality, priority: priority, enqueuedAt: Date()
        )
        let insertIndex = pending.firstIndex {
            $0.priority.rawValue < job.priority.rawValue ||
            ($0.priority.rawValue == job.priority.rawValue && $0.enqueuedAt > job.enqueuedAt)
        } ?? pending.endIndex
        pending.insert(job, at: insertIndex)
        Task { await processQueue() }
    }

    private func processQueue() async {
        guard !workerRunning else { return }
        workerRunning = true
        while !pending.isEmpty {
            let job = pending.removeFirst()
            guard records[job.key] == nil, !clearRequested else { continue }
            inFlight.insert(job.key)
            await download(job)
            inFlight.remove(job.key)
        }
        workerRunning = false
    }

    private func download(_ job: AudioCacheJob) async {
        var stagingURL: URL?
        do {
            let (downloadURL, response) = try await URLSession.shared.download(from: job.audioURL)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !Task.isCancelled,
                  !clearRequested else {
                try? fileManager.removeItem(at: downloadURL)
                return
            }

            let staging = directory.appendingPathComponent(".\(job.key)-\(UUID().uuidString).tmp")
            try fileManager.moveItem(at: downloadURL, to: staging)
            stagingURL = staging
            defer {
                if let stagingURL { try? fileManager.removeItem(at: stagingURL) }
            }

            let incomingBytes = actualSize(at: staging)
            guard incomingBytes > 0,
                  incomingBytes <= Self.maximumBytes,
                  !Task.isCancelled,
                  !clearRequested,
                  evictOldestFilesIfNeeded(for: incomingBytes, excluding: job.key) else { return }

            let fileName = "\(job.key).audio"
            let destination = directory.appendingPathComponent(fileName)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: staging, to: destination)
            stagingURL = nil

            let finalSize = actualSize(at: destination)
            records[job.key] = AudioCacheEntry(
                key: job.key, songID: job.songID,
                audioURL: job.audioURL.absoluteString,
                quality: job.quality, fileName: fileName,
                fileSize: finalSize, cachedAt: Date()
            )
            totalCachedBytes += finalSize
            saveIndex()
            notifyChanged()
        } catch {
            if let stagingURL { try? fileManager.removeItem(at: stagingURL) }
        }
    }

    /// 使用增量计数器 totalCachedBytes 快速判断是否需要淘汰，
    /// 只有真正超限时才扫描全量文件；消除了每次下载都做全量磁盘 IO 的开销。
    private func evictOldestFilesIfNeeded(for incomingBytes: Int64, excluding key: String) -> Bool {
        guard totalCachedBytes + incomingBytes > Self.maximumBytes else { return true }

        // 超限：先对 records 做一次精确校验（惰性，只在真正需要淘汰时执行）。
        var verified: [(key: String, entry: AudioCacheEntry, size: Int64)] = []
        var verifiedTotal: Int64 = 0
        for entry in Array(records.values) {
            let url = fileURL(for: entry)
            guard fileManager.fileExists(atPath: url.path) else {
                records[entry.key] = nil
                continue
            }
            let size = actualSize(at: url)
            verified.append((entry.key, entry, size))
            verifiedTotal += size
        }
        // 用精确值修正计数器
        totalCachedBytes = verifiedTotal

        guard verifiedTotal + incomingBytes > Self.maximumBytes else {
            saveIndex()
            return true
        }

        let candidates = verified
            .filter { $0.key != key && $0.key != activePlaybackKey }
            .sorted {
                if $0.entry.cachedAt != $1.entry.cachedAt { return $0.entry.cachedAt < $1.entry.cachedAt }
                return $0.key < $1.key
            }

        let required = verifiedTotal + incomingBytes - Self.maximumBytes
        let removable = candidates.reduce(Int64(0)) { $0 + $1.size }
        guard removable >= required else {
            saveIndex()
            return false
        }

        for candidate in candidates where totalCachedBytes + incomingBytes > Self.maximumBytes {
            try? fileManager.removeItem(at: fileURL(for: candidate.entry))
            records[candidate.key] = nil
            totalCachedBytes -= candidate.size
        }
        saveIndex()
        notifyChanged()
        return totalCachedBytes + incomingBytes <= Self.maximumBytes
    }

    func snapshot() -> AudioCacheSnapshot {
        var total: Int64 = 0
        var count = 0
        for entry in records.values {
            let url = fileURL(for: entry)
            guard fileManager.fileExists(atPath: url.path) else { continue }
            total += actualSize(at: url)
            count += 1
        }
        return AudioCacheSnapshot(fileCount: count, diskBytes: total)
    }

    /// 清理时保留当前正在播放的文件；该曲切走/停止后再释放受保护文件。
    func clear() {
        pending.removeAll()
        clearRequested = true
        removeAllExceptActivePlayback()
        saveIndex()
        notifyChanged()
    }

    private func removeAllExceptActivePlayback() {
        for entry in Array(records.values) where entry.key != activePlaybackKey {
            totalCachedBytes -= entry.fileSize
            try? fileManager.removeItem(at: fileURL(for: entry))
            records[entry.key] = nil
        }
        saveIndex()
        notifyChanged()
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: .boboAudioCacheDidChange, object: nil)
    }
}

extension Notification.Name {
    static let boboAudioCacheDidChange = Notification.Name("BOBOMusicAudioCacheDidChange")
}

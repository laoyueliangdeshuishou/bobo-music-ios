import AVFoundation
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

    // 缓存键只用 songID+quality：网易云地址是约 20 分钟过期的动态签名 URL，
    // 把它哈希进键会导致签名一变就命不中、同一首歌重复下载。audioURL 仅作索引记录字段。
    private static func makeKey(songID: Int, quality: Int) -> String {
        let identity = "\(songID)|\(quality)"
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
            // 一次性迁移：旧键含签名 URL，按 songID+quality 重算新键。
            // 同一首歌的重复副本只留 cachedAt 最新一条并删其余文件；
            // 保留原 fileName 免重命名，文件已不存在的条目直接跳过（不误删尚存的副本）。
            for entry in entries {
                guard fileManager.fileExists(atPath: fileURL(for: entry).path) else { continue }
                let key = Self.makeKey(songID: entry.songID, quality: entry.quality)
                let migrated = AudioCacheEntry(
                    key: key, songID: entry.songID, audioURL: entry.audioURL,
                    quality: entry.quality, fileName: entry.fileName,
                    fileSize: entry.fileSize, cachedAt: entry.cachedAt
                )
                guard let existing = records[key] else {
                    records[key] = migrated
                    continue
                }
                if migrated.cachedAt > existing.cachedAt {
                    if existing.fileName != migrated.fileName {
                        try? fileManager.removeItem(at: fileURL(for: existing))
                    }
                    records[key] = migrated
                } else if migrated.fileName != existing.fileName {
                    try? fileManager.removeItem(at: fileURL(for: migrated))
                }
            }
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

    func cachedFileURL(songID: Int, quality: Int) -> URL? {
        let key = Self.makeKey(songID: songID, quality: quality)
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

    /// 删除单条缓存记录与文件，供缓存文件播放硬失败时自愈：
    /// 删掉后 enqueue 不再被已有记录挡住，可重新下载。清理口径与
    /// cachedFileURL 文件缺失时一致；不动 activePlaybackKey，
    /// 重试播远程时 play() 会以同一键重新标记。
    func invalidate(songID: Int, quality: Int) {
        let key = Self.makeKey(songID: songID, quality: quality)
        guard let entry = records[key] else { return }
        totalCachedBytes = max(0, totalCachedBytes - entry.fileSize)
        records[key] = nil
        try? fileManager.removeItem(at: fileURL(for: entry))
        saveIndex()
        notifyChanged()
    }

    func setActivePlayback(songID: Int, quality: Int) {
        let key = Self.makeKey(songID: songID, quality: quality)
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
        // audioURL 只作下载地址与索引记录字段，不进缓存键（签名 URL 会过期变化）。
        let key = Self.makeKey(songID: songID, quality: quality)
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
            // 落盘入索引前校验内容：预期大小已知时须与实际一致，
            // 且文件须可播、时长大于 0。否则坏文件一旦入索引，
            // play() 每次优先播它、enqueue 又被已有记录挡住重下，
            // 该歌永久播不了。校验不过直接丢弃（defer 清 staging），
            // 该曲不缓存但仍可远程播。staging 无扩展名，传响应
            // MIME 类型帮 AVURLAsset 嗅探格式，避免误杀正常音频。
            guard incomingBytes > 0,
                  incomingBytes <= Self.maximumBytes,
                  response.expectedContentLength < 0
                    || response.expectedContentLength == incomingBytes,
                  !Task.isCancelled,
                  !clearRequested else { return }
            var assetOptions: [String: Any] = [:]
            if let mimeType = response.mimeType, !mimeType.isEmpty {
                assetOptions[AVURLAssetOutOfBandMIMETypeKey] = mimeType
            }
            let asset = AVURLAsset(url: staging, options: assetOptions)
            let isPlayable = try await asset.load(.isPlayable)
            let duration = try await asset.load(.duration)
            // await 期间 actor 可重入，复查清理/取消状态再淘汰落盘。
            guard isPlayable,
                  duration.seconds.isFinite, duration.seconds > 0,
                  !Task.isCancelled,
                  !clearRequested,
                  records[job.key] == nil,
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

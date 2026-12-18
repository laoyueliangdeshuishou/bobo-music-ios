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
        }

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
            records[key] = nil
            saveIndex()
            notifyChanged()
            return nil
        }
        let size = actualSize(at: url)
        if size != entry.fileSize {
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
        pending.append(AudioCacheJob(
            key: key, songID: songID, audioURL: audioURL,
            quality: quality, priority: priority, enqueuedAt: Date()
        ))
        Task { await processQueue() }
    }

    private func processQueue() async {
        guard !workerRunning else { return }
        workerRunning = true
        while !pending.isEmpty {
            pending.sort {
                if $0.priority.rawValue != $1.priority.rawValue {
                    return $0.priority.rawValue > $1.priority.rawValue
                }
                return $0.enqueuedAt < $1.enqueuedAt
            }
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

            records[job.key] = AudioCacheEntry(
                key: job.key, songID: job.songID,
                audioURL: job.audioURL.absoluteString,
                quality: job.quality, fileName: fileName,
                fileSize: actualSize(at: destination), cachedAt: Date()
            )
            saveIndex()
            notifyChanged()
        } catch {
            if let stagingURL { try? fileManager.removeItem(at: stagingURL) }
        }
    }

    /// 严格按实际文件大小核算；仅按缓存完成时间 FIFO 淘汰，绝不使用播放/访问时间。
    private func evictOldestFilesIfNeeded(for incomingBytes: Int64, excluding key: String) -> Bool {
        var measured: [(key: String, entry: AudioCacheEntry, size: Int64)] = []
        for entry in Array(records.values) {
            let url = fileURL(for: entry)
            guard fileManager.fileExists(atPath: url.path) else {
                records[entry.key] = nil
                continue
            }
            measured.append((entry.key, entry, actualSize(at: url)))
        }

        var total = measured.reduce(Int64(0)) { $0 + $1.size }
        if total + incomingBytes <= Self.maximumBytes {
            saveIndex()
            return true
        }

        let candidates = measured
            .filter { $0.key != key && $0.key != activePlaybackKey }
            .sorted {
                if $0.entry.cachedAt != $1.entry.cachedAt {
                    return $0.entry.cachedAt < $1.entry.cachedAt
                }
                return $0.key < $1.key
            }

        let required = total + incomingBytes - Self.maximumBytes
        let removable = candidates.reduce(Int64(0)) { $0 + $1.size }
        guard removable >= required else {
            saveIndex()
            return false
        }

        for candidate in candidates where total + incomingBytes > Self.maximumBytes {
            try? fileManager.removeItem(at: fileURL(for: candidate.entry))
            records[candidate.key] = nil
            total -= candidate.size
        }
        saveIndex()
        notifyChanged()
        return total + incomingBytes <= Self.maximumBytes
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

import AVFoundation
import Foundation
import CryptoKit

enum AudioCachePriority: Int, Sendable {
    case background = 0
    case playing = 10
}

private struct AudioCacheEntry: Codable, Sendable {
    let key: String
    let songID: Int
    let audioURL: String
    let quality: Int
    let fileName: String
    var fileSize: Int64
    let cachedAt: Date
    /// 落盘时实测时长（秒）；旧条目为 nil，首次命中时校验并回填。
    var durationSeconds: Double? = nil
    /// 最近播放/访问时间，淘汰时最旧优先；旧索引无此字段，
    /// 可选解码为 nil，淘汰排序回退 cachedAt，兼容旧索引。
    var lastPlayedAt: Date? = nil
}

private struct AudioCacheJob: Sendable {
    let key: String
    let songID: Int
    let audioURL: URL
    let quality: Int
    let priority: AudioCachePriority
    let enqueuedAt: Date
    let expectedDuration: Double?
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
    /// 在途下载的 Task 句柄（按缓存键）：切歌/清理时可按 key 取消，
    /// 不再让跳走的歌下完整曲与当前播放抢带宽。
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var workerRunning = false
    private var activePlaybackKey: String?
    private var clearRequested = false

    // 维护一个增量计数器，避免每次下载前都扫全量文件大小。
    // 仅在 reconcileFiles 时从磁盘精确初始化，之后随 records 变化而增减。
    private var totalCachedBytes: Int64 = 0

    /// 索引损坏时保留的孤儿 .audio 文件总字节数（无记录、不可播，
    /// 但不误删）：计入 totalCachedBytes 使容量口径诚实，
    /// 清缓存时一并删除并清零。保留标记跨启动持续，
    /// 避免下次启动索引已修复就把孤儿文件当垃圾删掉。
    private var preservedOrphanBytes: Int64 = 0

    private var preservedOrphansFlagURL: URL {
        directory.appendingPathComponent("audio-cache-orphans-preserved.flag")
    }

    /// P6:首次对账结果(后台算好后一次性装入 actor)。
    private struct ReconcileResult: Sendable {
        let records: [String: AudioCacheEntry]
        let totalCachedBytes: Int64
        let preservedOrphanBytes: Int64
    }

    /// P6:对账在后台 detached 任务里跑,不再在首次访问
    /// shared 的线程(通常主线程启动/滑动期)同步扫全目录。
    /// 所有公开入口先 await ensureReconciled() 等结果装入,
    /// 对账完成前不读 records、不下载、不清理,语义与原
    /// init 内同步对账一致,只是不阻塞调用线程。
    private var reconcileTask: Task<ReconcileResult, Never>?
    private var reconciled = false

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = support.appendingPathComponent("BOBOMusic/Audio", isDirectory: true)
        indexURL = directory.appendingPathComponent("audio-cache-index.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // 保护标记定序：目录先排除备份+文件保护，再 reconcile
        // 逐文件补齐标记，最后才写索引（见 saveIndex）。
        PersistentLibraryCache.excludeFromBackup(directory)
        Self.applyProtection(to: directory)
        let dir = directory
        let idx = indexURL
        reconcileTask = Task.detached(priority: .userInitiated) {
            Self.reconcileFiles(directory: dir, indexURL: idx)
        }
    }

    /// 等首次对账完成并装入结果;并发等待者只装入一次
    /// (await 后复查 reconciled,actor 重入安全)。
    private func ensureReconciled() async {
        guard !reconciled else { return }
        guard let task = reconcileTask else {
            reconciled = true
            return
        }
        let result = await task.value
        guard !reconciled else { return }
        records = result.records
        totalCachedBytes = result.totalCachedBytes
        preservedOrphanBytes = result.preservedOrphanBytes
        reconciled = true
        reconcileTask = nil
    }

    // 缓存键只用 songID+quality：网易云地址是约 20 分钟过期的动态签名 URL，
    // 把它哈希进键会导致签名一变就命不中、同一首歌重复下载。audioURL 仅作索引记录字段。
    private nonisolated static func makeKey(songID: Int, quality: Int) -> String {
        let identity = "\(songID)|\(quality)"
        return SHA256.hash(data: Data(identity.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 播放文件保护标记统一入口：文件保护等级 + 排除备份，
    /// 顺序固定（先保护等级、后排除备份），落盘/命中/对账
    /// 都走这里，不再各处零散设置、顺序不一。
    private nonisolated static func applyProtection(to url: URL) {
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path)
        PersistentLibraryCache.excludeFromBackup(url)
    }

    private func fileURL(for entry: AudioCacheEntry) -> URL {
        Self.fileURL(directory: directory, for: entry)
    }

    private nonisolated static func fileURL(
        directory: URL, for entry: AudioCacheEntry
    ) -> URL {
        directory.appendingPathComponent(entry.fileName)
    }

    private func actualSize(at url: URL) -> Int64 {
        Self.actualSize(at: url)
    }

    private nonisolated static func actualSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    /// 索引损坏时备份原始索引并置孤儿保留标记：文件保留不删，
    /// 原始索引留作人工恢复，标记使保留跨启动持续到清缓存。
    private nonisolated static func backupCorruptIndex(
        _ data: Data, directory: URL
    ) {
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = directory.appendingPathComponent(
            "audio-cache-index.corrupt-\(stamp).json")
        try? data.write(to: backup, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        Self.applyProtection(to: backup)
        let flagURL = directory.appendingPathComponent(
            "audio-cache-orphans-preserved.flag")
        try? Data().write(to: flagURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        Self.applyProtection(to: flagURL)
    }

    /// 索引整体解码失败时逐条抢救：能单独解码的条目保留，
    /// 坏条目对应的文件按孤儿保留，不整库陪葬。
    private nonisolated static func salvageEntries(from data: Data) -> [AudioCacheEntry] {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any]
        else { return [] }
        return array.compactMap { item in
            guard let itemData = try? JSONSerialization.data(withJSONObject: item)
            else { return nil }
            return try? JSONDecoder().decode(AudioCacheEntry.self, from: itemData)
        }
    }

    /// 首次对账(后台 detached 执行):读索引、迁移旧键、核
    /// 文件大小、清孤儿/tmp、补保护标记、写回索引,结果
    /// 一次性返回装入 actor。纯文件 IO,不碰 actor 状态。
    private nonisolated static func reconcileFiles(
        directory: URL, indexURL: URL
    ) -> ReconcileResult {
        let fileManager = FileManager.default
        var records: [String: AudioCacheEntry] = [:]
        var indexWasCorrupt = false
        var decodedEntries: [AudioCacheEntry] = []
        if let data = try? Data(contentsOf: indexURL) {
            if let entries = try? JSONDecoder().decode([AudioCacheEntry].self, from: data) {
                decodedEntries = entries
            } else {
                // 索引文件存在但解码失败：备份原索引、逐条抢救，
                // 且本轮不删任何 .audio 文件（旧实现 records 为空后
                // 孤儿清理会把整库缓存文件删光）。
                indexWasCorrupt = true
                backupCorruptIndex(data, directory: directory)
                decodedEntries = Self.salvageEntries(from: data)
            }
        }
        if !decodedEntries.isEmpty {
            let entries = decodedEntries
            // 一次性迁移：旧键含签名 URL，按 songID+quality 重算新键。
            // 同一首歌的重复副本只留 cachedAt 最新一条并删其余文件；
            // 保留原 fileName 免重命名，文件已不存在的条目直接跳过（不误删尚存的副本）。
            for entry in entries {
                guard fileManager.fileExists(atPath: fileURL(directory: directory, for: entry).path) else { continue }
                let key = Self.makeKey(songID: entry.songID, quality: entry.quality)
                let migrated = AudioCacheEntry(
                    key: key, songID: entry.songID, audioURL: entry.audioURL,
                    quality: entry.quality, fileName: entry.fileName,
                    fileSize: entry.fileSize, cachedAt: entry.cachedAt,
                    durationSeconds: entry.durationSeconds,
                    lastPlayedAt: entry.lastPlayedAt
                )
                guard let existing = records[key] else {
                    records[key] = migrated
                    continue
                }
                if migrated.cachedAt > existing.cachedAt {
                    if existing.fileName != migrated.fileName {
                        try? fileManager.removeItem(at: fileURL(directory: directory, for: existing))
                    }
                    records[key] = migrated
                } else if migrated.fileName != existing.fileName {
                    try? fileManager.removeItem(at: fileURL(directory: directory, for: migrated))
                }
            }
        }

        var total: Int64 = 0
        for entry in Array(records.values) {
            let url = fileURL(directory: directory, for: entry)
            guard fileManager.fileExists(atPath: url.path) else {
                records[entry.key] = nil
                continue
            }
            let size = actualSize(at: url)
            records[entry.key] = AudioCacheEntry(
                key: entry.key, songID: entry.songID, audioURL: entry.audioURL,
                quality: entry.quality, fileName: entry.fileName,
                fileSize: size, cachedAt: entry.cachedAt,
                durationSeconds: entry.durationSeconds,
                lastPlayedAt: entry.lastPlayedAt
            )
            total += size
        }
        let referencedFiles = Set(records.values.map(\.fileName))
        let preserveOrphans = indexWasCorrupt
            || fileManager.fileExists(atPath: directory.appendingPathComponent("audio-cache-orphans-preserved.flag").path)
        var orphanBytes: Int64 = 0
        let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files {
            let name = url.lastPathComponent
            if name.hasSuffix(".tmp") {
                try? fileManager.removeItem(at: url)
            } else if url.pathExtension == "audio" && !referencedFiles.contains(name) {
                if preserveOrphans {
                    // 索引损坏保留的孤儿文件：不删，字节计入总量。
                    orphanBytes += actualSize(at: url)
                } else {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
        let preservedOrphanBytes = orphanBytes
        let totalCachedBytes = total + orphanBytes
        // 存量文件（旧版本落盘可能缺标记）对账时统一补齐，
        // 补齐后才写索引，索引指向的文件标记必然已就位。
        for entry in records.values {
            Self.applyProtection(to: fileURL(directory: directory, for: entry))
        }
        writeIndex(records: records, indexURL: indexURL)
        return ReconcileResult(
            records: records,
            totalCachedBytes: totalCachedBytes,
            preservedOrphanBytes: preservedOrphanBytes)
    }

    private func saveIndex() {
        Self.writeIndex(records: records, indexURL: indexURL)
    }

    private nonisolated static func writeIndex(
        records: [String: AudioCacheEntry], indexURL: URL
    ) {
        let entries = records.values.sorted { $0.cachedAt < $1.cachedAt }
        guard let data = try? JSONEncoder().encode(entries) else {
            AppLog.cache.error("audio index encode failed")
            return
        }
        do {
            try data.write(to: indexURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            AppLog.cache.error(
                "audio index write failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        // 原子写会换新文件，排除备份标记每次写后重新落上。
        Self.applyProtection(to: indexURL)
    }

    /// 按歌曲查最高码率缓存记录。expectedDuration 已知时做时长校验：
    /// 明显过短（不足预期 90% 且差 >10 秒）的存量试听片段自动删除，
    /// 返回 nil 改走远程取址，实现开通 VIP 后自愈；旧条目无实测时长
    /// 时首次命中加载校验并回填。未知预期时长一律放行，避免误删短歌。
    func cachedFileURL(songID: Int, expectedDuration: Double?) async -> (url: URL, quality: Int)? {
        await ensureReconciled()
        let candidates = records.values
            .filter { $0.songID == songID }
            .sorted { $0.quality > $1.quality }
        for entry in candidates {
            let url = fileURL(for: entry)
            guard fileManager.fileExists(atPath: url.path) else {
                totalCachedBytes -= entry.fileSize
                records[entry.key] = nil
                saveIndex()
                continue
            }
            if let expectedDuration, expectedDuration > 0 {
                var actual = entry.durationSeconds
                if actual == nil {
                    let asset = AVURLAsset(url: url)
                    actual = try? await asset.load(.duration).seconds
                    // await 期间 actor 可重入：条目已被清/换则跳过。
                    guard records[entry.key] != nil else { continue }
                    if let actual, actual.isFinite, actual > 0,
                       !Self.isTooShort(actual: actual, expected: expectedDuration) {
                        var updated = records[entry.key]!
                        updated.durationSeconds = actual
                        records[entry.key] = updated
                        saveIndex()
                    }
                }
                if let actual, actual.isFinite, actual > 0,
                   Self.isTooShort(actual: actual, expected: expectedDuration) {
                    totalCachedBytes = max(0, totalCachedBytes - entry.fileSize)
                    records[entry.key] = nil
                    try? fileManager.removeItem(at: url)
                    saveIndex()
                    continue
                }
            }
            var current = records[entry.key] ?? entry
            let size = actualSize(at: url)
            if size != current.fileSize {
                totalCachedBytes += (size - current.fileSize)
                current.fileSize = size
            }
            // 命中即记最近播放时间，淘汰按此排序（最久未播先删），
            // 不再按落盘时间误删常听的老缓存。
            current.lastPlayedAt = Date()
            records[entry.key] = current
            // 交给播放器前确保保护标记就位（存量文件补齐）。
            Self.applyProtection(to: url)
            saveIndex()
            return (url, current.quality)
        }
        return nil
    }

    /// 明显短于预期才判试听/残缺：不足 90% 且差超过 10 秒，
    /// 容忍片头片尾与短歌的正常差异。
    private nonisolated static func isTooShort(actual: Double, expected: Double) -> Bool {
        actual < expected * 0.9 && expected - actual > 10
    }

    /// 删除单条缓存记录与文件，供缓存文件播放硬失败时自愈：
    /// 删掉后 enqueue 不再被已有记录挡住，可重新下载。清理口径与
    /// cachedFileURL 文件缺失时一致；不动 activePlaybackKey，
    /// 重试播远程时 play() 会以同一键重新标记。
    func invalidate(songID: Int, quality: Int) async {
        await ensureReconciled()
        let key = Self.makeKey(songID: songID, quality: quality)
        guard let entry = records[key] else { return }
        totalCachedBytes = max(0, totalCachedBytes - entry.fileSize)
        records[key] = nil
        try? fileManager.removeItem(at: fileURL(for: entry))
        saveIndex()
    }

    func setActivePlayback(songID: Int, quality: Int) async {
        await ensureReconciled()
        let key = Self.makeKey(songID: songID, quality: quality)
        if activePlaybackKey == key {
            // 清缓存后同 key 恢复播放：受保护文件继续保留，复位
            // clearRequested，后续歌曲可重新入缓存，不再卡死到
            // 切歌/停止才恢复（旧实现在此提前返回、永不复位）。
            clearRequested = false
            return
        }
        activePlaybackKey = key
        // 切到新曲：只保留当前曲一个待缓存任务。删掉非当前曲的
        // pending 并取消其在途下载（取消走 download 的 catch 清理
        // staging、不入索引）；当前曲自身的下载不动。
        pending.removeAll { $0.key != key }
        for (inFlightKey, task) in inFlight where inFlightKey != key {
            task.cancel()
        }
        if clearRequested {
            removeAllExceptActivePlayback()
            removePreservedOrphansExceptActivePlayback()
            clearRequested = false
        }
    }

    func clearActivePlayback() async {
        await ensureReconciled()
        activePlaybackKey = nil
        if clearRequested {
            removeAllExceptActivePlayback()
            removePreservedOrphansExceptActivePlayback()
            clearRequested = false
        }
    }

    func enqueue(songID: Int, audioURL: URL, quality: Int, priority: AudioCachePriority, expectedDuration: Double? = nil) async {
        await ensureReconciled()
        guard !clearRequested,
              let scheme = audioURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        // audioURL 只作下载地址与索引记录字段，不进缓存键（签名 URL 会过期变化）。
        let key = Self.makeKey(songID: songID, quality: quality)
        guard records[key] == nil,
              inFlight[key] == nil,
              !pending.contains(where: { $0.key == key }) else { return }
        // 按优先级插入正确位置，保证 processQueue 取出时无需再排序。
        let job = AudioCacheJob(
            key: key, songID: songID, audioURL: audioURL,
            quality: quality, priority: priority, enqueuedAt: Date(),
            expectedDuration: expectedDuration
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
            // 入队超约 15 分钟的地址接近签名过期（约 20 分钟），直接
            // 丢弃不发请求；下次真实播放会重新 enqueue 新地址。
            guard Date().timeIntervalSince(job.enqueuedAt) < 15 * 60 else { continue }
            // 下载包成独立 Task 保存句柄供按 key 取消；取消后
            // URLSession 下载抛错走 download 的 catch 清理。
            // 旧下载取消退出与新曲 enqueue 交错时，worker 循环复查
            // pending，不丢新任务、不重复起 worker。
            let task = Task { await self.download(job) }
            inFlight[job.key] = task
            await task.value
            inFlight[job.key] = nil
        }
        workerRunning = false
    }

    /// 下载大小估算：码率×预期时长留 5% 余量；时长未知按
    /// 5 分钟估算且不低于 10MB，只用于下载前腾空间判定，
    /// 落盘前仍按实际大小把关容量上限。
    private nonisolated static func estimatedBytes(for job: AudioCacheJob) -> Int64 {
        let bytesPerSecond = Int64(max(job.quality, 0)) / 8
        if let duration = job.expectedDuration, duration > 0,
           bytesPerSecond > 0 {
            return Int64(Double(bytesPerSecond) * duration * 1.05) + 1_048_576
        }
        return max(bytesPerSecond * 300, 10 * 1_048_576)
    }

    private func download(_ job: AudioCacheJob) async {
        // 先淘汰后下载：估算大小会超缓存上限、或磁盘可用空间
        // 放不下估算文件时，先删最久未播的缓存腾空间，
        // 避免下到一半磁盘满整曲作废。
        evictBeforeDownload(
            estimatedBytes: Self.estimatedBytes(for: job),
            excluding: job.key)
        var stagingURL: URL?
        do {
            let cap = min(Int64(256 << 20),
                          max(Int64(64 << 20),
                              Self.estimatedBytes(for: job) * 2))
            let (downloadURL, response) = try await CappedDownloader(
                maxBytes: cap).download(from: job.audioURL)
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
            // 保护标记在校验等待之前就落到 staging 上：校验
            // 期间文件已在缓存目录内，不能裸奔；move 到正式名
            // 时标记随文件走，正式文件一出生就带标记。
            Self.applyProtection(to: staging)
            defer {
                if let stagingURL { try? fileManager.removeItem(at: stagingURL) }
            }

            let incomingBytes = actualSize(at: staging)
            // 落盘入索引前校验内容：预期大小已知时须与实际一致，
            // 且文件须可播、时长大于 0。否则坏文件一旦入索引，
            // play() 每次优先播它、enqueue 又被已有记录挡住重下，
            // 该歌永久播不了。校验不过直接丢弃（defer 清 staging），
            // 该曲不缓存但仍可远程播。staging 与落盘后的 .audio
            // 同为无音频扩展名，靠 AVURLAsset 按内容嗅探格式，
            // 与实际播放缓存文件时的判定口径一致（此前传的
            // AVURLAssetOutOfBandMIMETypeKey 不是公开符号，编译不过）。
            guard incomingBytes > 0,
                  incomingBytes <= Self.maximumBytes,
                  response.expectedContentLength < 0
                    || response.expectedContentLength == incomingBytes,
                  !Task.isCancelled,
                  !clearRequested else { return }
            let asset = AVURLAsset(url: staging)
            let isPlayable = try await asset.load(.isPlayable)
            let duration = try await asset.load(.duration)
            // await 期间 actor 可重入，复查清理/取消状态再淘汰落盘。
            // 时长明显短于预期（试听片段/残缺文件）直接丢弃不入索引，
            // 作试听标记缺失时的兜底；未知预期时长放行。
            if let expected = job.expectedDuration, expected > 0,
               duration.seconds.isFinite,
               Self.isTooShort(actual: duration.seconds, expected: expected) {
                return
            }
            guard isPlayable,
                  duration.seconds.isFinite, duration.seconds > 0,
                  !Task.isCancelled,
                  !clearRequested,
                  records[job.key] == nil,
                  evictOldestFilesIfNeeded(for: incomingBytes, excluding: job.key) else { return }

            let fileName = "\(job.key).audio"
            let destination = directory.appendingPathComponent(fileName)
            if fileManager.fileExists(atPath: destination.path) {
                // 覆盖索引损坏保留的同名孤儿文件时先扣孤儿计数，
                // 避免同一文件在总量里重复计入。
                if !records.values.contains(where: { $0.fileName == fileName }) {
                    let orphanSize = actualSize(at: destination)
                    preservedOrphanBytes = max(0, preservedOrphanBytes - orphanSize)
                    totalCachedBytes = max(0, totalCachedBytes - orphanSize)
                }
                try fileManager.removeItem(at: destination)
            }
            // 定序：staging 标记复核 → move → destination 标记
            // 复核 → 才入索引（下方 records/saveIndex）。索引
            // 永远最后写，不会出现索引已指向无标记文件。
            Self.applyProtection(to: staging)
            try fileManager.moveItem(at: staging, to: destination)
            Self.applyProtection(to: destination)
            stagingURL = nil

            let finalSize = actualSize(at: destination)
            records[job.key] = AudioCacheEntry(
                key: job.key, songID: job.songID,
                audioURL: "", // 签名直链不落盘（从不读回）
                quality: job.quality, fileName: fileName,
                fileSize: finalSize, cachedAt: Date(),
                durationSeconds: duration.seconds,
                // 入队约等于起播时刻，作最近播放时间初值。
                lastPlayedAt: job.enqueuedAt
            )
            totalCachedBytes += finalSize
            saveIndex()
        } catch {
            AppLog.cache.error(
                "audio cache store failed: \(String(describing: type(of: error)), privacy: .public)")
            if let stagingURL { try? fileManager.removeItem(at: stagingURL) }
        }
    }

    /// 下载前按需淘汰：超缓存上限或磁盘可用空间不足时，
    /// 按最近播放最旧优先腾出估算大小。尽力而为，腾不够也
    /// 照常下载（落盘前按实际大小再把关），不因估算误杀。
    private func evictBeforeDownload(estimatedBytes: Int64, excluding key: String) {
        var required = totalCachedBytes + estimatedBytes - Self.maximumBytes
        let freeBytes = (try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        if let freeBytes, freeBytes < estimatedBytes {
            required = max(required, estimatedBytes - freeBytes)
        }
        guard required > 0 else { return }
        _ = evictOldestFilesIfNeeded(
            for: estimatedBytes, excluding: key,
            minimumRequiredBytes: required, bestEffort: true)
    }

    /// 使用增量计数器 totalCachedBytes 快速判断是否需要淘汰，
    /// 只有真正超限时才扫描全量文件；消除了每次下载都做全量磁盘 IO 的开销。
    /// minimumRequiredBytes 供下载前腾空间（磁盘可用空间不足时
    /// 即使未超缓存上限也要淘汰）；bestEffort 时腾不够也先删
    /// 能删的，落盘把关时则要求足额、不足放弃入缓存。
    private func evictOldestFilesIfNeeded(
        for incomingBytes: Int64, excluding key: String,
        minimumRequiredBytes: Int64 = 0, bestEffort: Bool = false
    ) -> Bool {
        guard totalCachedBytes + incomingBytes > Self.maximumBytes
                || minimumRequiredBytes > 0 else { return true }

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
        // 用精确值修正计数器（孤儿保留字节不丢）
        totalCachedBytes = verifiedTotal + preservedOrphanBytes

        let required = max(
            totalCachedBytes + incomingBytes - Self.maximumBytes,
            minimumRequiredBytes)
        guard required > 0 else {
            saveIndex()
            return true
        }

        // 淘汰按最近播放最旧优先；旧条目无 lastPlayedAt 回退落盘时间。
        let candidates = verified
            .filter { $0.key != key && $0.key != activePlaybackKey }
            .sorted {
                let lhs = $0.entry.lastPlayedAt ?? $0.entry.cachedAt
                let rhs = $1.entry.lastPlayedAt ?? $1.entry.cachedAt
                if lhs != rhs { return lhs < rhs }
                return $0.key < $1.key
            }

        let removable = candidates.reduce(Int64(0)) { $0 + $1.size }
        guard bestEffort || removable >= required else {
            saveIndex()
            return false
        }

        var evictedBytes: Int64 = 0
        for candidate in candidates where evictedBytes < required {
            try? fileManager.removeItem(at: fileURL(for: candidate.entry))
            records[candidate.key] = nil
            totalCachedBytes -= candidate.size
            evictedBytes += candidate.size
        }
        saveIndex()
        return evictedBytes >= required
    }

    /// 清理时保留当前正在播放的文件；该曲切走/停止后再释放受保护文件。
    func clear() async {
        await ensureReconciled()
        pending.removeAll()
        // 在途下载一并取消，避免清理后又把文件下回来入索引。
        for task in inFlight.values { task.cancel() }
        // 无正在播放文件需保护时不置 clearRequested：否则 enqueue
        // 被无谓挡住，要等下次切歌/停止才复位。
        clearRequested = activePlaybackKey != nil
        removeAllExceptActivePlayback()
        removePreservedOrphansExceptActivePlayback()
        saveIndex()
    }

    /// 删除索引损坏时保留的孤儿文件（正在播放的受保护文件除外，
    /// 含无记录但文件名与当前播放键约定的文件）；删净后解除
    /// 保留标记，恢复常规孤儿清理。无标记时直接返回。
    private func removePreservedOrphansExceptActivePlayback() {
        guard fileManager.fileExists(atPath: preservedOrphansFlagURL.path)
        else { return }
        var protectedNames = Set(records.values.map(\.fileName))
        if let activePlaybackKey {
            protectedNames.insert("\(activePlaybackKey).audio")
        }
        let files = (try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files
        where url.pathExtension == "audio"
            && !protectedNames.contains(url.lastPathComponent) {
            let size = actualSize(at: url)
            if (try? fileManager.removeItem(at: url)) != nil {
                preservedOrphanBytes = max(0, preservedOrphanBytes - size)
                totalCachedBytes = max(0, totalCachedBytes - size)
            }
        }
        if preservedOrphanBytes == 0 {
            try? fileManager.removeItem(at: preservedOrphansFlagURL)
        }
    }

    private func removeAllExceptActivePlayback() {
        for entry in Array(records.values) where entry.key != activePlaybackKey {
            totalCachedBytes -= entry.fileSize
            try? fileManager.removeItem(at: fileURL(for: entry))
            records[entry.key] = nil
        }
        saveIndex()
    }

}

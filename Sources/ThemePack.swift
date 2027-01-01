import SwiftUI
import UIKit
import CryptoKit
import ZIPFoundation
import ImageIO

// MARK: - 可下载主题皮肤包
//
// 佬的规矩:不能改变布局。主题只换皮肤层——背景素材/颜色/材质/
// 圆角/字体设计/图标粗细,主界面版式、封面轮播、按钮大小位置、
// 手势一律不动。默认主题=原纯黑,未下载/未切换时界面与原来一致。
//
// 包格式 v1:zip 内 theme.json + background.png + preview.png。
// 下载契约(oo 审查后上传,网关 /api/v1/themes/* 走 Uppcoder 主力):
//   GET {base}/api/v1/themes/index.json  -> [{id,name,version,size,sha256}]
//   GET {base}/api/v1/themes/<id>.zip
// base 沿用 BackendService.candidateBaseURLs(网关→旧主力→旧备用)。
// 下载后先校验 size + sha256,再解压;校验/解压失败不应用,
// 保持当前主题。解压防 zip-slip、限文件数与总大小,临时目录
// 校验通过后原子替换到 Application Support/BOBOThemes/<id>。

/// theme.json:全部字段可缺省,类型不对只丢该字段,坏值回默认。
struct ThemeManifest: Codable, Equatable, Sendable {
    var id: String?
    var name: String?
    var version: Int?
    /// 背景图文件名(包内相对名,只认 basename)。
    var background: String?
    /// 竖屏/横屏专用背景(可缺省,缺省回 background)。
    var backgroundPortrait: String?
    var backgroundLandscape: String?
    /// 状态栏样式:dark=深色字(浅色背景)/light=白色字,可缺省按背景明暗自动。
    var statusBarStyle: String?
    /// 背景动画:snow=飘落雪花,可缺省;未知值忽略(静态背景,不崩)。
    var animation: String?
    var preview: String?
    var backgroundColor: String?
    var backgroundGradient: [String]?
    var foregroundColor: String?
    var accentColor: String?
    var lyricHighlightColor: String?
    var barBackgroundColor: String?
    var barBorderColor: String?
    var barGlowColor: String?
    var playButtonBackgroundColor: String?
    var playButtonIconColor: String?
    var progressColor: String?
    var coverCornerRadius: Double?
    var barCornerRadius: Double?
    /// default / rounded / serif / monospaced,未知值回 default。
    var fontDesign: String?
    /// light / regular / medium / semibold / bold,未知值回原图标粗细。
    var iconWeight: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id) ?? nil
        name = try? c.decodeIfPresent(String.self, forKey: .name) ?? nil
        version = try? c.decodeIfPresent(Int.self, forKey: .version) ?? nil
        background = try? c.decodeIfPresent(String.self, forKey: .background) ?? nil
        backgroundPortrait = try? c.decodeIfPresent(String.self, forKey: .backgroundPortrait) ?? nil
        backgroundLandscape = try? c.decodeIfPresent(String.self, forKey: .backgroundLandscape) ?? nil
        statusBarStyle = try? c.decodeIfPresent(String.self, forKey: .statusBarStyle) ?? nil
        animation = try? c.decodeIfPresent(String.self, forKey: .animation) ?? nil
        preview = try? c.decodeIfPresent(String.self, forKey: .preview) ?? nil
        backgroundColor = try? c.decodeIfPresent(String.self, forKey: .backgroundColor) ?? nil
        backgroundGradient = try? c.decodeIfPresent([String].self, forKey: .backgroundGradient) ?? nil
        foregroundColor = try? c.decodeIfPresent(String.self, forKey: .foregroundColor) ?? nil
        accentColor = try? c.decodeIfPresent(String.self, forKey: .accentColor) ?? nil
        lyricHighlightColor = try? c.decodeIfPresent(String.self, forKey: .lyricHighlightColor) ?? nil
        barBackgroundColor = try? c.decodeIfPresent(String.self, forKey: .barBackgroundColor) ?? nil
        barBorderColor = try? c.decodeIfPresent(String.self, forKey: .barBorderColor) ?? nil
        barGlowColor = try? c.decodeIfPresent(String.self, forKey: .barGlowColor) ?? nil
        playButtonBackgroundColor = try? c.decodeIfPresent(String.self, forKey: .playButtonBackgroundColor) ?? nil
        playButtonIconColor = try? c.decodeIfPresent(String.self, forKey: .playButtonIconColor) ?? nil
        progressColor = try? c.decodeIfPresent(String.self, forKey: .progressColor) ?? nil
        coverCornerRadius = try? c.decodeIfPresent(Double.self, forKey: .coverCornerRadius) ?? nil
        barCornerRadius = try? c.decodeIfPresent(Double.self, forKey: .barCornerRadius) ?? nil
        fontDesign = try? c.decodeIfPresent(String.self, forKey: .fontDesign) ?? nil
        iconWeight = try? c.decodeIfPresent(String.self, forKey: .iconWeight) ?? nil
    }
}

/// index.json 每项:下载前拿 size/sha256,下完先校验再解压。
struct ThemeIndexEntry: Codable, Equatable, Sendable {
    var id: String
    var name: String?
    var version: Int?
    var size: Int64?
    var sha256: String?
}

/// 主题背景动画。未知/缺省一律 none,旧包行为不变。
enum ThemeAnimation: Equatable, Sendable {
    case none
    case snow
}

/// 解析后的主题插槽。默认主题所有值与原界面一致。
struct ResolvedTheme {
    var id: String
    var name: String
    var version: Int
    var isDefault: Bool
    var backgroundColor: Color
    var backgroundGradient: [Color]
    var backgroundImage: UIImage?
    var backgroundPortraitImage: UIImage?
    var backgroundLandscapeImage: UIImage?
    /// 浅色背景:状态栏用深色字,暗角/压暗/倒影按浅底适配。
    var isLightBackground: Bool
    /// 背景动画(只在背景层内,不参与布局、不拦截触摸)。
    var animation: ThemeAnimation
    var foreground: Color
    var accent: Color
    var lyricHighlight: Color
    var barBackground: Color?
    var barBorder: Color?
    var barGlow: Color?
    var playBackground: Color?
    var playIcon: Color
    /// nil = 沿用服务器下发强调色(原行为)。
    var progress: Color?
    var coverCornerRadius: CGFloat
    var barCornerRadius: CGFloat?
    var fontDesign: Font.Design
    /// nil = 沿用各图标原粗细(原行为)。
    var iconWeight: Font.Weight?

    static let pureBlack = ResolvedTheme(
        id: "default", name: "默认纯黑", version: 0, isDefault: true,
        backgroundColor: .black, backgroundGradient: [],
        backgroundImage: nil, backgroundPortraitImage: nil,
        backgroundLandscapeImage: nil, isLightBackground: false,
        animation: .none,
        foreground: .white, accent: .white,
        lyricHighlight: .white, barBackground: nil, barBorder: nil,
        barGlow: nil, playBackground: nil, playIcon: .white,
        progress: nil, coverCornerRadius: 12, barCornerRadius: nil,
        fontDesign: .default, iconWeight: nil)

    func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: fontDesign)
    }
}

struct ThemeCatalogEntry: Identifiable {
    let id: String
    let name: String
    /// 设置列表里的色卡(未下载时也看得出是什么主题)。
    let swatch: [Color]
}

enum ThemeCatalog {
    // 佬 2026-12-31 定:其他主题全部删掉,只留冬日雪夜
    // (加内置默认纯黑)。
    static let entries: [ThemeCatalogEntry] = [
        ThemeCatalogEntry(id: "snow-night", name: "冬日雪夜",
                          swatch: [.black, .white]),
    ]
}

enum ThemePackError: LocalizedError {
    case indexUnavailable
    case notInIndex
    case downloadFailed
    case sizeMismatch
    case checksumMismatch
    case unsafeArchive
    case invalidManifest
    case cancelled

    var errorDescription: String? {
        switch self {
        case .indexUnavailable: return "主题列表获取失败，检查网络后重试"
        case .notInIndex: return "服务器上还没有这个主题包"
        case .downloadFailed: return "主题包下载失败，检查网络后重试"
        case .sizeMismatch, .checksumMismatch:
            return "主题包校验失败，未应用，当前主题保持不变"
        case .unsafeArchive:
            return "主题包解压失败，未应用，当前主题保持不变"
        case .invalidManifest:
            return "主题包清单不合法，未应用，当前主题保持不变"
        case .cancelled: return "已取消下载"
        }
    }
}

/// 纯逻辑校验/解析:nonisolated,可离线测,不碰 UI 状态。
enum ThemePackValidator {
    static let maxZipBytes: Int64 = 20 * 1024 * 1024
    static let maxEntries = 32
    static let maxUncompressedBytes: UInt64 = 40 * 1024 * 1024
    static let allowedExtensions: Set<String> = ["json", "png", "jpg", "jpeg"]

    /// zip-slip 防护:拒绝绝对路径、..、反斜杠、空段与盘符。
    nonisolated static func isSafeEntryPath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
              !path.contains(":") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        for (index, part) in parts.enumerated() {
            if part == ".." || part == "." { return false }
            // 只有目录条目末尾允许一个空段(以 / 结尾)。
            if part.isEmpty && index != parts.count - 1 { return false }
        }
        return true
    }

    nonisolated static func isValidThemeID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.allSatisfy {
            $0.isLowercase || $0.isNumber || $0 == "-" || $0 == "_"
        }
    }

    nonisolated static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 校验大小与 sha256(index 下发的期望值)。期望缺失即拒绝应用。
    nonisolated static func verify(data: Data, entry: ThemeIndexEntry) throws {
        guard Int64(data.count) <= maxZipBytes else {
            throw ThemePackError.sizeMismatch
        }
        if let size = entry.size, size > 0, Int64(data.count) != size {
            throw ThemePackError.sizeMismatch
        }
        guard let expected = entry.sha256?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(), expected.count == 64,
              sha256Hex(of: data) == expected else {
            throw ThemePackError.checksumMismatch
        }
    }

    /// 解压到临时目录并校验结构,返回 manifest。
    /// 任一环节不合法整包拒绝,不动已安装主题。
    nonisolated static func unzipAndValidate(
        zipData: Data, expectedID: String, stagingDir: URL
    ) throws -> ThemeManifest {
        let fm = FileManager.default
        try? fm.removeItem(at: stagingDir)
        try fm.createDirectory(at: stagingDir,
                               withIntermediateDirectories: true)
        let zipURL = stagingDir.appendingPathComponent("pack.zip")
        try zipData.write(to: zipURL, options: .atomic)
        defer { try? fm.removeItem(at: zipURL) }

        let archive: Archive
        do {
            archive = try Archive(url: zipURL, accessMode: .read)
        } catch {
            throw ThemePackError.unsafeArchive
        }
        var entryCount = 0
        var totalBytes: UInt64 = 0
        // 规范化 staging 根目录:真机临时目录在 /var/... 下,
        // standardizedFileURL 对已存在目录与尚不存在的目标文件
        // 可能一个解析成 /private/var/...、一个保留 /var/...,
        // 直接做字符串前缀比对会把合法条目误拒。故两边都先
        // resolvingSymlinksInPath 再按路径组件比对。
        let stagingComponents = stagingDir
            .resolvingSymlinksInPath().standardizedFileURL.pathComponents
        for entry in archive {
            entryCount += 1
            guard entryCount <= maxEntries,
                  isSafeEntryPath(entry.path),
                  entry.type != .symlink else {
                throw ThemePackError.unsafeArchive
            }
            if entry.type == .directory { continue }
            let ext = (entry.path as NSString).pathExtension.lowercased()
            guard allowedExtensions.contains(ext) else {
                throw ThemePackError.unsafeArchive
            }
            totalBytes += entry.uncompressedSize
            guard totalBytes <= maxUncompressedBytes else {
                throw ThemePackError.unsafeArchive
            }
            let dest = stagingDir.appendingPathComponent(entry.path)
            let parent = dest.deletingLastPathComponent()
            try fm.createDirectory(
                at: parent, withIntermediateDirectories: true)
            // 父目录已真实存在,先解析其符号链接再拼文件名,
            // 与 staging 根目录同口径规范化后做组件级前缀校验。
            // isSafeEntryPath 已拒绝 ..、.、绝对路径与反斜杠,
            // 这里再兜底防符号链接穿越,防护强度不降。
            let destComponents = parent.resolvingSymlinksInPath()
                .standardizedFileURL
                .appendingPathComponent(dest.lastPathComponent)
                .pathComponents
            guard destComponents.count > stagingComponents.count,
                  Array(destComponents.prefix(stagingComponents.count))
                    == stagingComponents else {
                throw ThemePackError.unsafeArchive
            }
            // 目标已存在且是符号链接时拒绝,防 extract 跟随链接写出。
            if let values = try? dest.resourceValues(
                forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw ThemePackError.unsafeArchive
            }
            do {
                _ = try archive.extract(entry, to: dest)
            } catch {
                throw ThemePackError.unsafeArchive
            }
        }
        return try loadManifest(in: stagingDir, expectedID: expectedID)
    }

    nonisolated static func loadManifest(
        in dir: URL, expectedID: String
    ) throws -> ThemeManifest {
        let url = dir.appendingPathComponent("theme.json")
        guard let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(
                ThemeManifest.self, from: data),
              manifest.id == expectedID,
              isValidThemeID(expectedID) else {
            throw ThemePackError.invalidManifest
        }
        // 背景图若声明了就必须真实存在(只认 basename,防穿越)。
        for declared in [manifest.background, manifest.backgroundPortrait,
                         manifest.backgroundLandscape] {
            guard let declared, !declared.isEmpty else { continue }
            let name = (declared as NSString).lastPathComponent
            guard FileManager.default.fileExists(
                atPath: dir.appendingPathComponent(name).path) else {
                throw ThemePackError.invalidManifest
            }
        }
        return manifest
    }

    /// hex 颜色相对亮度 0...1,坏值回 0(按深色处理)。
    nonisolated static func luminance(ofHex hex: String?) -> Double {
        guard let normalized = RemoteConfig.normalizedHex(hex) else {
            return 0
        }
        var value: UInt64 = 0
        Scanner(string: String(normalized.dropFirst()))
            .scanHexInt64(&value)
        let r, g, b: Double
        if normalized.count == 9 {
            r = Double((value >> 24) & 0xFF) / 255
            g = Double((value >> 16) & 0xFF) / 255
            b = Double((value >> 8) & 0xFF) / 255
        } else if normalized.count == 4 {
            r = Double((value >> 8) & 0xF) / 15
            g = Double((value >> 4) & 0xF) / 15
            b = Double(value & 0xF) / 15
        } else if normalized.count == 7 {
            r = Double((value >> 16) & 0xFF) / 255
            g = Double((value >> 8) & 0xFF) / 255
            b = Double(value & 0xFF) / 255
        } else {
            return 0
        }
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /// 主题颜色按包里写的透明度原样生效:minAlpha 0,不套
    /// normalizedHex 默认下限 0x80(那是给远程配置强调色防消失的,
    /// 其调用方都显式传下限,不受此改动影响)。此前 12% 白
    /// #FFFFFF1F 被抬到 50% 白,雪夜播放栏变灰白不透明胶囊。
    nonisolated static func color(_ hex: String?) -> Color? {
        guard let normalized = RemoteConfig.normalizedHex(
            hex, minAlpha: 0) else {
            return nil
        }
        return Color(hex: normalized)
    }

    nonisolated static func clampedRadius(
        _ value: Double?, fallback: CGFloat, max limit: CGFloat
    ) -> CGFloat {
        guard let value, value.isFinite else { return fallback }
        return min(max(CGFloat(value), 0), limit)
    }

    nonisolated static func fontDesign(_ raw: String?) -> Font.Design {
        switch (raw ?? "").lowercased() {
        case "rounded": return .rounded
        case "serif": return .serif
        case "monospaced": return .monospaced
        default: return .default
        }
    }

    nonisolated static func iconWeight(_ raw: String?) -> Font.Weight? {
        switch (raw ?? "").lowercased() {
        case "light": return .light
        case "regular": return .regular
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        default: return nil
        }
    }
}

/// 带进度的下载器:delegate 回调在 URLSession 队列,
/// 进度闭包自行跳回 MainActor;完成文件同步搬到临时路径。
final class ThemeDownloadHelper: NSObject, URLSessionDownloadDelegate,
    @unchecked Sendable {
    private var continuation: CheckedContinuation<URL, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func download(from url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let session = URLSession(configuration: .default,
                                     delegate: self, delegateQueue: nil)
            self.session = session
            var request = URLRequest(url: url)
            request.timeoutInterval = 60
            request.cachePolicy = .reloadIgnoringLocalCacheData
            // 防边缘/CDN 负缓存:上传前请求过的 404 不能被缓存住。
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            let task = session.downloadTask(with: request)
            self.task = task
            task.resume()
        }
    }

    func cancel() {
        task?.cancel()
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        // 下载中截断：超包上限立刻取消，不等下完填磁盘/内存。
        if totalBytesWritten > ThemePackValidator.maxZipBytes
            || totalBytesExpectedToWrite
                > ThemePackValidator.maxZipBytes {
            downloadTask.cancel()
            finish(.failure(ThemePackError.sizeMismatch))
            return
        }
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten)
                   / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse,
           http.statusCode != 200
            || !(http.url.map(ThemeManager.isAllowedThemeURL) ?? false) {
            finish(.failure(ThemePackError.downloadFailed))
            return
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("bobo-theme-\(UUID().uuidString).zip")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            finish(.success(dest))
        } catch {
            finish(.failure(ThemePackError.downloadFailed))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 重定向终点必须仍在主题白名单内，否则不跟随。
        completionHandler(request.url.map(
            ThemeManager.isAllowedThemeURL) == true ? request : nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled {
            finish(.failure(ThemePackError.cancelled))
        } else {
            finish(.failure(ThemePackError.downloadFailed))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard let cont = continuation else { return }
        continuation = nil
        session?.finishTasksAndInvalidate()
        cont.resume(with: result)
    }
}

/// 下载进度独立状态:进度高频变化只重绘下载行,不牵连
/// 观察 ThemeManager 的整页(主界面/设置列表)。
@MainActor
final class ThemeDownloadProgress: ObservableObject {
    @Published private(set) var value: Double = 0
    func set(_ newValue: Double) {
        // 按 1% 步进发布,避免每个字节回调都触发重绘。
        let stepped = (newValue * 100).rounded() / 100
        if stepped != value { value = stepped }
    }
    func reset() { value = 0 }
}

@MainActor
final class ThemeManager: ObservableObject {
    static let shared = ThemeManager()

    @Published private(set) var current: ResolvedTheme = .pureBlack
    /// 已安装主题 id -> version。
    @Published private(set) var installedVersions: [String: Int] = [:]
    /// 服务器 index 里各主题的最新 version(拉不到为空)。
    @Published private(set) var remoteVersions: [String: Int] = [:]
    @Published private(set) var downloadingID: String?
    let downloadProgressState = ThemeDownloadProgress()
    @Published var statusMessage: String?

    private var activeDownloader: ThemeDownloadHelper?
    private static let selectedKey = "bobo_selected_theme_id"

    private var themesRoot: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("BOBOThemes", isDirectory: true)
    }

    private func themeDir(_ id: String) -> URL {
        themesRoot.appendingPathComponent(id, isDirectory: true)
    }

    private init() {
        // 已删主题的本地包一并清掉,不留残留。
        let keep = Set(ThemeCatalog.entries.map(\.id))
        if let dirs = try? FileManager.default.contentsOfDirectory(
            at: themesRoot, includingPropertiesForKeys: nil) {
            for dir in dirs where !keep.contains(dir.lastPathComponent) {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        refreshInstalled()
        // 已选主题包损坏/丢失自动回默认,不让坏包锁死界面。
        if let selected = UserDefaults.standard
            .string(forKey: Self.selectedKey), selected != "default",
           ThemeCatalog.entries.contains(where: { $0.id == selected }) {
            if !applyInstalled(id: selected) {
                UserDefaults.standard.removeObject(forKey: Self.selectedKey)
                current = .pureBlack
            }
        } else if let selected = UserDefaults.standard
            .string(forKey: Self.selectedKey), selected != "default" {
            // 当前主题已被删:回默认纯黑。
            UserDefaults.standard.removeObject(forKey: Self.selectedKey)
            current = .pureBlack
        }
    }

    func refreshInstalled() {
        var versions: [String: Int] = [:]
        for entry in ThemeCatalog.entries {
            if let manifest = try? ThemePackValidator.loadManifest(
                in: themeDir(entry.id), expectedID: entry.id) {
                versions[entry.id] = manifest.version ?? 1
            }
        }
        installedVersions = versions
    }

    func isInstalled(_ id: String) -> Bool {
        installedVersions[id] != nil
    }

    func hasUpdate(_ id: String) -> Bool {
        guard let installed = installedVersions[id],
              let remote = remoteVersions[id] else { return false }
        return remote > installed
    }

    func applyDefault() {
        current = .pureBlack
        UserDefaults.standard.set("default", forKey: Self.selectedKey)
        statusMessage = nil
    }

    @discardableResult
    func applyInstalled(id: String) -> Bool {
        guard let manifest = try? ThemePackValidator.loadManifest(
            in: themeDir(id), expectedID: id) else { return false }
        current = resolve(manifest: manifest, dir: themeDir(id))
        UserDefaults.standard.set(id, forKey: Self.selectedKey)
        statusMessage = nil
        return true
    }

    func delete(id: String) {
        try? FileManager.default.removeItem(at: themeDir(id))
        installedVersions[id] = nil
        if current.id == id {
            applyDefault()
        }
    }

    func cancelDownload() {
        activeDownloader?.cancel()
    }

    /// 打开主题区块时拉 index:成功清掉旧错误提示(例如上传前点
    /// 下载留下的红字,不能一直挂着误导成仍失败);失败给出当前
    /// 真实状态,不静默保留旧提示。下载进行中不覆盖其状态。
    func refreshRemoteVersions() async {
        if let (_, entries) = await fetchIndex() {
            var versions: [String: Int] = [:]
            for entry in entries {
                versions[entry.id] = entry.version ?? 1
            }
            remoteVersions = versions
            if downloadingID == nil {
                statusMessage = nil
            }
        } else if downloadingID == nil {
            statusMessage = ThemePackError.indexUnavailable
                .errorDescription
        }
    }

    /// 主题请求固定域名白名单（字面量钉死，不从候选配置派生）：
    /// index 与 zip 同源时 sha256 只防损坏，白名单+重定向拦截
    /// 至少保证包只能来自自有三条线路。真正的防篡改需后端离线
    /// 私钥签名（oo 配套），App 侧不假装已解决。
    nonisolated static let allowedThemeHosts: Set<String> = [
        "ihor.cc.cd",
        "vyjemfb8-express-my-first-app.apps-5.websson.cloud",
        "8787-agrjzewqxkuglos75h7emni7o4.instabox.tech",
    ]

    nonisolated static let guardedSession = GuardedSession(
        configuration: .default
    ) { _, to in isAllowedThemeURL(to) }

    nonisolated static func isAllowedThemeURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && allowedThemeHosts.contains(url.host?.lowercased() ?? "")
            && url.path.hasPrefix("/api/v1/themes/")
    }

    /// 下载 -> 校验 sha256 -> 解压校验 -> 原子替换 -> 应用。
    /// 任一失败保持当前主题,只在设置页提示。
    func downloadAndApply(id: String) async {
        guard downloadingID == nil,
              ThemePackValidator.isValidThemeID(id) else { return }
        downloadingID = id
        downloadProgressState.reset()
        statusMessage = nil
        defer {
            downloadingID = nil
            activeDownloader = nil
        }
        // 错误按阶段取最真实的一条:任一线路 index 成功后,后续
        // 下载/校验失败不能被最后一条备用线路的 index 404 覆盖成
        // 「列表获取失败」。优先级:下载/校验 > 包不在列表 > 列表拉不到。
        var bestError: Error = ThemePackError.indexUnavailable
        func record(_ error: Error) {
            func priority(_ e: Error) -> Int {
                guard let packError = e as? ThemePackError else { return 3 }
                switch packError {
                case .indexUnavailable: return 1
                case .notInIndex: return 2
                default: return 3
                }
            }
            if priority(error) >= priority(bestError) {
                bestError = error
            }
        }
        for base in BackendService.candidateBaseURLs {
            do {
                let entries = try await fetchIndex(from: base)
                guard let entry = entries.first(where: { $0.id == id })
                else { throw ThemePackError.notInIndex }
                // 防降级：不许用旧版本包覆盖已装新版。
                if let installed = installedVersions[id],
                   (entry.version ?? 1) < installed {
                    throw ThemePackError.checksumMismatch
                }
                let zipURL = Self.cacheBustedURL(
                    base.appendingPathComponent(
                        "api/v1/themes/\(id).zip"))
                let helper = ThemeDownloadHelper { [weak self] progress in
                    Task { @MainActor in
                        self?.downloadProgressState.set(progress)
                    }
                }
                activeDownloader = helper
                let fileURL = try await helper.download(from: zipURL)
                defer { try? FileManager.default.removeItem(at: fileURL) }
                let staging = FileManager.default.temporaryDirectory
                    .appendingPathComponent(
                        "bobo-theme-staging-\(UUID().uuidString)",
                        isDirectory: true)
                // 校验+解压放后台,不阻塞播放与界面。
                let manifest = try await Task.detached(
                    priority: .userInitiated
                ) {
                    let data = try Data(contentsOf: fileURL)
                    try ThemePackValidator.verify(data: data, entry: entry)
                    return try ThemePackValidator.unzipAndValidate(
                        zipData: data, expectedID: id, stagingDir: staging)
                }.value
                try installStaging(staging, id: id)
                installedVersions[id] = manifest.version ?? 1
                remoteVersions[id] = entry.version ?? manifest.version ?? 1
                applyInstalled(id: id)
                return
            } catch let error as ThemePackError
                where error == .cancelled {
                statusMessage = error.errorDescription
                return
            } catch {
                AppLog.theme.error(
                    "theme download/install failed: \(String(describing: type(of: error)), privacy: .public)")
                record(error)
                continue
            }
        }
        statusMessage = (bestError as? ThemePackError)?.errorDescription
            ?? ThemePackError.downloadFailed.errorDescription
    }

    private func installStaging(_ staging: URL, id: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: themesRoot,
                               withIntermediateDirectories: true)
        PersistentLibraryCache.excludeFromBackup(themesRoot)
        let dest = themeDir(id)
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: dest)
        }
    }

    private func fetchIndex() async -> (URL, [ThemeIndexEntry])? {
        for base in BackendService.candidateBaseURLs {
            if let entries = try? await fetchIndex(from: base) {
                return (base, entries)
            }
        }
        return nil
    }

    /// 给主题请求加时间戳查询参数,绕开边缘/CDN 对旧 404 的负缓存
    /// (服务器 Cache-Control: max-age=300,上传前请求过可能被缓存)。
    nonisolated static func cacheBustedURL(_ url: URL) -> URL {
        guard var components = URLComponents(
            url: url, resolvingAgainstBaseURL: false) else { return url }
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        components.queryItems = [URLQueryItem(name: "t",
                                              value: String(stamp))]
        return components.url ?? url
    }

    private func fetchIndex(from base: URL) async throws
        -> [ThemeIndexEntry] {
        var request = URLRequest(
            url: Self.cacheBustedURL(
                base.appendingPathComponent(
                    "api/v1/themes/index.json")))
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        let (data, response) = try await Self.guardedSession.data(
            for: request, maxBytes: 256 << 10)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let finalURL = response.url,
              Self.isAllowedThemeURL(finalURL) else {
            throw ThemePackError.indexUnavailable
        }
        if let entries = try? JSONDecoder().decode(
            [ThemeIndexEntry].self, from: data) {
            return entries
        }
        struct Wrapper: Decodable { var themes: [ThemeIndexEntry] }
        if let wrapper = try? JSONDecoder().decode(
            Wrapper.self, from: data) {
            return wrapper.themes
        }
        throw ThemePackError.indexUnavailable
    }

    private func resolve(manifest: ThemeManifest, dir: URL)
        -> ResolvedTheme {
        let v = ThemePackValidator.self
        var imageCache: [String: UIImage] = [:]
        func loadImage(_ declared: String?) -> UIImage? {
            guard let declared, !declared.isEmpty else { return nil }
            let name = (declared as NSString).lastPathComponent
            if let hit = imageCache[name] { return hit }
            // 降采样到 2048 长边：不限像素的背景图整张解码可达
            // 数百 MB，三张常驻必爆内存；全屏展示 2048 足够。
            let url = dir.appendingPathComponent(name)
            guard let source = CGImageSourceCreateWithURL(
                    url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(
                    source, 0, options as CFDictionary)
            else { return nil }
            let image = UIImage(cgImage: cg)
            imageCache[name] = image
            return image
        }
        let image = loadImage(manifest.background)
        let portraitImage = loadImage(manifest.backgroundPortrait)
        let landscapeImage = loadImage(manifest.backgroundLandscape)
        // 浅色判定:包声明优先,否则按背景色亮度自动。
        let isLight: Bool
        switch (manifest.statusBarStyle ?? "").lowercased() {
        case "dark": isLight = true
        case "light": isLight = false
        default:
            isLight = ThemePackValidator.luminance(
                ofHex: manifest.backgroundColor) > 0.6
        }
        let gradient = (manifest.backgroundGradient ?? [])
            .prefix(4).compactMap { v.color($0) }
        let accent = v.color(manifest.accentColor) ?? .white
        return ResolvedTheme(
            id: manifest.id ?? "default",
            name: manifest.name ?? "主题",
            version: manifest.version ?? 1,
            isDefault: false,
            backgroundColor: v.color(manifest.backgroundColor) ?? .black,
            backgroundGradient: gradient,
            backgroundImage: image,
            backgroundPortraitImage: portraitImage,
            backgroundLandscapeImage: landscapeImage,
            isLightBackground: isLight,
            // 动画容错:只认 snow,其余(未知/缺省/类型不对)静态。
            animation: (manifest.animation ?? "").lowercased() == "snow"
                ? .snow : .none,
            foreground: v.color(manifest.foregroundColor) ?? .white,
            accent: accent,
            lyricHighlight: v.color(manifest.lyricHighlightColor) ?? accent,
            // 播放栏皮肤槽位按包里字段正常应用(佬拍板不要锁死,
            // 以后主题仍可改播放栏);雪夜包已由 oo 在服务器删掉
            // 这些字段恢复原样。颜色透明度解析 bug 已在
            // ThemePackValidator.color 修(minAlpha 0 原样生效)。
            barBackground: v.color(manifest.barBackgroundColor),
            barBorder: v.color(manifest.barBorderColor),
            barGlow: v.color(manifest.barGlowColor),
            playBackground: v.color(manifest.playButtonBackgroundColor),
            playIcon: v.color(manifest.playButtonIconColor) ?? .white,
            progress: v.color(manifest.progressColor) ?? accent,
            // 审计撤回(佬:不准改变布局/样式):主题只换背景/
            // 颜色/材质,封面与播放栏圆角、字体设计、图标粗细
            // 一律恢复原值,包里写了也不应用。
            coverCornerRadius: 12,
            barCornerRadius: nil,
            fontDesign: .default,
            iconWeight: nil)
    }
}

/// 主界面背景:默认纯黑与原来完全一致;主题时背景图/渐变,
/// 不加动态模糊,切换只换参数不重建轮播。雪花不在背景层,
/// 见 ThemeSnowOverlayView(从封面表面飘过)。
struct ThemeBackgroundView: View {
    @ObservedObject private var manager = ThemeManager.shared

    var body: some View {
        let theme = manager.current
        // 背景必须锁死在容器尺寸内:scaledToFill 图片若不给固定
        // frame,会把根 ZStack 撑得比屏幕大,轮播/播放栏被整体
        // 推移甚至裁出屏幕(真机竖横屏位置都变)。GeometryReader
        // + 显式 frame 后背景只填充、不参与布局尺寸计算。
        GeometryReader { geo in
            ZStack {
                if theme.isDefault {
                    Color.black
                } else if theme.backgroundGradient.count >= 2 {
                    LinearGradient(colors: theme.backgroundGradient,
                                   startPoint: .topLeading,
                                   endPoint: .bottomTrailing)
                } else {
                    theme.backgroundColor
                }
                if !theme.isDefault, let image = image(for: geo.size) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width,
                               height: geo.size.height)
                        .clipped()
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    /// 竖屏优先竖图、横屏优先横图,缺省回通用背景图。
    private func image(for size: CGSize) -> UIImage? {
        let theme = manager.current
        if size.height >= size.width {
            return theme.backgroundPortraitImage ?? theme.backgroundImage
        }
        return theme.backgroundLandscapeImage ?? theme.backgroundImage
    }
}

/// 雪花覆盖层(佬定:从封面和播放栏表面飘过):盖在轮播与
/// 播放栏之上,不拦截触摸,不参与布局。歌词时继续飘(佬定);
/// sheet 遮挡时由调用方 paused 停帧省电。
struct ThemeSnowOverlayView: View {
    var paused: Bool = false
    @ObservedObject private var manager = ThemeManager.shared

    var body: some View {
        if manager.current.animation == .snow {
            GeometryReader { geo in
                SnowfallView(paused: paused)
                    .frame(width: geo.size.width,
                           height: geo.size.height)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }
}

/// 飘落雪花(冬日雪夜):规则六角晶体雪花 ❄️,Canvas 一次
/// 画完,30fps 上限,位置由时间确定性推算(无状态、无定时器
/// 累积误差)。轨迹不规则:每片自己的漂移方向(有的向左、
/// 有的向右、中途慢慢变向,不统一往一个方向),下落忽快
/// 忽慢,还会慢慢打转。速度/密度由设置页系统滑杆调,
/// @AppStorage 保存、重启保持。暂停、系统减少动态效果或
/// App 非活跃时停帧,只留静止雪花。
struct SnowfallView: View {
    var paused: Bool = false
    @AppStorage("bobo_snow_speed") private var speedMul: Double = 1.0
    @AppStorage("bobo_snow_density") private var density: Double = 80
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// 低电量模式降到 15fps(样子不变,只是帧率减半省电);
    /// 监听系统通知,开关低电量即时生效。
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        let count = min(200, max(20, Int(density.rounded())))
        let speed = min(2.5, max(0.3, speedMul))
        TimelineView(.animation(
            minimumInterval: lowPower ? 1.0 / 15.0 : 1.0 / 30.0,
            paused: paused || reduceMotion || scenePhase != .active
        )) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                for i in 0..<count {
                    drawFlake(i, t: t, speed: speed,
                              size: size, in: &context)
                }
            }
        }
        .allowsHitTesting(false)
        .onReceive(NotificationCenter.default.publisher(
            for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    /// 每片雪的确定性参数只算一次(200 片上限预计算),
    /// 每帧不再重算种子/深度/半径/分叉数。
    private struct FlakeParams {
        let seedX, seedY, depth, seedA, seedB, seedC: Double
        let radius: Double
        let branches: Int
    }
    private static let flakeParams: [FlakeParams] = (0..<200).map { i in
        let seedC = frac(Double(i + 1) * 0.7320508076)
        let depth = frac(Double(i + 1) * 0.3819660113)
        return FlakeParams(
            seedX: frac(Double(i + 1) * 0.7548776662),
            seedY: frac(Double(i + 1) * 0.5698402909),
            depth: depth,
            seedA: frac(Double(i + 1) * 0.6180339887),
            seedB: frac(Double(i + 1) * 0.4142135624),
            seedC: seedC,
            radius: (2.5 + 7.5 * depth) * (0.75 + 0.5 * seedC),
            branches: seedC < 0.5 ? 2 : 3)
    }
    /// 单位半径雪花路径只建两份(分叉 2/3),每帧缩放复用,
    /// 不再为每片每帧重建六臂分叉 Path。
    private static let unitPath2 = flakePath(radius: 1, branches: 2)
    private static let unitPath3 = flakePath(radius: 1, branches: 3)

    private func drawFlake(_ i: Int, t: Double, speed: Double,
                           size: CGSize,
                           in context: inout GraphicsContext) {
        let f = Self.flakeParams[i]
        let seedX = f.seedX, seedY = f.seedY, depth = f.depth
        let seedA = f.seedA, seedB = f.seedB, seedC = f.seedC

        // 下落:基础速度随深度分层,叠加周期变化忽快忽慢。
        let fallSpeed = (0.035 + 0.04 * depth) * speed
        let wobblePhase = seedA * 6.2832
        let yFrac = Self.frac(
            seedY + t * fallSpeed
            + 0.012 * sin(t * (0.5 + 0.6 * seedB) + wobblePhase))
        let y = yFrac * (size.height + 48) - 24

        // 横向:每片自己的漂移方向与幅度,随时间慢慢变向;
        // 再叠两层摆动。没有全局风向,不会一起往一边飘。
        let driftAmp = (seedB - 0.5) * 140
        let drift = driftAmp
            * sin(t * (0.05 + 0.08 * seedC) + seedC * 6.2832)
        let sway = sin(t * (0.4 + 0.5 * seedA) + Double(i) * 1.7)
            * (8 + 18 * depth)
            + sin(t * (1.1 + 0.9 * seedC) + seedA * 12.566)
            * (3 + 6 * depth)
        var x = seedX * size.width + drift + sway
        x = x.truncatingRemainder(dividingBy: size.width + 48)
        if x < -24 { x += size.width + 48 }

        // 规则六角晶体:大小/透明度随深度,慢慢打转。
        let radius = f.radius
        let rotation = seedA * 3.1416
            + t * (seedB - 0.5) * 0.9 * speed
            + 0.3 * sin(t * 0.6 + wobblePhase)

        var ctx = context
        ctx.translateBy(x: x, y: y)
        ctx.rotate(by: .radians(rotation))
        ctx.scaleBy(x: radius, y: radius)
        ctx.stroke(
            f.branches == 2 ? Self.unitPath2 : Self.unitPath3,
            with: .color(.white.opacity(0.35 + 0.6 * depth)),
            style: StrokeStyle(
                lineWidth: max(0.8, radius * 0.11) / radius,
                lineCap: .round))
    }

    /// ❄️ 规则雪花路径:6 条等长主臂,每臂对称分叉。
    nonisolated private static func flakePath(
        radius: Double, branches: Int) -> Path {
        var path = Path()
        for arm in 0..<6 {
            let angle = Double(arm) * Double.pi / 3
            let ex = cos(angle) * radius
            let ey = sin(angle) * radius
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: ex, y: ey))
            for b in 1...branches {
                let fracPos = 0.35 + 0.28 * Double(b)
                let branchLen = radius * (0.42 - 0.1 * Double(b))
                let bx = cos(angle) * radius * fracPos
                let by = sin(angle) * radius * fracPos
                for sign in [-1.0, 1.0] {
                    let ba = angle + sign * 0.85
                    path.move(to: CGPoint(x: bx, y: by))
                    path.addLine(to: CGPoint(
                        x: bx + cos(ba) * branchLen,
                        y: by + sin(ba) * branchLen))
                }
            }
        }
        return path
    }

    nonisolated private static func frac(_ value: Double) -> Double {
        value - floor(value)
    }
}

// MARK: - 设置页主题区块(唯一新增 UI,主界面布局不动)

private struct DownloadStatusText: View {
    @ObservedObject var state: ThemeDownloadProgress
    var body: some View {
        Text("下载中 \(Int(state.value * 100))%")
            .font(.system(size: 12))
            .foregroundColor(.white.opacity(0.6))
    }
}

private struct DownloadProgressBar: View {
    @ObservedObject var state: ThemeDownloadProgress
    var body: some View {
        ProgressView(value: state.value)
    }
}

/// 自绘小滑杆:长 130pt、轨道 2pt、椭圆 18x11。
/// 触摸区整块 130x44,点按/拖动任意位置都生效。
private struct CompactSnowSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>

    private let width: CGFloat = 130
    private let thumbWidth: CGFloat = 18
    private let thumbHeight: CGFloat = 11

    private var fraction: CGFloat {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        return CGFloat((clamped - range.lowerBound) / span)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.white.opacity(0.28))
                .frame(width: width, height: 2)
            Capsule()
                .fill(Color.white)
                .frame(width: thumbWidth, height: thumbHeight)
                .offset(x: fraction * (width - thumbWidth))
        }
        .frame(width: width, height: 44)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    let usable = width - thumbWidth
                    let x = min(max(gesture.location.x - thumbWidth / 2, 0),
                                usable)
                    let ratio = Double(x / usable)
                    value = range.lowerBound
                        + ratio * (range.upperBound - range.lowerBound)
                }
        )
        .accessibilityElement()
        .accessibilityValue(Text("\(Int(fraction * 100))%"))
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) * 0.05
            switch direction {
            case .increment:
                value = min(value + step, range.upperBound)
            case .decrement:
                value = max(value - step, range.lowerBound)
            @unknown default:
                break
            }
        }
    }
}

struct ThemeSettingsSection: View {
    @ObservedObject private var manager = ThemeManager.shared
    @AppStorage("bobo_snow_speed") private var snowSpeed: Double = 1.0
    @AppStorage("bobo_snow_density") private var snowDensity: Double = 80
    /// 主题区默认收缩,只显示「主题」一行,点开才显示列表。
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.25)) {
                    expanded.toggle()
                }
            } label: {
                HStack {
                    Text("主题")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.white)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white.opacity(0.55))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "收起主题" : "展开主题")

            if expanded {
                themeRow(id: "default", name: "默认纯黑",
                         swatch: [.black, .white.opacity(0.35)],
                         status: manager.current.isDefault ? "当前使用" : "内置",
                         isCurrent: manager.current.isDefault,
                         isInstalled: true)

                ForEach(ThemeCatalog.entries) { entry in
                    Divider().overlay(Color.white.opacity(0.13))
                    themeRow(id: entry.id, name: entry.name,
                             swatch: entry.swatch,
                             status: statusText(for: entry.id),
                             isCurrent: manager.current.id == entry.id,
                             isInstalled: manager.isInstalled(entry.id))

                    // 飘落速度/雪花密度是冬日雪夜的设置:收到雪夜行
                    // 底下缩进显示,仅当前主题为冬日雪夜时出现。
                    if entry.id == "snow-night",
                       manager.current.id == "snow-night" {
                        VStack(spacing: 0) {
                            snowSliderRow(title: "飘落速度",
                                          value: $snowSpeed,
                                          range: 0.3...2.5)
                            snowSliderRow(title: "雪花密度",
                                          value: $snowDensity,
                                          range: 20...200)
                        }
                        .padding(.leading, 48)
                    }
                }

                if let message = manager.statusMessage {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundColor(Color(red: 1.0, green: 0.62,
                                               blue: 0.62))
                        .padding(.vertical, 6)
                }
            }
        }
        .task { await manager.refreshRemoteVersions() }
    }

    // 不设 step:连续滑动,拖动不跳格(设步进会一顿一顿)。
    // 不显示数值。佬定版:滑杆短(130pt 不拉满)、椭圆小
    // (18x11)、轨道细(2pt)。系统 Slider 改不了这三样,
    // 自绘 CompactSnowSlider,数值范围与原一致。
    private func snowSliderRow(title: String,
                               value: Binding<Double>,
                               range: ClosedRange<Double>) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 14))
                .foregroundColor(.white)
                .frame(width: 64, alignment: .leading)
            CompactSnowSlider(value: value, range: range)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
    }

    private func statusText(for id: String) -> String {
        if manager.downloadingID == id {
            return "下载中"
        }
        if manager.current.id == id {
            return manager.hasUpdate(id) ? "当前使用 · 有更新" : "当前使用"
        }
        if manager.isInstalled(id) {
            return manager.hasUpdate(id) ? "已下载 · 有更新" : "已下载"
        }
        return "未下载"
    }

    private func themeRow(id: String, name: String, swatch: [Color],
                          status: String, isCurrent: Bool,
                          isInstalled: Bool) -> some View {
        HStack(spacing: 12) {
            Button {
                tapRow(id: id, isInstalled: isInstalled,
                       isCurrent: isCurrent)
            } label: {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LinearGradient(
                            colors: swatch, startPoint: .topLeading,
                            endPoint: .bottomTrailing))
                        .frame(width: 36, height: 36)
                        .overlay {
                            RoundedRectangle(cornerRadius: 8,
                                             style: .continuous)
                                .strokeBorder(Color.white.opacity(0.25),
                                              lineWidth: 0.8)
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                        if manager.downloadingID == id {
                            DownloadStatusText(
                                state: manager.downloadProgressState)
                        } else {
                            Text(status)
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.6))
                        }
                    }
                    Spacer()
                    trailingIcon(id: id, isCurrent: isCurrent,
                                 isInstalled: isInstalled)
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if id != "default", isInstalled,
               manager.downloadingID != id {
                Button {
                    manager.delete(id: id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15))
                        .foregroundColor(.white.opacity(0.55))
                        .frame(width: 44, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除\(name)主题包")
            }
        }
    }

    @ViewBuilder
    private func trailingIcon(id: String, isCurrent: Bool,
                              isInstalled: Bool) -> some View {
        if manager.downloadingID == id {
            HStack(spacing: 8) {
                DownloadProgressBar(state: manager.downloadProgressState)
                    .frame(width: 56)
                    .tint(.white)
                Text("取消")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white.opacity(0.8))
            }
        } else if isCurrent && !manager.hasUpdate(id) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20))
                .foregroundColor(.white)
        } else if isInstalled && !manager.hasUpdate(id) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 20))
                .foregroundColor(.white.opacity(0.55))
        } else {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 20))
                .foregroundColor(.white.opacity(0.8))
        }
    }

    private func tapRow(id: String, isInstalled: Bool, isCurrent: Bool) {
        if manager.downloadingID == id {
            manager.cancelDownload()
            return
        }
        guard manager.downloadingID == nil else { return }
        if id == "default" {
            manager.applyDefault()
        } else if isInstalled && !manager.hasUpdate(id) {
            if !manager.applyInstalled(id: id) {
                manager.statusMessage = "主题包已损坏，已保持当前主题"
                manager.refreshInstalled()
            }
        } else {
            Task { await manager.downloadAndApply(id: id) }
        }
    }
}

import Foundation
import SwiftUI

/// 服务器下发的远程配置：功能开关、公告、最低版本，以及三期扩围的
/// 主题色、文案、首页板块、维护提示。
/// 所有字段都可缺省、类型不对也只丢该字段，缺省/坏值一律回内置默认，
/// 保证旧后端/坏数据不影响 App（向后兼容）。
struct RemoteConfig: Codable, Equatable {
    struct Features: Codable, Equatable {
        // 只保留真正接了的开关（体检40）：thinkingOrbs /
        // serverLyrics / serverCover 从未被读取，已删；服务器
        // 继续下发同名字段会被解码忽略，无兼容问题。
        var borderBeamTrial: Bool?
    }

    struct Theme: Codable, Equatable {
        var accentColor: String?
        var accentTextColor: String?
    }

    struct Texts: Codable, Equatable {
        var homeTitle: String?
        var recommendTitle: String?
        var emptyStateTitle: String?
        var emptyStateSubtitle: String?
    }

    struct HomeSection: Codable, Equatable, Identifiable {
        var id: String?
        var title: String?
        var subtitle: String?
        /// recommend / recent / liked / daily / custom，未知值当 custom。
        var type: String?
        var enabled: Bool?

        /// 渲染用稳定标识：服务器 id 优先，缺省用 type+title 拼。
        var stableID: String {
            if let id, !id.trimmingCharacters(in: .whitespaces).isEmpty {
                return id
            }
            return "\(normalizedType)|\(title ?? "")"
        }

        var normalizedType: String {
            switch (type ?? "").lowercased() {
            case "recommend", "recent", "liked", "daily", "custom":
                return (type ?? "").lowercased()
            default:
                return "custom"
            }
        }
    }

    struct Maintenance: Codable, Equatable {
        var enabled: Bool?
        var title: String?
        var message: String?
    }

    var minAppVersion: String?
    var features: Features?
    var announcement: String?
    var theme: Theme?
    var texts: Texts?
    var homeSections: [HomeSection]?
    var maintenance: Maintenance?

    init(minAppVersion: String? = nil, features: Features? = nil,
         announcement: String? = nil, theme: Theme? = nil,
         texts: Texts? = nil, homeSections: [HomeSection]? = nil,
         maintenance: Maintenance? = nil) {
        self.minAppVersion = minAppVersion
        self.features = features
        self.announcement = announcement
        self.theme = theme
        self.texts = texts
        self.homeSections = homeSections
        self.maintenance = maintenance
    }

    /// 容错解码：单个字段类型不对只丢该字段，不整份配置失败。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        minAppVersion = try? container.decodeIfPresent(
            String.self, forKey: .minAppVersion) ?? nil
        features = try? container.decodeIfPresent(
            Features.self, forKey: .features) ?? nil
        announcement = try? container.decodeIfPresent(
            String.self, forKey: .announcement) ?? nil
        theme = try? container.decodeIfPresent(
            Theme.self, forKey: .theme) ?? nil
        texts = try? container.decodeIfPresent(
            Texts.self, forKey: .texts) ?? nil
        // 板块逐项容错：坏项跳过，好项保留；整体不是数组则丢弃该字段。
        if var list = try? container.nestedUnkeyedContainer(
            forKey: .homeSections) {
            var sections: [HomeSection] = []
            while !list.isAtEnd {
                if let section = try? list.decode(HomeSection.self) {
                    sections.append(section)
                } else if (try? list.decode(DiscardedValue.self)) == nil {
                    // 连丢弃都失败就停，绝不死循环。
                    break
                }
            }
            homeSections = sections
        } else {
            homeSections = nil
        }
        maintenance = try? container.decodeIfPresent(
            Maintenance.self, forKey: .maintenance) ?? nil
        // 解析层统一清洗（本地缓存重解码一并覆盖）。
        minAppVersion = Self.cleanVersion(minAppVersion)
        announcement = Self.cleanText(
            announcement, limit: 200, multiline: true)
        if var t = texts {
            t.homeTitle = Self.cleanText(t.homeTitle, limit: 30)
            t.recommendTitle = Self.cleanText(
                t.recommendTitle, limit: 20)
            t.emptyStateTitle = Self.cleanText(
                t.emptyStateTitle, limit: 60)
            t.emptyStateSubtitle = Self.cleanText(
                t.emptyStateSubtitle, limit: 120)
            texts = t
        }
        homeSections = homeSections?.map { section in
            var s = section
            s.id = Self.cleanText(s.id, limit: 64)
            s.title = Self.cleanText(s.title, limit: 20)
            s.subtitle = Self.cleanText(s.subtitle, limit: 40)
            return s
        }
        if var m = maintenance {
            m.title = Self.cleanText(m.title, limit: 30)
            m.message = Self.cleanText(
                m.message, limit: 300, multiline: true)
            maintenance = m
        }
    }

    /// 远程文案清洗（解析层）：去控制/零宽/双向覆盖字符，
    /// 单行字段压空白，超长截断。只限爆炸半径，不改界面样子；
    /// 短文案冒充系统提示的根治需可见来源标识（界面变化，另议）。
    private static func cleanText(_ raw: String?, limit: Int,
                                  multiline: Bool = false) -> String? {
        guard let raw else { return nil }
        let scalars = raw.unicodeScalars.compactMap {
            s -> UnicodeScalar? in
            if s == "\t" || s == "\r" { return " " }
            if s == "\n" { return multiline ? s : " " }
            if CharacterSet.controlCharacters.contains(s) { return nil }
            if (0x200B...0x200F).contains(s.value)
                || (0x202A...0x202E).contains(s.value)
                || (0x2066...0x2069).contains(s.value)
                || s.value == 0xFEFF { return nil }
            return s
        }
        var text = String(String.UnicodeScalarView(scalars))
        if multiline {
            while text.contains("\n\n\n") {
                text = text.replacingOccurrences(
                    of: "\n\n\n", with: "\n\n")
            }
            text = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
        } else {
            text = text.components(
                separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        guard !text.isEmpty else { return nil }
        return text.count > limit
            ? String(text.prefix(limit)) + "…" : text
    }

    private static func cleanVersion(_ raw: String?) -> String? {
        guard let v = cleanText(raw, limit: 16),
              v.range(of: #"^[0-9]+(\.[0-9]+){0,3}$"#,
                      options: .regularExpression) != nil
        else { return nil }
        return v
    }


    private struct DiscardedValue: Decodable {
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() { return }
            if (try? container.decode(Bool.self)) != nil { return }
            if (try? container.decode(Double.self)) != nil { return }
            if (try? container.decode(String.self)) != nil { return }
            if (try? container.decode([DiscardedValue].self)) != nil { return }
            _ = try? container.decode([String: DiscardedValue].self)
        }
    }

    /// 流光远程开关：服务器没下发时默认开（与本地设置开关取与）。
    var glowEnabledByServer: Bool { features?.borderBeamTrial ?? true }

    static let fallback = RemoteConfig()

    // MARK: - 主题色（坏 hex 回内置）

    static let defaultAccentHex = "#D2FE02"
    static let defaultAccentTextHex = "#111111"

    /// 校验并规范化 hex 颜色：支持 #RGB / #RRGGBB / #RRGGBBAA（# 可省）。
    /// 不合法返回 nil，调用方回内置默认。
    static func normalizedHex(_ raw: String?,
                              minAlpha: UInt8 = 0x80) -> String? {
        guard var value = raw?.trimmingCharacters(
            in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.hasPrefix("#") { value.removeFirst() }
        let hexDigits = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard [3, 6, 8].contains(value.count),
              value.unicodeScalars.allSatisfy({ hexDigits.contains($0) })
        else { return nil }
        // 透明度下限：全透明主题色会让选中态/进度/文字消失。
        if value.count == 8 {
            let alpha = UInt8(value.suffix(2), radix: 16) ?? 0
            if alpha < minAlpha {
                value = String(value.dropLast(2))
                    + String(format: "%02X", minAlpha)
            }
        }
        return "#" + value.uppercased()
    }

    var accentHex: String {
        Self.normalizedHex(theme?.accentColor, minAlpha: 0x80)
            ?? Self.defaultAccentHex
    }

    var accentTextHex: String {
        Self.normalizedHex(theme?.accentTextColor, minAlpha: 0xE6)
            ?? Self.defaultAccentTextHex
    }

    /// 主题强调色：按钮/高亮/进度。坏值已在 accentHex 回内置。
    var accentColor: Color { Color(hex: accentHex) }

    /// 强调色上的文字色（选中板块等）。
    var accentTextColor: Color { Color(hex: accentTextHex) }

    // MARK: - 文案（空字符串回内置，空态副标题空则隐藏）

    private static func textOrDefault(
        _ raw: String?, default fallback: String
    ) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed! : fallback
    }

    var homeTitle: String {
        Self.textOrDefault(texts?.homeTitle, default: "BOBO-MUSIC")
    }

    /// 服务器是否下发了非空首页标题（决定标题行是否出现）。
    var hasServerHomeTitle: Bool {
        texts?.homeTitle?.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty == false
    }

    var recommendTitle: String {
        Self.textOrDefault(texts?.recommendTitle, default: "为你推荐")
    }

    /// 空态标题：服务器下发非空才用，否则 nil（调用方用内置动态文案）。
    var emptyStateTitle: String? {
        let trimmed = texts?.emptyStateTitle?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// 空态副标题：空字符串/缺省隐藏（nil）。
    var emptyStateSubtitle: String? {
        let trimmed = texts?.emptyStateSubtitle?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    // MARK: - 首页板块（≤10，按序，跳过 enabled:false，空数组内置布局）

    var visibleHomeSections: [HomeSection] {
        var seen = Set<String>()
        return Array((homeSections ?? []).prefix(10))
            .filter { $0.enabled != false }
            .filter { seen.insert($0.stableID).inserted }
    }

    /// 板块显示标题：服务器 title 优先，空则按 type 内置
    /// （recommend 用下发 recommendTitle）。
    func sectionTitle(_ section: HomeSection) -> String {
        if let title = section.title?.trimmingCharacters(
            in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        switch section.normalizedType {
        case "recommend": return recommendTitle
        case "recent": return "最近播放"
        case "liked": return "我喜欢的音乐"
        case "daily": return "每日推荐"
        default: return "自定义"
        }
    }

    func sectionSubtitle(_ section: HomeSection) -> String? {
        let trimmed = section.subtitle?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    // MARK: - 维护提示

    var maintenanceEnabled: Bool { maintenance?.enabled == true }

    var maintenanceTitle: String {
        Self.textOrDefault(maintenance?.title, default: "维护中")
    }

    var maintenanceMessage: String {
        Self.textOrDefault(
            maintenance?.message,
            default: "服务器维护中，本地缓存的歌曲可离线播放。")
    }

    /// 维护提示内容签名：同一条关掉后本次启动不再弹，内容变了再弹。
    var maintenanceSignature: String {
        "\(maintenanceTitle)|\(maintenanceMessage)"
    }
}

extension Color {
    /// 由已校验的 #RGB / #RRGGBB / #RRGGBBAA 生成颜色；
    /// 解析失败回内置强调色，永不崩。
    init(hex: String) {
        var value = hex
        if value.hasPrefix("#") { value.removeFirst() }
        var rgb: UInt64 = 0
        guard Scanner(string: value).scanHexInt64(&rgb) else {
            self = Color(red: 0.82, green: 1.0, blue: 0.01)
            return
        }
        let r, g, b, a: Double
        switch value.count {
        case 3:
            r = Double((rgb >> 8) & 0xF) / 15
            g = Double((rgb >> 4) & 0xF) / 15
            b = Double(rgb & 0xF) / 15
            a = 1
        case 8:
            r = Double((rgb >> 24) & 0xFF) / 255
            g = Double((rgb >> 16) & 0xFF) / 255
            b = Double((rgb >> 8) & 0xFF) / 255
            a = Double(rgb & 0xFF) / 255
        default:
            r = Double((rgb >> 16) & 0xFF) / 255
            g = Double((rgb >> 8) & 0xFF) / 255
            b = Double(rgb & 0xFF) / 255
            a = 1
        }
        self = Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

/// BOBO-MUSIC 后端：统一域名 ihor.cc.cd 为专属入口（网关分流：
/// 普通接口到主力、library 歌词/封面到备用机），路径 /api/v1/* 不变。
/// 网关不可达时 fallback：旧主力 Uppcoder → 旧备用 InstaBox；
/// library 请求只认备用机（网关 → 旧备用，绝不走旧主力）。
/// 设计原则：所有请求失败静默，播放永远不依赖后端。
enum BackendService {
    // 后端域名单一定义处（体检38）：LibrarySync 等一律引用此处，
    // 不再各写一份字面量。nonisolated 供任意隔离域读取。
    /// 统一域名网关（专属后端域名）。
    nonisolated static let gatewayBaseURL = URL(string: "https://ihor.cc.cd")!
    /// 旧主力后端（Uppcoder Spark），仅网关不可达时 fallback。
    nonisolated static let legacyPrimaryBaseURL = URL(
        string: "https://vyjemfb8-express-my-first-app.apps-5.websson.cloud")!
    /// 旧备用后端（InstaBox，歌词/封面库所在机）。
    nonisolated static let legacyBackupBaseURL = URL(
        string: "https://8787-agrjzewqxkuglos75h7emni7o4.instabox.tech")!

    /// 普通接口候选顺序：网关 → 旧主力 → 旧备用。
    static var candidateBaseURLs: [URL] {
        [gatewayBaseURL, legacyPrimaryBaseURL, legacyBackupBaseURL]
    }

    /// library（歌词/封面同步）候选顺序：网关 → 旧备用，只认备用机，
    /// 绝不走旧主力（库只在备用机上）。
    static var libraryCandidateBaseURLs: [URL] {
        [gatewayBaseURL, legacyBackupBaseURL]
    }

    /// 配置请求重定向只许三候选域名互跳。
    static let guardedSession = GuardedSession(
        configuration: .default
    ) { _, to in
        candidateBaseURLs.compactMap(\.host)
            .contains(to.host?.lowercased() ?? "")
    }

    private static let cacheKey = "bobo_remote_config"

    /// 上次成功拉到的配置；启动先应用缓存再等网络，防主题/文案闪烁。
    /// 从没拉到过时返回默认值。旧版缓存缺新字段照常解码（向后兼容）。
    static func cachedConfig() -> RemoteConfig {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let config = try? JSONDecoder().decode(
                RemoteConfig.self, from: data) else {
            return .fallback
        }
        return config
    }

    /// 拉取最新配置（每个候选 3 秒超时）：网关 → 旧主力 → 旧备用。
    /// 成功则写本地缓存并返回；都失败返回 nil，调用方保持现有配置。
    static func fetchConfig() async -> RemoteConfig? {
        for base in candidateBaseURLs {
            var request = URLRequest(
                url: base.appendingPathComponent("api/v1/config"))
            request.timeoutInterval = 3
            request.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (data, response) = try? await Self.guardedSession.data(
                    for: request, maxBytes: 512 << 10),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let config = try? JSONDecoder().decode(
                    RemoteConfig.self, from: data) else {
                continue
            }
            UserDefaults.standard.set(data, forKey: cacheKey)
            return config
        }
        AppLog.backend.warning("remote config fetch failed on all candidates")
        return nil
    }
}

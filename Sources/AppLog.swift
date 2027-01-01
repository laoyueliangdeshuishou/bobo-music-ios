import Foundation
import os

/// 统一日志（体检37）：关键路径失败不再静默吞掉。
/// 只记类别与错误类型，绝不落凭证、配对码、签名地址、歌名等
/// 敏感内容（插值默认 private，Console 里也看不到原文）。
enum AppLog {
    private static let subsystem = "com.bobo.music"
    static let playback = Logger(subsystem: subsystem, category: "playback")
    static let cache = Logger(subsystem: subsystem, category: "cache")
    static let sync = Logger(subsystem: subsystem, category: "sync")
    static let theme = Logger(subsystem: subsystem, category: "theme")
    static let session = Logger(subsystem: subsystem, category: "session")
    static let backend = Logger(subsystem: subsystem, category: "backend")
}

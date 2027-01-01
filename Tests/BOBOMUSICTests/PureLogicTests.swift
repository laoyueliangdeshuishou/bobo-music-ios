import XCTest
@testable import BOBO_MUSIC

/// 纯逻辑单测（体检36）：只测无副作用的解析/校验，
/// 不碰网络、Keychain、文件系统。CI 打包不跑测试（不拖慢出包），
/// 本地 Xcode / 手动 xcodebuild test 可跑。
final class PureLogicTests: XCTestCase {

    // MARK: 歌词解析与 offset

    @MainActor
    func testParseLRCBasicAndMultiTag() {
        let lines = LyricsService.parseLRC(
            "[00:01.00]第一句\n[00:03.50][00:05.00]重复句\n[ti:标题]\n无标签行")
        XCTAssertEqual(lines.map(\.text), ["第一句", "重复句", "重复句"])
        XCTAssertEqual(lines.map(\.time), [1.0, 3.5, 5.0])
    }

    @MainActor
    func testParseLRCOffsetPositiveAdvances() {
        // offset 正值：歌词提前（有效时间 = 标签时间 - offset）
        let lines = LyricsService.parseLRC(
            "[offset:+500]\n[00:10.00]一句")
        XCTAssertEqual(lines.first?.time ?? -1, 9.5, accuracy: 0.001)
    }

    @MainActor
    func testParseLRCOffsetNegativeDelaysAndClamps() {
        let lines = LyricsService.parseLRC(
            "[offset:-999999]\n[00:10.00]一句")
        // 钳制到 -60 秒：10 - (-60) = 70
        XCTAssertEqual(lines.first?.time ?? -1, 70, accuracy: 0.001)
    }

    @MainActor
    func testParseLRCInvalidOffsetIgnored() {
        let lines = LyricsService.parseLRC(
            "[offset:abc]\n[00:02.00]一句")
        XCTAssertEqual(lines.first?.time ?? -1, 2.0, accuracy: 0.001)
    }

    // MARK: cookie 域名匹配

    func testNeteaseDomainExactSuffix() {
        XCTAssertTrue(NeteaseAPI.isNeteaseDomain("163.com"))
        XCTAssertTrue(NeteaseAPI.isNeteaseDomain(".163.com"))
        XCTAssertTrue(NeteaseAPI.isNeteaseDomain("music.163.com"))
        XCTAssertFalse(NeteaseAPI.isNeteaseDomain("evil163.com"))
        XCTAssertFalse(NeteaseAPI.isNeteaseDomain("163.com.evil.com"))
        XCTAssertFalse(NeteaseAPI.isNeteaseDomain("example.com"))
    }

    // MARK: 主题校验

    func testThemeIDValidation() {
        XCTAssertTrue(ThemePackValidator.isValidThemeID("snow-night"))
        XCTAssertTrue(ThemePackValidator.isValidThemeID("a1_b"))
        XCTAssertFalse(ThemePackValidator.isValidThemeID(""))
        XCTAssertFalse(ThemePackValidator.isValidThemeID("Snow"))
        XCTAssertFalse(ThemePackValidator.isValidThemeID("../etc"))
        XCTAssertFalse(ThemePackValidator.isValidThemeID(
            String(repeating: "a", count: 65)))
    }

    func testThemeVerifyRejectsMissingChecksum() {
        let entry = ThemeIndexEntry(
            id: "snow-night", name: nil, version: nil,
            size: nil, sha256: nil)
        XCTAssertThrowsError(
            try ThemePackValidator.verify(data: Data([1, 2, 3]), entry: entry))
    }

    func testThemeVerifyAcceptsMatchingChecksum() throws {
        let data = Data("bobo".utf8)
        let entry = ThemeIndexEntry(
            id: "snow-night", name: nil, version: nil,
            size: Int64(data.count),
            sha256: ThemePackValidator.sha256Hex(of: data))
        XCTAssertNoThrow(
            try ThemePackValidator.verify(data: data, entry: entry))
    }

    // MARK: 远程配置 hex 校验

    func testNormalizedHexRejectsTransparentAndGarbage() {
        XCTAssertNil(RemoteConfig.normalizedHex("#D2FE0200"))
        XCTAssertNil(RemoteConfig.normalizedHex("not-a-color"))
        XCTAssertNil(RemoteConfig.normalizedHex(nil))
        XCTAssertNotNil(RemoteConfig.normalizedHex("#D2FE02"))
    }
}

import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins

struct LoginView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = QRLoginModel()
    @State private var showClearCacheConfirmation = false
    @State private var pendingClearAudioOnly = false
    @State private var isClearingCache = false
    @State private var isClearingAudioCache = false

    var body: some View {
        NavigationStack {
        ZStack {
            Color(red: 0.08, green: 0.06, blue: 0.1).ignoresSafeArea()
            VStack(spacing: 20) {
                HStack {
                    Text(store.isLoggedIn ? "账号信息" : "扫码登录网易云音乐")
                        .font(.headline)
                        .foregroundColor(.white)
                    Spacer()
                    Button(store.isLoggedIn ? "完成" : "取消") { dismiss() }
                        .foregroundColor(.white.opacity(0.6))
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                if store.isLoggedIn {
                    ScrollView(.vertical) {
                        accountView
                            .padding(.vertical, 22)
                    }
                } else {
                    Spacer()
                    qrView
                    Spacer()
                }
            }
        }
        .onAppear {
            if !store.isLoggedIn {
                model.start(onSuccess: success)
            } else if store.avatarUrl.isEmpty {
                Task { store.avatarUrl = await NeteaseAPI.shared.fetchAvatarURL() }
            }
        }
        .onDisappear { model.stop() }
        }
    }

    private var accountView: some View {
        VStack(spacing: 16) {
            Group {
                if store.avatarUrl.isEmpty {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 88))
                        .foregroundColor(.white.opacity(0.9))
                } else {
                    Cover(key: store.avatarUrl)
                        .frame(width: 88, height: 88)
                        .clipShape(Circle())
                }
            }
            Text(store.username.isEmpty ? "用户" : store.username)
                .font(.title2)
                .fontWeight(.semibold)
                .foregroundColor(.white)

            VStack(alignment: .leading, spacing: 10) {
                Toggle("自动同步播放历史", isOn: $store.autoSyncPlayHistory)
                    .tint(.white)
                    .foregroundColor(.white)
                Toggle("播放自动横屏", isOn: $store.autoLandscapePlayback)
                    .tint(.white)
                    .foregroundColor(.white)
                Text(store.autoSyncPlayHistory
                     ? store.playHistorySyncStatus.localizedDescription
                     : "已关闭自动同步")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.62))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 28)

            cacheStatusView
                .padding(.horizontal, 28)

            Button("退出登录") { logout() }
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(Color.red.opacity(0.3), in: Capsule())
                .foregroundColor(.white)
                .padding(.top, 8)
        }
    }

    private var cacheStatusView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("本地缓存")
                .font(.headline)
                .foregroundColor(.white)
            cacheRow("歌曲资料", value: "\(store.cacheSnapshot.cachedSongCount) / \(store.cacheSnapshot.likedSongCount)")
            cacheRow("专辑封面", value: "\(store.cacheSnapshot.cachedCoverCount) / \(store.cacheSnapshot.totalCoverCount)")
            cacheRow("占用空间", value: Self.formattedBytes(store.cacheSnapshot.diskBytes))
            cacheRow("已缓存音频", value: "\(store.audioCacheSnapshot.fileCount) 首")
            cacheRow("音频缓存大小", value: Self.formattedBytes(store.audioCacheSnapshot.diskBytes))
            cacheRow("最近同步", value: store.lastLibrarySyncDate?.formatted(date: .abbreviated, time: .shortened) ?? "暂无记录")

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("封面预加载")
                    Spacer()
                    Text(store.cacheSnapshot.totalCoverCount > 0
                         && store.cacheSnapshot.cachedCoverCount >= store.cacheSnapshot.totalCoverCount
                         ? "已完成"
                         : (store.coverPreloadTotal > 0
                            ? "\(store.coverPreloadCompleted) / \(store.coverPreloadTotal)"
                            : "等待检查"))
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundColor(.white.opacity(0.78))
                ProgressView(
                    value: store.cacheSnapshot.totalCoverCount > 0
                        && store.cacheSnapshot.cachedCoverCount >= store.cacheSnapshot.totalCoverCount
                        ? 1
                        : Double(store.coverPreloadCompleted),
                    total: store.cacheSnapshot.totalCoverCount > 0
                        && store.cacheSnapshot.cachedCoverCount >= store.cacheSnapshot.totalCoverCount
                        ? 1
                        : Double(max(store.coverPreloadTotal, 1))
                )
                .tint(.white)
            }

            Button {
                pendingClearAudioOnly = true
                showClearCacheConfirmation = true
            } label: {
                HStack {
                    if isClearingAudioCache { ProgressView().tint(.white) }
                    Text(isClearingAudioCache ? "正在清理音频…" : "清理音频缓存")
                    Spacer()
                    Image(systemName: "waveform.badge.minus")
                }
                .font(.subheadline.weight(.medium))
                .foregroundColor(.red.opacity(0.95))
                .padding(.top, 4)
            }
            .disabled(isClearingAudioCache)

            Button {
                pendingClearAudioOnly = false
                showClearCacheConfirmation = true
            } label: {
                HStack {
                    if isClearingCache { ProgressView().tint(.white) }
                    Text(isClearingCache ? "正在清理…" : "清理歌曲资料与封面")
                    Spacer()
                    Image(systemName: "trash")
                }
                .font(.subheadline.weight(.medium))
                .foregroundColor(.red.opacity(0.95))
                .padding(.top, 4)
            }
            .disabled(isClearingCache)
        }
        .padding(14)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .onAppear {
            Task {
                await store.refreshLibraryCacheStatus()
                await store.refreshAudioCacheStatus()
            }
        }
        .alert(pendingClearAudioOnly ? "清理音频缓存？" : "清理歌曲资料与封面？",
               isPresented: $showClearCacheConfirmation) {
            Button("取消", role: .cancel) {}
            Button("确认清理", role: .destructive) {
                if pendingClearAudioOnly {
                    isClearingAudioCache = true
                    Task {
                        await store.clearAudioCache()
                        isClearingAudioCache = false
                    }
                } else {
                    isClearingCache = true
                    Task {
                        await store.clearLibraryCache()
                        isClearingCache = false
                    }
                }
            }
        } message: {
            Text(pendingClearAudioOnly
                 ? "将清理已缓存的歌曲音频。当前正在播放的音频文件会暂时保留，切歌或停止后释放。"
                 : "将删除当前账号保存的歌曲资料和本地封面，不会取消网易云收藏。下次同步时会重新建立缓存。")
        }
    }

    private func cacheRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundColor(.white.opacity(0.68))
            Spacer()
            Text(value).foregroundColor(.white).monospacedDigit()
        }
        .font(.caption)
    }

    private static func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var qrView: some View {
        VStack(spacing: 20) {
            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(Color.white)
                if let img = model.qr {
                    Image(uiImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(16)
                } else {
                    ProgressView()
                }
            }
            .frame(width: 240, height: 240)

            Text(model.status)
                .font(.subheadline)
                .foregroundColor(model.failed ? .red : .white.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            if model.failed {
                Button("刷新二维码") { model.start(onSuccess: success) }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.15), in: Capsule())
                    .foregroundColor(.white)
            }
        }
    }

    private func success(_ uid: Int, _ name: String) {
        store.isLoggedIn = true
        store.uid = uid
        store.username = name
        Task { store.avatarUrl = await NeteaseAPI.shared.fetchAvatarURL() }
        // 留在页面上显示账号信息,由用户点"完成"关闭
    }

    private func logout() {
        let storage = HTTPCookieStorage.shared
        for c in storage.cookies ?? [] where c.domain.contains("163.com") {
            storage.deleteCookie(c)
        }
        let d = UserDefaults.standard
        d.removeObject(forKey: "netease_uid")
        d.removeObject(forKey: "netease_name")
        d.removeObject(forKey: "netease_avatar")
        d.removeObject(forKey: "netease_session_cookies")
        store.isLoggedIn = false
        store.uid = 0
        store.username = ""
        store.avatarUrl = ""
        store.albums = []
        store.songs = []
        model.start(onSuccess: success)
    }
}

@MainActor
final class QRLoginModel: ObservableObject {
    @Published var qr: UIImage? = nil
    @Published var status = "正在获取二维码…"
    @Published var failed = false
    private var task: Task<Void, Never>?

    func start(onSuccess: @escaping (Int, String) -> Void) {
        task?.cancel()
        task = Task { await run(onSuccess) }
    }

    func stop() { task?.cancel() }

    private func run(_ onSuccess: (Int, String) -> Void) async {
        failed = false
        qr = nil
        status = "正在获取二维码…"
        do {
            let r = try await NeteaseAPI.shared.post(path: "/login/qrcode/unikey", body: ["type": 1])
            guard let key = r["unikey"] as? String else { throw APIError.failed("获取二维码失败") }
            qr = Self.makeQR("https://music.163.com/login?codekey=\(key)")
            status = "请用网易云音乐 App 扫码登录"

            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                let p = try await NeteaseAPI.shared.post(path: "/login/qrcode/client/login",
                                                         body: ["key": key, "type": 1])
                switch p["code"] as? Int ?? 0 {
                case 802:
                    status = "已扫码,请在手机上确认登录"
                case 803:
                    status = "登录中…"
                    let (uid, name) = try await NeteaseAPI.shared.fetchCurrentUser()
                    guard uid > 0 else { throw APIError.failed("获取用户信息失败") }
                    NeteaseAPI.shared.persistSession()
                    onSuccess(uid, name)
                    return
                case 800:
                    status = "二维码已过期,请点击刷新"
                    failed = true
                    return
                default:
                    break
                }
            }
        } catch {
            if Task.isCancelled { return }
            failed = true
            status = "登录失败:\(error.localizedDescription)"
        }
    }

    private static func makeQR(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

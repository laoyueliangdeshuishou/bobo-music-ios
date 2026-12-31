import SwiftUI
import UIKit
import ThinkingOrbsKit
import CoreImage.CIFilterBuiltins

struct LoginView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = QRLoginModel()
    @ObservedObject private var librarySync = LibrarySyncService.shared
    @State private var showLogoutConfirmation = false
    /// 「缓存歌词与封面」开关(预览):默认开,保持现有全量缓存行为。
    @AppStorage("bobo_cache_lyrics_cover") private var cacheLyricsCover = true

    var body: some View {
        NavigationStack {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 20) {
                HStack {
                    Text(store.isLoggedIn ? "设置" : "扫码登录网易云音乐")
                        .font(.headline)
                        .foregroundColor(.white)
                    Spacer()
                    Button(store.isLoggedIn ? "完成" : "取消") { dismiss() }
                        .modifier(SettingsProminentButton())
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                if store.isLoggedIn {
                    GeometryReader { geo in
                        ScrollView(.vertical) {
                            accountView(isLandscape: geo.size.width > geo.size.height,
                                        width: geo.size.width)
                                .padding(.top, 6)
                                .padding(.bottom, 24)
                        }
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
        .presentationDetents([.large])
    }

    private func accountView(isLandscape: Bool, width: CGFloat) -> some View {
        Group {
            if isLandscape {
                HStack(alignment: .top, spacing: 12) {
                    accountCard(compact: true)
                        .frame(width: max(220, (width - 52) * 0.42))
                    functionsCard
                        .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 20)
            } else {
                VStack(spacing: 14) {
                    accountCard(compact: false)
                    functionsCard
                }
                .padding(.horizontal, 20)
            }
        }
        .alert("退出登录？", isPresented: $showLogoutConfirmation) {
            Button("取消", role: .cancel) {}
            Button("退出登录", role: .destructive) { logout() }
            Button("退出并清除缓存", role: .destructive) { logout(clearCache: true) }
        } message: {
            Text("退出后需要重新扫码登录，正在播放的音乐会停止。清除缓存会一并删除已下载的音频与封面。")
        }
    }

    private func accountCard(compact: Bool) -> some View {
        VStack(spacing: compact ? 8 : 12) {
            Group {
                if store.avatarUrl.isEmpty {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: compact ? 56 : 72))
                        .foregroundColor(.white.opacity(0.9))
                } else {
                    Cover(key: store.avatarUrl)
                        .frame(width: compact ? 56 : 72, height: compact ? 56 : 72)
                        .clipShape(Circle())
                }
            }
            VStack(spacing: 3) {
                Text(store.username.isEmpty ? "用户" : store.username)
                    .font(.title3)
                    .fontWeight(.semibold)
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text("网易云音乐账号 · 已登录")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.6))
                if store.loginSaveWarning {
                    Text("登录状态保存失败，下次打开可能需要重新扫码")
                        .font(.system(size: 12))
                        .foregroundColor(Color(red: 1.0, green: 0.62, blue: 0.62))
                        .multilineTextAlignment(.center)
                }
            }
            HStack(spacing: 8) {
                // 关闭设置页即强制刷新歌单(见 ContentView onChange showLogin)。
                Button { dismiss() } label: {
                    Text("刷新歌单").frame(maxWidth: .infinity)
                }
                    .padding(.vertical, 9)
                    .modifier(SettingsProminentButton())
                Button { showLogoutConfirmation = true } label: {
                    Text("退出登录").frame(maxWidth: .infinity)
                }
                    .padding(.vertical, 9)
                    .modifier(SettingsProminentButton())
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background { SettingsCardGlassBackground() }
    }

    private var functionsCard: some View {
        VStack(spacing: 0) {
            Toggle("锁定横屏模式", isOn: $store.autoLandscapePlayback)
                .padding(.vertical, 6)
            Divider().overlay(Color.white.opacity(0.13))
            Toggle("自动隐藏界面", isOn: $store.autoHideLandscapeUI)
                .padding(.vertical, 6)
            Divider().overlay(Color.white.opacity(0.13))
            Toggle("暂停时隐藏界面", isOn: $store.hideUIWhenPaused)
                .padding(.vertical, 6)
            Divider().overlay(Color.white.opacity(0.13))
            Toggle("播放光效", isOn: $store.playbackGlowEnabled)
                .padding(.vertical, 6)
            Divider().overlay(Color.white.opacity(0.13))
            VStack(alignment: .leading, spacing: 8) {
                Text("播放栏样式")
                    .font(.system(size: 15, weight: .medium))
                Picker("播放栏样式", selection: $store.playerBarStyle) {
                    ForEach(PlayerBarStyle.allCases, id: \.self) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.vertical, 10)
            Divider().overlay(Color.white.opacity(0.13))
            Toggle("缓存歌词与封面", isOn: $cacheLyricsCover)
                .padding(.vertical, 6)
            Divider().overlay(Color.white.opacity(0.13))
            PairingCodeSettingsRow()
            Divider().overlay(Color.white.opacity(0.13))
            ThemeSettingsSection()
                .padding(.bottom, 10)
        }
        .font(.system(size: 15, weight: .medium))
        .tint(Color(white: 0.62))
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background { SettingsCardGlassBackground() }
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
                    ThinkingOrb(state: .connecting, size: .px64, theme: .light)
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
                    .modifier(SettingsProminentButton())
            }
        }
    }

    private func success(_ uid: Int, _ name: String, _ persisted: Bool) {
        store.uid = uid
        store.username = name
        store.loginSaveWarning = !persisted
        store.isLoggedIn = true
        Task { store.avatarUrl = await NeteaseAPI.shared.fetchAvatarURL() }
        // 留在页面上显示账号信息,由用户点"完成"关闭
    }

    private func logout(clearCache: Bool = false) {
        // 先停播并清当前歌曲(须在清账号前:stop 的播放上报守卫要求仍登录),
        // 否则已登出状态下声音、播放栏与锁屏信息都会残留。
        // 清 currentSong 还能让进行中的异步 play() 因 id 守卫自动放弃。
        AudioPlayer.shared.stop()
        store.currentSong = nil
        let oldUID = store.uid
        let storage = HTTPCookieStorage.shared
        for c in storage.cookies ?? [] where NeteaseAPI.isNeteaseDomain(c.domain) {
            storage.deleteCookie(c)
        }
        let d = UserDefaults.standard
        d.removeObject(forKey: "netease_uid")
        d.removeObject(forKey: "netease_name")
        d.removeObject(forKey: "netease_avatar")
        // 本地兜底 deviceId 随退出清除，防换账号共用同一设备
        // 标识被关联；cookie 派生 deviceId 不动（与会话绑定）。
        // 不做定期轮换：轮换只会让设备列表增殖、记录碎片化。
        d.removeObject(forKey: "netease_play_report_device_id")
        d.removeObject(forKey: "netease_play_report_named_device")
        // 凭证在 Keychain：同步删除 Keychain 与旧明文条目。
        NeteaseAPI.clearSession()
        store.isLoggedIn = false
        store.loginSaveWarning = false
        store.uid = 0
        store.username = ""
        store.avatarUrl = ""
        store.albums = []
        store.songs = []
        store.clearAccountState(oldUID: oldUID)
        AudioPlayer.shared.clearAddressCache()
        NeteasePlayReporter.shared.clearPending(uid: oldUID)
        LibrarySyncService.shared.cancelSyncForLogout()
        if clearCache {
            // stop() 后再清:AudioFileCache.clear() 会保留正在播放的文件,
            // 而 stop 异步释放当前文件时 clearRequested 机制会兜底删掉它。
            CoverCache.shared.clearMemoryCache()
            URLCache.shared.removeAllCachedResponses()
            NeteasePlayReporter.shared.clearLedger(uid: oldUID)
            Task {
                await AudioFileCache.shared.clear()
                await PersistentLibraryCache.clear(uid: oldUID)
                await LibrarySyncService.shared.resetAfterClear()
            }
        }
        model.start(onSuccess: success)
    }
}



/// 设置页按钮：iOS 26 用系统 glassProminent（白），旧系统回退原透明玻璃。
private struct SettingsProminentButton: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .buttonStyle(.glassProminent)
                .tint(.white)
                .foregroundColor(.black)
        } else {
            content
                .buttonStyle(.plain)
                .foregroundColor(.white)
                .background { GlassBarBackground(radius: 18, transparent: true) }
        }
    }
}

/// 设置卡片背景：iOS 26 用系统 clear 玻璃，旧系统回退原透明玻璃。
private struct SettingsCardGlassBackground: View {
    var body: some View {
        if #available(iOS 26, *) {
            Color.clear
                .glassEffect(.clear, in: .rect(cornerRadius: 22))
        } else {
            GlassBarBackground(radius: 22, transparent: true)
        }
    }
}

@MainActor
final class QRLoginModel: ObservableObject {
    @Published var qr: UIImage? = nil
    @Published var status = "正在获取二维码…"
    @Published var failed = false
    private var task: Task<Void, Never>?

    func start(onSuccess: @escaping (Int, String, Bool) -> Void) {
        task?.cancel()
        task = Task { await run(onSuccess) }
    }

    func stop() { task?.cancel() }

    /// 瞬时网络错误:4G/VPN 抖一下、超时、断连、服务端 5xx/限流、
    /// 响应解析失败(多为网关返回的非 JSON 页)。这类错误重试即可,
    /// 不能一次就判登录失败;业务错误与登录过期不算瞬时。
    private static func isTransient(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        if case APIError.failed(let message) = error {
            return message.hasPrefix("无法解析响应")
                || message.contains("HTTP 5")
                || message.contains("HTTP 429")
        }
        return false
    }

    private func run(_ onSuccess: (Int, String, Bool) -> Void) async {
        failed = false
        qr = nil
        status = "正在获取二维码…"
        do {
            // 获取 unikey:瞬时网络错误自动重试 3 次,再失败才提示。
            var key: String?
            var lastError: Error = APIError.failed("获取二维码失败")
            for attempt in 0..<3 {
                if attempt > 0 {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                }
                do {
                    let r = try await NeteaseAPI.shared.post(path: "/login/qrcode/unikey", body: ["type": 1])
                    guard let unikey = r["unikey"] as? String else {
                        throw APIError.failed("获取二维码失败")
                    }
                    key = unikey
                    break
                } catch {
                    if Task.isCancelled { return }
                    lastError = error
                    if !Self.isTransient(error) { throw error }
                }
            }
            guard let key else { throw lastError }
            var loginComps = URLComponents(
                string: "https://music.163.com/login")!
            loginComps.queryItems = [
                URLQueryItem(name: "codekey", value: key)]
            qr = Self.makeQR(loginComps.url?.absoluteString ?? "")
            status = "请用网易云音乐 App 扫码登录"

            // 轮询:瞬时网络错误不判失败,保持二维码与当前状态继续轮询,
            // 连续失败间隔退避 2→5 秒,成功一次清零;连续失败约 1 分钟
            // (≥15 次)才提示失败,避免真断网时无限等。
            var consecutiveFailures = 0
            while !Task.isCancelled {
                let interval = consecutiveFailures == 0
                    ? 2.0
                    : min(2.0 + Double(consecutiveFailures), 5.0)
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                let p: [String: Any]
                do {
                    // 轮询靠 code 800/801/802/803 区分等待/已扫码/过期/成功，
                    // 不能走 post 的统一非 200 校验，否则等待状态会被误判为错误。
                    p = try await NeteaseAPI.shared.post(path: "/login/qrcode/client/login",
                                                         body: ["key": key, "type": 1],
                                                         allowNon200Code: true)
                } catch {
                    if Task.isCancelled { return }
                    guard Self.isTransient(error) else { throw error }
                    consecutiveFailures += 1
                    if consecutiveFailures >= 15 { throw error }
                    continue
                }
                consecutiveFailures = 0
                switch (p["code"] as? Int) ?? (p["code"] as? NSNumber)?.intValue ?? Int(p["code"] as? String ?? "") ?? 0 {
                case 802:
                    status = "已扫码,请在手机上确认登录"
                case 803:
                    status = "登录中…"
                    // 扫码已成功:拉用户信息遇瞬时断网重试几次,
                    // 不要扫码成功了又因一次断网整体失败。
                    var user: (Int, String)?
                    var userError: Error = APIError.failed("获取用户信息失败")
                    for attempt in 0..<5 {
                        if attempt > 0 {
                            try await Task.sleep(nanoseconds: 2_000_000_000)
                        }
                        do {
                            let fetched = try await NeteaseAPI.shared.fetchCurrentUser()
                            guard fetched.0 > 0 else {
                                throw APIError.failed("获取用户信息失败")
                            }
                            user = fetched
                            break
                        } catch {
                            if Task.isCancelled { return }
                            userError = error
                            if !Self.isTransient(error),
                               !(error is APIError) { throw error }
                        }
                    }
                    guard let (uid, name) = user else { throw userError }
                    // 凭证落 Keychain 重试几次(cookie 可能晚到一拍);
                    // 仍失败也进登录态,但把结果告诉界面明示。
                    var persisted = NeteaseAPI.shared.persistSession()
                    for _ in 0..<2 where !persisted {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        persisted = NeteaseAPI.shared.persistSession()
                    }
                    onSuccess(uid, name, persisted)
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

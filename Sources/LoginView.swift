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
    @Namespace private var styleSegmentNamespace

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
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background { GlassBarBackground(radius: 16, transparent: true) }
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
                Button("刷新歌单") { dismiss() }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background { GlassBarBackground(radius: 18, transparent: true) }
                    .foregroundColor(.white)
                Button("退出登录") { showLogoutConfirmation = true }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background { GlassBarBackground(radius: 18, transparent: true) }
                    .foregroundColor(Color(red: 1.0, green: 0.62, blue: 0.62))
            }
            .font(.system(size: 13, weight: .medium))
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background { GlassBarBackground(radius: 22, transparent: true) }
    }

    private var functionsCard: some View {
        VStack(spacing: 0) {
            Toggle("锁定横屏模式", isOn: $store.autoLandscapePlayback)
            Divider().overlay(Color.white.opacity(0.13))
            Toggle("自动隐藏界面", isOn: $store.autoHideLandscapeUI)
            Divider().overlay(Color.white.opacity(0.13))
            Toggle("暂停时隐藏界面", isOn: $store.hideUIWhenPaused)
            Divider().overlay(Color.white.opacity(0.13))
            Toggle("播放光效", isOn: $store.playbackGlowEnabled)
            Divider().overlay(Color.white.opacity(0.13))
            VStack(alignment: .leading, spacing: 8) {
                Text("播放栏样式")
                    .font(.system(size: 15, weight: .medium))
                HStack(spacing: 3) {
                    ForEach(PlayerBarStyle.allCases, id: \.self) { style in
                        Button {
                            withAnimation(.easeInOut(duration: 0.30)) {
                                store.playerBarStyle = style
                            }
                        } label: {
                            Text(style.title)
                                .font(.system(size: 12, weight: store.playerBarStyle == style ? .semibold : .regular))
                                .foregroundColor(store.playerBarStyle == style ? .black : .white.opacity(0.75))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background {
                                    if store.playerBarStyle == style {
                                        Capsule().fill(
                                            LinearGradient(colors: [.white.opacity(0.92), .white.opacity(0.62)],
                                                           startPoint: .top, endPoint: .bottom))
                                            .matchedGeometryEffect(
                                                id: "styleSegmentThumb",
                                                in: styleSegmentNamespace)
                                    }
                                }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background {
                    Capsule().fill(Color.white.opacity(0.10))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.8))
                }
            }
            .padding(.vertical, 10)
            Divider().overlay(Color.white.opacity(0.13))
            HStack {
                Text("歌词封面同步")
                    .font(.system(size: 15, weight: .medium))
                Spacer()
                Text(librarySync.statusLine)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.6))
                    .lineLimit(1)
            }
            .padding(.vertical, 10)
        }
        .toggleStyle(LiquidGlassToggleStyle())
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background { GlassBarBackground(radius: 22, transparent: true) }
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
                    .background { GlassBarBackground(radius: 20, transparent: true) }
                    .foregroundColor(.white)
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
        for c in storage.cookies ?? [] where c.domain.contains("163.com") {
            storage.deleteCookie(c)
        }
        let d = UserDefaults.standard
        d.removeObject(forKey: "netease_uid")
        d.removeObject(forKey: "netease_name")
        d.removeObject(forKey: "netease_avatar")
        // 凭证在 Keychain：同步删除 Keychain 与旧明文条目。
        NeteaseAPI.clearSession()
        store.isLoggedIn = false
        store.loginSaveWarning = false
        store.uid = 0
        store.username = ""
        store.avatarUrl = ""
        store.albums = []
        store.songs = []
        if clearCache {
            // stop() 后再清:AudioFileCache.clear() 会保留正在播放的文件,
            // 而 stop 异步释放当前文件时 clearRequested 机制会兜底删掉它。
            CoverCache.shared.clearMemoryCache()
            Task {
                await AudioFileCache.shared.clear()
                await PersistentLibraryCache.clear(uid: oldUID)
                await LibrarySyncService.shared.resetAfterClear()
            }
        }
        model.start(onSuccess: success)
    }
}

/// C3 slim liquid-glass switch: 48x24 flat track, glowing edge when on.
private struct LiquidGlassToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 16) {
            configuration.label
                .font(.system(size: 15, weight: .medium))
                .lineLimit(1)

            Spacer(minLength: 8)

            Button {
                withAnimation(.easeInOut(duration: 0.28)) {
                    configuration.isOn.toggle()
                }
            } label: {
                ZStack {
                    Capsule()
                        .fill(Color.white.opacity(configuration.isOn ? 0.24 : 0.07))
                        .overlay {
                            Capsule().strokeBorder(
                                Color.white.opacity(configuration.isOn ? 0.65 : 0.20),
                                lineWidth: 1
                            )
                        }
                        .shadow(color: .white.opacity(configuration.isOn ? 0.25 : 0),
                                radius: 6, x: 0, y: 0)

                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [.white, Color(white: 0.82)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .shadow(color: .black.opacity(0.40), radius: 3, x: 0, y: 1)
                        .frame(width: 20, height: 20)
                        .offset(x: configuration.isOn ? 12 : -12)
                }
                .frame(width: 48, height: 24)
                .frame(width: 56, height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("设置开关")
            .accessibilityValue(configuration.isOn ? "开启" : "关闭")
            .accessibilityAddTraits(.isButton)
        }
        .frame(minHeight: 42)
        .animation(.easeInOut(duration: 0.28), value: configuration.isOn)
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
            qr = Self.makeQR("https://music.163.com/login?codekey=\(key)")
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

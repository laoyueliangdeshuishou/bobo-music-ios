import SwiftUI
import UIKit
import ThinkingOrbsKit
import CoreImage.CIFilterBuiltins

struct LoginView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = QRLoginModel()
    @State private var showLogoutConfirmation = false

    var body: some View {
        NavigationStack {
        ZStack {
            Color(red: 0.08, green: 0.06, blue: 0.1).ignoresSafeArea()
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
                        .background { GlassBarBackground(radius: 16) }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                if store.isLoggedIn {
                    ScrollView(.vertical) {
                        accountView
                            .padding(.top, 18)
                            .padding(.bottom, 24)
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
        .presentationDetents(store.isLoggedIn ? [.height(400), .large] : [.large])
    }

    private var accountView: some View {
        VStack(spacing: 24) {
            VStack(spacing: 12) {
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
            }

            VStack(spacing: 0) {
                Toggle("锁定横屏模式", isOn: $store.autoLandscapePlayback)
                Divider().overlay(Color.white.opacity(0.13))
                Toggle("自动隐藏界面", isOn: $store.autoHideLandscapeUI)
                Divider().overlay(Color.white.opacity(0.13))
                Toggle("播放光效", isOn: $store.playbackGlowEnabled)
                Divider().overlay(Color.white.opacity(0.13))
                VStack(alignment: .leading, spacing: 8) {
                    Text("播放栏样式")
                        .font(.system(size: 15, weight: .medium))
                    HStack(spacing: 3) {
                        ForEach(PlayerBarStyle.allCases, id: \.self) { style in
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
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
            }
            .toggleStyle(LiquidGlassToggleStyle())
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background { GlassBarBackground(radius: 22) }
            .padding(.horizontal, 28)

            HStack(spacing: 8) {
                // 关闭设置页即强制刷新歌单(见 ContentView onChange showLogin)。
                Button("刷新歌单") { dismiss() }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background { GlassBarBackground(radius: 20) }
                    .foregroundColor(.white)
                Button("退出登录") { showLogoutConfirmation = true }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background { GlassBarBackground(radius: 20) }
                    .foregroundColor(Color(red: 1.0, green: 0.62, blue: 0.62))
            }
            .font(.system(size: 14, weight: .medium))
            .buttonStyle(.plain)
            .padding(.horizontal, 28)
        }
        .alert("退出登录？", isPresented: $showLogoutConfirmation) {
            Button("取消", role: .cancel) {}
            Button("退出登录", role: .destructive) { logout() }
            Button("退出并清除缓存", role: .destructive) { logout(clearCache: true) }
        } message: {
            Text("退出后需要重新扫码登录，正在播放的音乐会停止。清除缓存会一并删除已下载的音频与封面。")
        }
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
                    .background { GlassBarBackground(radius: 20) }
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
            }
        }
        model.start(onSuccess: success)
    }
}

/// Neutral liquid-glass switch used by the account settings panel.
private struct LiquidGlassToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 16) {
            configuration.label
                .font(.system(size: 15, weight: .medium))
                .lineLimit(1)

            Spacer(minLength: 8)

            Button {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.68)) {
                    configuration.isOn.toggle()
                }
            } label: {
                ZStack {
                    Capsule()
                        .fill(configuration.isOn
                              ? Color.white.opacity(0.90)
                              : Color.white.opacity(0.25))
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay {
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: configuration.isOn
                                            ? [.white.opacity(0.25), .white.opacity(0.05), .black.opacity(0.05)]
                                            : [.white.opacity(0.19), .white.opacity(0.035), .black.opacity(0.20)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                                .padding(0.8)
                        }
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [.white.opacity(configuration.isOn ? 0.62 : 0.28),
                                                 .white.opacity(0.08),
                                                 .black.opacity(0.16)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 0.7
                                )
                        }

                    Circle()
                        .fill(configuration.isOn ? Color.black : Color.white)
                        .overlay {
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: configuration.isOn
                                            ? [.white.opacity(0.28), .white.opacity(0.05), .black.opacity(0.10)]
                                            : [.white.opacity(0.96), .white.opacity(0.56), .white.opacity(0.22)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                        }
                        .overlay(alignment: .top) {
                            Ellipse()
                                .fill(.white.opacity(0.76))
                                .frame(width: 13, height: 4)
                                .blur(radius: 1.1)
                                .padding(.top, 4)
                        }
                        .overlay {
                            Circle()
                                .strokeBorder(.white.opacity(0.76), lineWidth: 0.65)
                        }
                        .shadow(color: .black.opacity(0.28), radius: 3.5, x: 0, y: 2)
                        .frame(width: 22, height: 22)
                        .offset(x: configuration.isOn ? 9 : -9)
                }
                .frame(width: 44, height: 26)
                .shadow(color: .black.opacity(0.18), radius: 3, x: 0, y: 2)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("设置开关")
            .accessibilityValue(configuration.isOn ? "开启" : "关闭")
            .accessibilityAddTraits(.isButton)
        }
        .frame(minHeight: 42)
        .animation(.spring(response: 0.34, dampingFraction: 0.68), value: configuration.isOn)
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
                // 轮询靠 code 800/801/802/803 区分等待/已扫码/过期/成功，
                // 不能走 post 的统一非 200 校验，否则等待状态会被误判为错误。
                let p = try await NeteaseAPI.shared.post(path: "/login/qrcode/client/login",
                                                         body: ["key": key, "type": 1],
                                                         allowNon200Code: true)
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

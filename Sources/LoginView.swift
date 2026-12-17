import SwiftUI
import WebKit

struct LoginView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var statusText = "在下方完成登录，支持扫码、短信或密码"
    @State private var failed = false

    var body: some View {
        ZStack {
            Color(red: 0.08, green: 0.06, blue: 0.1).ignoresSafeArea()
            VStack(spacing: 0) {
                // 顶栏
                HStack {
                    Text("登录网易云音乐")
                        .font(.headline)
                        .foregroundColor(.white)
                    Spacer()
                    Button("取消") { dismiss() }
                        .foregroundColor(.white.opacity(0.6))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

                // 提示
                Text(statusText)
                    .font(.caption)
                    .foregroundColor(failed ? .red : .white.opacity(0.5))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)

                // 内嵌登录页
                WebLoginView { uid, name in
                    store.isLoggedIn = true
                    store.uid        = uid
                    store.username   = name
                    dismiss()
                } onError: { msg in
                    failed    = true
                    statusText = msg
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
        }
    }
}

// MARK: - WKWebView 包装

struct WebLoginView: UIViewRepresentable {
    var onLoggedIn: (Int, String) -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLoggedIn: onLoggedIn, onError: onError)
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero)
        webView.navigationDelegate = context.coordinator
        webView.backgroundColor    = .clear
        webView.isOpaque           = false
        context.coordinator.webView = webView

        if let url = URL(string: "https://music.163.com/#/login") {
            var req = URLRequest(url: url)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            webView.load(req)
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    // MARK: Coordinator
    class Coordinator: NSObject, WKNavigationDelegate {
        var onLoggedIn: (Int, String) -> Void
        var onError:    (String) -> Void
        weak var webView: WKWebView?
        private var timer: Timer?
        private var didLogin = false

        init(onLoggedIn: @escaping (Int, String) -> Void,
             onError:    @escaping (String) -> Void) {
            self.onLoggedIn = onLoggedIn
            self.onError    = onError
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            startPolling(webView)
        }

        private func startPolling(_ webView: WKWebView) {
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self, weak webView] _ in
                guard let self, let wv = webView else { return }
                self.checkLogin(wv)
            }
        }

        private func checkLogin(_ webView: WKWebView) {
            guard !didLogin else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.didLogin else { return }
                guard let musicU = cookies.first(where: { $0.name == "MUSIC_U" }) else { return }
                self.didLogin = true
                self.timer?.invalidate()

                // 同步所有 163.com cookie 到 URLSession
                for c in cookies where c.domain.contains("163.com") {
                    HTTPCookieStorage.shared.setCookie(c)
                }

                // 用 MUSIC_U 换取 uid/name
                Task {
                    do {
                        let (uid, name) = try await NeteaseAPI.shared.fetchCurrentUser()
                        await MainActor.run { self.onLoggedIn(uid, name) }
                    } catch {
                        let _ = musicU.value
                        await MainActor.run { self.onLoggedIn(0, "用户") }
                    }
                }
            }
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            DispatchQueue.main.async {
                self.onError("页面加载失败：\(error.localizedDescription)")
            }
        }
    }
}

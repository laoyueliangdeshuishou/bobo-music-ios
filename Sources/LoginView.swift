import SwiftUI
import CoreImage.CIFilterBuiltins

struct LoginView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = QRLoginModel()

    var body: some View {
        ZStack {
            Color(red: 0.08, green: 0.06, blue: 0.1).ignoresSafeArea()
            VStack(spacing: 20) {
                HStack {
                    Text("扫码登录网易云音乐")
                        .font(.headline)
                        .foregroundColor(.white)
                    Spacer()
                    Button("取消") { dismiss() }
                        .foregroundColor(.white.opacity(0.6))
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                Spacer()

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

                Spacer()
            }
        }
        .onAppear { model.start(onSuccess: success) }
        .onDisappear { model.stop() }
    }

    private func success(_ uid: Int, _ name: String) {
        store.isLoggedIn = true
        store.uid = uid
        store.username = name
        dismiss()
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

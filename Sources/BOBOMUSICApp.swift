import SwiftUI
import UIKit

@MainActor
final class AppOrientationDelegate: NSObject, UIApplicationDelegate {
    /// 在 UIKit 计算窗口方向时直接提供当前播放方向，
    /// 避免只依赖 SwiftUI View 出现后的 onAppear / scenePhase 回调。
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        if UserDefaults.standard.bool(forKey: "bobo_auto_landscape_playback"),
           AudioPlayer.shared.isPlaying {
            return [.landscapeLeft, .landscapeRight]
        }
        return [.portrait, .landscapeLeft, .landscapeRight]
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        // 前台恢复早期同步一次方向；UIKit 同时会通过上面的方向策略查询允许方向。
        PlaybackOrientation.apply(
            isPlaying: AudioPlayer.shared.isPlaying,
            enabled: UserDefaults.standard.bool(forKey: "bobo_auto_landscape_playback")
        )
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        // 处理从后台恢复时 scene 已激活后才可提交的几何方向请求。
        PlaybackOrientation.apply(
            isPlaying: AudioPlayer.shared.isPlaying,
            enabled: UserDefaults.standard.bool(forKey: "bobo_auto_landscape_playback")
        )
    }
}

@main
struct BOBOMUSICApp: App {
    @UIApplicationDelegateAdaptor(AppOrientationDelegate.self) private var appDelegate
    @StateObject private var store = AppStore()

    init() {
        // 启动时恢复已保存的登录状态
        NeteaseAPI.restoreSession()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
        }
    }
}

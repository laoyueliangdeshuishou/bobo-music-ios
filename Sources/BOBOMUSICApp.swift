import SwiftUI
import UIKit

@MainActor
final class AppOrientationDelegate: NSObject, UIApplicationDelegate {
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
        PlaybackOrientation.apply(
            isPlaying: AudioPlayer.shared.isPlaying,
            enabled: UserDefaults.standard.bool(forKey: "bobo_auto_landscape_playback")
        )
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        PlaybackOrientation.apply(
            isPlaying: AudioPlayer.shared.isPlaying,
            enabled: UserDefaults.standard.bool(forKey: "bobo_auto_landscape_playback")
        )
        // 中断结束时系统未建议自动恢复（如用户手动挂断来电）的情况下，
        // App 重新进入前台后在这里补充恢复播放
        AudioPlayer.shared.resumeIfPendingAfterInterruption()
    }
}

@main
struct BOBOMUSICApp: App {
    @UIApplicationDelegateAdaptor(AppOrientationDelegate.self) private var appDelegate
    @StateObject private var store = AppStore()

    init() {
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

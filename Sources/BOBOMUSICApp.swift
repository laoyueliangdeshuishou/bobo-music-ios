import SwiftUI

@main
struct BOBOMUSICApp: App {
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

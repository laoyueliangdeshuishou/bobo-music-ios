import SwiftUI

struct ListenStatsView: View {
    @State private var values: [String: String] = [:]
    @State private var isLoading = false
    @State private var error = ""
    @State private var selectedYear = Calendar.current.component(.year, from: Date()) - 1

    private let sections: [(String, String)] = [
        ("total", "网易云总收听时长"),
        ("week", "本周收听时长"),
        ("month", "本月收听时长"),
        ("monthRank", "本月歌曲播放排行"),
        ("monthReport", "本月听歌报告"),
        ("yearFootprint", "年度听歌足迹"),
        ("yearReport", "年度听歌报告")
    ]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("这里只读取网易云服务端统计数据，不会人为修改统计数字。播放上报已被接口接受，也不代表统计已经入账。")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.65))
                        .padding(14)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))

                    HStack {
                        Text("年度")
                            .foregroundColor(.white.opacity(0.7))
                        Picker("年度", selection: $selectedYear) {
                            ForEach((2017...Calendar.current.component(.year, from: Date()) - 1).reversed(), id: \.self) { year in
                                Text(String(year)).tag(year)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(.white)
                        Spacer()
                        Button {
                            Task { await refresh() }
                        } label: {
                            Label(isLoading ? "读取中" : "刷新", systemImage: "arrow.clockwise")
                        }
                        .disabled(isLoading)
                        .foregroundColor(.white)
                    }

                    ForEach(sections, id: \.0) { key, title in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(title)
                                .font(.headline)
                                .foregroundColor(.white)
                            Text(values[key] ?? "尚未读取")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.white.opacity(0.72))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    if !error.isEmpty {
                        Text(error).font(.footnote).foregroundColor(.red)
                    }
                }
                .padding(18)
            }
        }
        .navigationTitle("听歌统计验证")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
    }

    @MainActor
    private func refresh() async {
        guard NeteaseAPI.shared.isLoggedIn(), let uid = NeteaseAPI.shared.savedUID else {
            error = "网易云登录状态已失效，请重新登录。"
            return
        }
        isLoading = true
        error = ""
        defer { isLoading = false }
        do {
            let result = try await NeteaseAPI.shared.fetchListenStats(year: selectedYear)
            guard NeteaseAPI.shared.savedUID == uid, NeteaseAPI.shared.isLoggedIn() else {
                error = "查询期间账号状态发生变化，已停止显示结果。"
                return
            }
            values = result
        } catch let caughtError {
            error = caughtError.localizedDescription
        }
    }
}

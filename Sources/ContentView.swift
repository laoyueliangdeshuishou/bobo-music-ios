import SwiftUI
import UIKit
import BorderBeamKit
import ThinkingOrbsKit

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showLogin = false
    /// 服务器下发首页板块的当前选中项（仅高亮，不改轮播内容结构）。
    @State private var selectedSectionID: String?
    /// 本次启动已关掉的维护提示签名；内容变化会重新弹。
    @State private var dismissedMaintenanceSignature = ""
    @State private var showLyrics = false
    @State private var locateTick = 0
    /// 双击播放栏回第一张封面(首页)的触发信号,与点封面定位当前播放分开。
    @State private var homeTick = 0
    @State private var transitionStage: PlaybackTransitionStage = .idle
    @State private var transitionTask: Task<Void, Never>?
    /// 层级展开看门狗:与 transitionTask 独立,展开任务被任何路径取消时
    /// 负责把 stage 强制推到 .reflection,不得长期只显中心封面。
    @State private var transitionWatchdogTask: Task<Void, Never>?
    @State private var immersiveTask: Task<Void, Never>?
    @State private var isImmersiveHidden = false
    /// 暂停隐藏界面的唤回标记:暂停隐藏中滑动/点封面先唤回 UI 操作,
    /// 播放/暂停状态一变化就重置,下次暂停重新隐藏。
    @State private var pausedUIRevealed = false
    /// isPlaying 镜像:ContentView 不整体观察 player,用它驱动暂停隐藏重绘。
    @State private var isPlayingMirror = false
    @State private var immersiveUIHeldUntilDoubleTap = false
    /// 最近一次双击切换歌词的时间：同一次双击不再触发沉浸 UI 切换。
    @State private var lastLyricsToggle = Date.distantPast
    /// 不整体观察 player:进度每 0.5 秒发布,若 ContentView 观察它,
    /// 整页(含轮播)会被牵连重绘。这里只订阅 isPlaying 变化,
    /// 其余状态在事件回调里直接读。
    private let player = AudioPlayer.shared
    /// 搜索态:播放栏搜索图标旁出现 ✕,轮播显示搜索结果;
    /// 点 ✕ 才退出,播放中的搜索歌曲不中断。
    @State private var isSearchMode = false
    /// 输入框只在输入状态显示:失焦/点别处/滑动封面/开始播放自动隐藏,
    /// 再点搜索图标重新出现。
    @State private var showSearchField = false
    @State private var searchText = ""
    /// 搜索框右边的「全局」开关:没选默认只搜我的歌单,选了搜全网易云;
    /// 不持久化,退出搜索回默认。
    @State private var isGlobalSearch = false
    @State private var searchTask: Task<Void, Never>?
    /// 滑动/点按封面后延迟 120ms 再收键盘的兜底任务(组合防御
    /// 一层,几乎无感):让拖动起始帧先稳定,键盘事务不与拖动
    /// 首帧状态变化同帧叠加。重新打开搜索框/退出搜索时取消。
    @State private var hideSearchFieldTask: Task<Void, Never>?
    /// 新一轮搜索结果令牌:首批结果应用时递增,轮播据此重置中心;
    /// 续拉追加不递增,中心不跳。
    @State private var searchGeneration = 0
    /// 全局搜索结果缓存(关键词 -> 已拉到的全部结果含续拉页),
    /// 同一关键词重复搜秒出,不再请求接口。
    @State private var globalSearchCache: [String: GlobalSearchCacheEntry] = [:]
    /// 当前全局搜索的分页状态(关键词/下一页 offset/是否还有更多)。
    @State private var globalKeyword = ""
    @State private var globalNextOffset = 0
    @State private var globalHasMore = false
    @State private var isLoadingMoreGlobal = false
    @State private var loadMoreTask: Task<Void, Never>?
    /// 续拉失败冷却:失败后 10 秒内不再自动续拉,静默保留现有结果。
    @State private var loadMoreFailedAt: Date?
    @FocusState private var searchFieldFocused: Bool
    /// 歌单加载中又收到强制刷新(登录成功/关设置页)时先记下,
    /// 当前加载一结束立刻补跑,不能直接丢掉导致歌单一直空。
    @State private var loadLikedPendingForce = false
    private struct GlobalSearchCacheEntry {
        var songs: [NeteaseSong]
        var nextOffset: Int
        var hasMore: Bool
    }

    /// 有关键词的搜索态就显示搜索结果(可为空,不闪回歌单);
    /// 关键词为空时回歌单浏览。新结果到达前保留旧结果,不闪。
    private var hasSearchKeyword: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var displayAlbums: [NeteaseAlbum] {
        effectiveSearchMode ? store.searchAlbums : store.albums
    }
    private var effectiveSearchMode: Bool {
        isSearchMode && hasSearchKeyword
    }
    /// 暂停时隐藏界面(新开关):暂停且未唤回时隐藏全部 UI,
    /// 只保留封面轮播与标题(标题在暂停时本就保持显示)。
    /// 搜索输入中、设置页打开时不藏;与播放中自动隐藏互不影响。
    private var isPausedUIHidden: Bool {
        store.hideUIWhenPaused && !isPlayingMirror
            && store.currentSong != nil
            && !showSearchField && !showLogin && !pausedUIRevealed
    }

    var body: some View {
        ZStack {
            ThemeBackgroundView()

            if store.albums.isEmpty && !effectiveSearchMode {
                VStack(spacing: 16) {
                    if store.isLoading {
                        ThinkingOrb(state: .searching, size: .px64, theme: .dark)
                    } else {
                        Image(systemName: "music.note.list")
                            .font(.system(size: 48, weight: .light))
                            .opacity(0.4)
                            .accessibilityHidden(true)
                    }
                    // 空态文案服务器下发优先（emptyStateTitle），
                    // 未登录保留登录引导内置文案；副标题空则隐藏。
                    Text(store.isLoading
                         ? "正在加载…"
                         : (store.isLoggedIn
                            ? (store.remoteConfig.emptyStateTitle
                               ?? "歌单还没加载出来，点这里重试")
                            : "点左上角登录网易云音乐"))
                        .font(.subheadline)
                        .opacity(0.6)
                    if !store.isLoading,
                       let subtitle = store.remoteConfig.emptyStateSubtitle {
                        Text(subtitle)
                            .font(.caption)
                            .opacity(0.45)
                    }
                }
                .foregroundColor(themeManager.current.foreground)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    if store.isLoggedIn && !store.isLoading {
                        loadLiked(force: true)
                    }
                }
            } else {
                // 不再用 locateTick 重建视图,而是把它作为触发信号传入,由转盘自己平滑滑动
                // 歌词由轮播内部渲染:双击中心封面切换,只占中心封面
                // 方块那一块,顶部与播放栏完全不变,不是单开一页。
                AlbumCarouselView(albums: displayAlbums, transitionStage: transitionStage, locateTick: locateTick, homeTick: homeTick, isImmersive: isImmersiveHidden, showLyrics: $showLyrics, isSearchMode: effectiveSearchMode, searchGeneration: searchGeneration, onNearEnd: { loadMoreGlobalIfNeeded() }, onUserInteraction: { if isPausedUIHidden { pausedUIRevealed = true }; hideSearchFieldDeferred(); scheduleImmersiveHide() }, onLyricsToggle: { lastLyricsToggle = Date() })
                    .id(store.uid)
                    .ignoresSafeArea()
                    // 搜索框显隐的动画绝不能波及轮播:滑动封面触发收键盘时,
                    // 若卡片的 position/rotation3D 被隐式动画插值,封面会
                    // 散开拉伸变形(真机录屏已证实)。这里明确关掉。
                    .animation(nil, value: showSearchField)
            }

            VStack(spacing: 0) {
                Spacer()

                if showSearchField {
                    searchField
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if let song = store.currentSong {
                    NowPlayingBar(song: song, isImmersiveHidden: isImmersiveHidden, onLocate: { locateTick += 1 },
                                  onHome: { goCoverHome() },
                                  isSearchMode: isSearchMode,
                                  onSearch: { openSearchField() },
                                  onExitSearch: { exitSearch() })
                        .padding(.horizontal, 16)
                        // 横屏整体下移:播放栏贴近底边一点,给封面顶部让位。
                        .padding(.bottom, verticalSizeClass == .compact ? 6 : 14)
                        .opacity((isImmersiveHidden || isPausedUIHidden) ? 0 : 1)
                        .allowsHitTesting(!isImmersiveHidden && !isPausedUIHidden)
                        .animation(.easeInOut(duration: 0.42), value: isImmersiveHidden)
                        .animation(.easeInOut(duration: 0.42), value: isPausedUIHidden)
                }
            }
            // 搜索框显隐动画只作用于底部这一摞(输入框+播放栏),
            // 不再挂在根 ZStack 上——挂根上会把轮播卡片的
            // position/rotation3D 一并隐式动画,滑动收键盘时封面散开拉伸。
            .animation(.easeInOut(duration: 0.25), value: showSearchField)

            // 雪花从封面和播放栏表面飘过(不拦截触摸),歌词时
            // 继续飘;登录/设置 sheet 遮挡时停帧省电。
            ThemeSnowOverlayView(paused: showLogin)
        }
        // 服务器下发首页标题 + 板块条：标题下发非空或有可见板块时
        // 才出现；空板块数组保持内置布局（无板块条）。沉浸/暂停隐藏/
        // 搜索时不显示，不参与轮播布局计算。
        .overlay(alignment: .top) {
            if (store.remoteConfig.hasServerHomeTitle
                || !store.remoteConfig.visibleHomeSections.isEmpty)
                && !isImmersiveHidden && !isPausedUIHidden
                && !effectiveSearchMode {
                VStack(spacing: 8) {
                    Text(store.remoteConfig.homeTitle)
                        .font(.headline)
                        .foregroundColor(themeManager.current.foreground)
                        .lineLimit(1)
                    if !store.remoteConfig.visibleHomeSections.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(
                                    store.remoteConfig.visibleHomeSections,
                                    id: \.stableID
                                ) { section in
                                    let selected = (selectedSectionID
                                        ?? store.remoteConfig
                                            .visibleHomeSections.first?
                                            .stableID) == section.stableID
                                    Button {
                                        selectedSectionID = section.stableID
                                    } label: {
                                        VStack(spacing: 1) {
                                            Text(store.remoteConfig
                                                .sectionTitle(section))
                                                .font(.subheadline.weight(
                                                    selected ? .semibold
                                                             : .regular))
                                                .lineLimit(1)
                                            if let subtitle = store
                                                .remoteConfig
                                                .sectionSubtitle(section) {
                                                Text(subtitle)
                                                    .font(.caption2)
                                                    .lineLimit(1)
                                                    .opacity(0.75)
                                            }
                                        }
                                        .foregroundColor(selected
                                            ? store.remoteConfig.accentTextColor
                                            : themeManager.current.foreground)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 7)
                                        .background {
                                            if selected {
                                                Capsule().fill(store
                                                    .remoteConfig.accentColor)
                                            } else {
                                                GlassBarBackground(radius: 20)
                                            }
                                        }
                                        .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }
                .padding(.top, 12)
                .animation(.easeInOut(duration: 0.42),
                           value: isImmersiveHidden)
            }
        }
        // 账号入口独立悬浮在主界面上层，不参与轮播过渡阶段的显隐与布局计算。
        .overlay(alignment: .topLeading) {
            Button { showLogin = true } label: {
                ZStack {
                    LiquidGlassCircle(diameter: 42)
                    if store.isLoggedIn && !store.avatarUrl.isEmpty {
                        Cover(key: store.avatarUrl)
                            .frame(width: 42, height: 42)
                            .clipShape(Circle())
                    } else {
                        Image(systemName: store.isLoggedIn
                              ? "person.crop.circle.fill" : "info.circle")
                            .font(.system(size: 22))
                            .foregroundColor(themeManager.current.foreground)
                    }
                }
                .shadow(color: .black.opacity(0.28), radius: 10, y: 3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.isLoggedIn ? "账号与设置" : "登录")
            .padding(.leading, 20)
            .padding(.top, 12)
            .zIndex(10)
            .opacity((isImmersiveHidden || isPausedUIHidden) ? 0 : 1)
            .allowsHitTesting(!isImmersiveHidden && !isPausedUIHidden)
            .animation(.easeInOut(duration: 0.42), value: isImmersiveHidden)
            .animation(.easeInOut(duration: 0.42), value: isPausedUIHidden)
        }
        // 错误提示浮层：播放失败、登录过期、刷新失败都经 store.errorText 在这里展示，
        // 几秒后自动消失（见下方 onChange）。
        .overlay(alignment: .bottom) {
            if !store.errorText.isEmpty {
                Text(store.errorText)
                    .font(.subheadline)
                    .foregroundColor(themeManager.current.foreground)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background { GlassBarBackground(radius: 24) }
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 3)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 96)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    // 动画只挂浮层自身,不挂根视图,免得变化时波及轮播卡片变换。
                    .animation(.easeInOut(duration: 0.25), value: store.errorText)
            }
        }
        // 服务器公告/版本提醒横幅：可关闭，同一条关闭后不再弹；沉浸隐藏时不显示。
        .overlay(alignment: .top) {
            if !store.bannerText.isEmpty && !isImmersiveHidden && !isPausedUIHidden {
                HStack(spacing: 10) {
                    Image(systemName: "megaphone.fill")
                        .font(.caption)
                        .accessibilityHidden(true)
                        .foregroundColor(store.remoteConfig.accentColor)
                    Text(store.bannerText)
                        .font(.subheadline)
                        .foregroundColor(themeManager.current.foreground)
                        .multilineTextAlignment(.leading)
                    Button { store.dismissBanner() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.white.opacity(0.55))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭公告")
                }
                .padding(.leading, 16)
                .padding(.trailing, 4)
                .padding(.vertical, 2)
                .background { GlassBarBackground(radius: 24) }
                .shadow(color: .black.opacity(0.28), radius: 10, y: 3)
                .padding(.horizontal, 24)
                .padding(.top, 64)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: store.bannerText)
            }
        }
        .onChange(of: store.errorText) { text in
            guard !text.isEmpty else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if store.errorText == text { store.errorText = "" }
            }
        }
        // 浅色主题状态栏改深色字(白字压浅粉看不清);默认/深色
        // 主题传 nil 保持原外观,不强制改系统外观。
        .preferredColorScheme(themeManager.current.isLightBackground
                              ? .light : nil)
        .statusBarHidden(isImmersiveHidden)
        .persistentSystemOverlays(isImmersiveHidden ? .hidden : .visible)
        // 双击沉浸 UI 切换。双击中心封面/歌词方块是切换歌词,
        // 那次双击会先记录 lastLyricsToggle,这里延迟一小步判定,
        // 同一次双击不重复触发沉浸切换。
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                guard Date().timeIntervalSince(lastLyricsToggle) > 0.25 else { return }
                if isImmersiveHidden {
                    revealImmersiveUI(reschedule: false)
                    immersiveUIHeldUntilDoubleTap = true
                } else if immersiveUIHeldUntilDoubleTap {
                    immersiveUIHeldUntilDoubleTap = false
                    withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.55)) {
                        isImmersiveHidden = true
                    }
                }
            }
        })
        .sheet(isPresented: $showLogin) {
            LoginView().environmentObject(store)
        }
        // 主题强调色：按钮/高亮跟随服务器下发（坏值已回内置）。
        .tint(themeManager.current.isDefault
              ? store.remoteConfig.accentColor
              : themeManager.current.accent)
        // 维护提示：enabled 时启动弹出，可关掉进本地离线播放，
        // 不锁死界面；同一条本次启动关掉后不再弹，内容变了再弹。
        .alert(
            store.remoteConfig.maintenanceTitle,
            isPresented: Binding(
                get: {
                    store.remoteConfig.maintenanceEnabled
                        && dismissedMaintenanceSignature
                            != store.remoteConfig.maintenanceSignature
                },
                set: { presented in
                    if !presented {
                        dismissedMaintenanceSignature =
                            store.remoteConfig.maintenanceSignature
                    }
                })
        ) {
            Button("知道了，离线播放", role: .cancel) {}
        } message: {
            Text(store.remoteConfig.maintenanceMessage)
        }
        .onAppear(perform: bootstrap)
        .onDisappear {
            immersiveTask?.cancel()
            transitionWatchdogTask?.cancel()
            transitionWatchdogTask = nil
        }
        .onChange(of: transitionStage) { stage in
            // 只要进入未完全展开的阶段就武装看门狗:正常展开约 0.4 秒
            // 到 .reflection,超时未到说明展开任务被取消/事件丢失,强制展开。
            if stage == .center || stage == .near || stage == .far {
                armTransitionWatchdog()
            }
        }
        .onChange(of: verticalSizeClass) { sizeClass in
            if sizeClass == .compact {
                revealLandscapeLayers()
                scheduleImmersiveHide()
            } else {
                withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.30)) {
                    transitionStage = .idle
                }
                scheduleImmersiveHide()
            }
        }
        .onReceive(player.$isPlaying) { isPlaying in
            isPlayingMirror = isPlaying
            // 播放/暂停一变化就重置唤回:下次暂停按开关重新隐藏。
            pausedUIRevealed = false
            if isPlaying { hideSearchField() }
            if isPlaying {
                immersiveUIHeldUntilDoubleTap = false
                scheduleImmersiveHide()
            } else {
                restoreImmersiveUI()
            }
        }
        .onChange(of: store.autoHideLandscapeUI) { enabled in
            if enabled { scheduleImmersiveHide() } else { restoreImmersiveUI() }
        }
        .onChange(of: store.manualTrackChangeToken) { _ in
            // 只响应用户主动切歌；自然播放结束的自动连播不会唤醒 UI。
            revealImmersiveUI(reschedule: true)
        }
        .onChange(of: store.autoLandscapePlayback) { enabled in
            // 锁定横屏模式:打开立即横屏锁定(不等播放),关掉恢复跟随方向。
            if enabled {
                requestLockedLandscape()
            } else {
                releaseToSystemOrientation()
            }
            scheduleImmersiveHide()
        }
        .onChange(of: showLogin) { shown in
            if !shown && store.isLoggedIn {
                // 登录或设置页关闭是用户主动动作，强制刷新不受节流限制，
                // 也是外部增删歌曲后手动同步的入口。
                loadLiked(force: true)
            }
        }
        .onChange(of: store.isLoggedIn) { loggedIn in
            if loggedIn {
                if store.avatarUrl.isEmpty { refreshAvatar() }
                // 登录成功立刻拉歌单(不等关 sheet):关 sheet 时
                // onAppear/bootstrap 的时序曾把这次加载冲掉,
                // 设置里已登录、主界面歌单却一直空。
                loadLiked(force: true)
            } else {
                // 退出清搜索/歌词残留（纯状态重置，无界面变化）。
                exitSearch()
                globalSearchCache = [:]
                showLyrics = false
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                store.refreshRemoteConfig()
                if store.autoLandscapePlayback { requestLockedLandscape() }
                armTransitionWatchdog()
                if store.isLoggedIn {
                    loadLiked()
                    store.retryPendingPlayHistory()
                }
                // 回到前台时检测 AVPlayerItem 是否已失败。仅原本有播放
                // 意图（isPlaying）才自动重拉续播并保留进度；暂停状态
                // 只标记待恢复，不擅自开播、不丢进度，下次点播放时由
                // resume() 原地重拉 seek 回原位置。
                if !player.isStopped, player.currentItemFailed, let song = store.currentSong {
                    if player.isPlaying {
                        AudioPlayer.shared.evictAddress(for: song.id)
                        store.play(song, startAt: max(0, player.currentSeconds))
                    } else {
                        player.markNeedsRecovery()
                    }
                }
            }
        }
        .onChange(of: store.currentSong?.id) { _ in
            preloadNext()
        }
        .onChange(of: searchFieldFocused) { focused in
            if !focused { showSearchField = false }
        }
        .onChange(of: searchText) { text in
            scheduleSearch(text)
        }
    }

    /// 以 UIKit 窗口场景的实际方向为准，避免首次自动旋转时
    /// SwiftUI 的 verticalSizeClass 更新晚于方向请求，导致隐藏任务错过时机。
    private var isLandscapeInterfaceActive: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains { scene in
                (scene.activationState == .foregroundActive ||
                 scene.activationState == .foregroundInactive) &&
                scene.interfaceOrientation.isLandscape
            }
    }

    /// 自动隐藏界面:横竖屏都适用,只看播放状态与开关,不再要求横屏/锁定。
    private var canUseImmersiveMode: Bool {
        player.isPlaying && store.autoHideLandscapeUI
    }

    private func scheduleImmersiveHide() {
        immersiveTask?.cancel()
        // 输入状态不自动隐藏界面,键盘与输入框保持可见。
        guard !showSearchField else { return }
        guard !immersiveUIHeldUntilDoubleTap else { return }
        guard store.autoHideLandscapeUI else {
            restoreImmersiveUI()
            return
        }
        // 首次点击播放时取址/建 item 是异步的,点按当下 isPlaying 还是
        // false;旧逻辑此时直接取消计时,若随后 isPlaying 变化被旋转/
        // 交互等回调覆盖,UI 就一直不隐藏。改为武装等待:等播放真正
        // 开始后再稳定 2 秒隐藏,横竖屏一致;30 秒内没开始播放则放弃。
        immersiveTask = Task { @MainActor in
            var waited: Double = 0
            while !Task.isCancelled, waited < 30 {
                if canUseImmersiveMode {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, canUseImmersiveMode,
                          !immersiveUIHeldUntilDoubleTap else { return }
                    withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.55)) {
                        isImmersiveHidden = true
                    }
                    return
                }
                guard store.autoHideLandscapeUI else { return }
                try? await Task.sleep(nanoseconds: 500_000_000)
                waited += 0.5
            }
        }
    }

    private func restoreImmersiveUI() {
        immersiveUIHeldUntilDoubleTap = false
        immersiveTask?.cancel()
        immersiveTask = nil
        guard isImmersiveHidden else { return }
        withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.42)) {
            isImmersiveHidden = false
        }
    }

    private func revealImmersiveUI(reschedule: Bool) {
        restoreImmersiveUI()
        if reschedule { scheduleImmersiveHide() }
    }

    /// 锁定横屏模式:打开/启动即请求横屏并锁定,不等播放;暂停/停止不回竖屏。
    private func requestLockedLandscape() {
        // 已处于横屏时保留现有轮播层级,避免先隐藏侧边封面再重新显示。
        // 注意不能在这里 cancel transitionTask:冷启动锁定横屏时,
        // bootstrap 先把 stage 置 .center(只显主封面)并请求旋转,
        // 旋转完成 onChange 启动 reveal 展开任务;紧接着 scenePhase
        // 变 active 又调用本函数,若取消展开任务且 stage 还停在
        // .center,侧边封面就永远不显示(重启只看到主封面)。
        // verticalSizeClass 已是 compact 说明布局已横屏,即使
        // interfaceOrientation 还滞后报竖屏,也不能走下面取消展开
        // 任务的路径:旋转完成后 sizeClass 不再变化、scenePhase 也
        // 不再变化,stage 会永久卡在 .center 只显主封面(真机复现)。
        if isLandscapeInterfaceActive || verticalSizeClass == .compact {
            PlaybackOrientation.apply(locked: true)
            // .idle/.reflection = 全部可见;中间阶段 = 展开被打断,重新展开。
            if transitionStage == .center || transitionStage == .near
                || transitionStage == .far {
                revealLandscapeLayers()
            }
            armTransitionWatchdog()
            return
        }
        transitionTask?.cancel()
        withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.30)) {
            transitionStage = .center
        }
        PlaybackOrientation.apply(locked: true)
        armTransitionWatchdog()
    }

    /// 层级展开兜底:stage 停在 .center/.near/.far 超过约 2 秒就强制
    /// 展开到 .reflection(侧卡+倒影全显)。合法停留只有旋转过渡的
    /// 约 0.4 秒;歌词/沉浸不依赖 stage,不受影响。看门狗独立于
    /// transitionTask,展开任务被方向请求/scenePhase 等路径取消时
    /// 它不会被连带取消;重复武装不重置计时,避免事件连发推迟兜底。
    private func armTransitionWatchdog() {
        guard transitionWatchdogTask == nil else { return }
        transitionWatchdogTask = Task { @MainActor in
            defer { transitionWatchdogTask = nil }
            for attempt in 0..<6 {
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard !Task.isCancelled else { return }
                guard transitionStage == .center || transitionStage == .near
                        || transitionStage == .far else { return }
                if attempt >= 2 {
                    // 约 2.1 秒仍未展开:不再等任何事件,直接全显。
                    withAnimation(.easeInOut(duration: 0.46)) {
                        transitionStage = .reflection
                    }
                    return
                }
                if isLandscapeInterfaceActive || verticalSizeClass == .compact {
                    revealLandscapeLayers()
                }
            }
            if transitionStage == .center || transitionStage == .near
                || transitionStage == .far {
                withAnimation(.easeInOut(duration: 0.46)) {
                    transitionStage = .reflection
                }
            }
        }
    }

    /// 关闭锁定横屏后释放方向锁定,让 iOS 根据设备姿态自行决定方向。
    private func releaseToSystemOrientation() {
        transitionTask?.cancel()
        withAnimation(.easeOut(duration: 0.22)) {
            transitionStage = .idle
        }
        PlaybackOrientation.apply(locked: false)
    }

    /// 横屏系统布局稳定后按层级展开：中心 -> 近侧 -> 远侧 -> 倒影。
    /// 横屏系统布局稳定后按层级展开：中心 -> 近侧 -> 远侧 -> 倒影。
    private func revealLandscapeLayers() {
        transitionTask?.cancel()
        transitionTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.timingCurve(0.22, 0.72, 0.18, 1, duration: 0.34)) {
                transitionStage = .near
            }
            try? await Task.sleep(nanoseconds: 110_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.38)) { transitionStage = .far }
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.46)) { transitionStage = .reflection }
        }
    }

    // MARK: - 搜索

    /// 与播放栏一样长、左右对齐的输入框,叠在播放栏上方。
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.white.opacity(0.65))
            TextField("搜索歌曲、歌手", text: $searchText)
                .focused($searchFieldFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .foregroundColor(.white)
                .onSubmit { scheduleSearch(searchText, immediate: true) }
            LiquidButton(id: "global", coordinator: nil) {
                isGlobalSearch.toggle()
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    scheduleSearch(searchText, immediate: true)
                }
            } label: {
                Text("全局")
                    .font(.system(size: 13, weight: isGlobalSearch ? .bold : .regular))
                    .foregroundColor(isGlobalSearch ? .white : .white.opacity(0.55))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background {
                        // 始终透明底:选中靠白色加粗字+更亮描边区分,
                        // 未选半透明字+淡描边。
                        Capsule().fill(Color.clear)
                            .overlay(Capsule().strokeBorder(
                                Color.white.opacity(isGlobalSearch ? 0.9 : 0.25),
                                lineWidth: isGlobalSearch ? 1.2 : 0.8))
                    }
                    .contentShape(Capsule())
            }
            .accessibilityLabel("全局搜索")
            .accessibilityAddTraits(isGlobalSearch ? .isSelected : [])
            .animation(.easeInOut(duration: 0.2), value: isGlobalSearch)
        }
        .padding(.leading, 18)
        .padding(.trailing, 6)
        .frame(height: 46)
        .frame(maxWidth: 400)
        .background { GlassBarBackground(radius: 23) }
        .overlay {
            // 聚焦时边框液态亮起:细亮边,不加粗。
            Capsule().strokeBorder(
                Color.white.opacity(searchFieldFocused ? 0.55 : 0),
                lineWidth: 1)
        }
        .animation(.easeInOut(duration: 0.25), value: searchFieldFocused)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func openSearchField() {
        pausedUIRevealed = true
        hideSearchFieldTask?.cancel()
        isSearchMode = true
        restoreImmersiveUI()
        immersiveTask?.cancel()
        showSearchField = true
        DispatchQueue.main.async { searchFieldFocused = true }
    }

    private func hideSearchField() {
        hideSearchFieldTask?.cancel()
        guard showSearchField else { return }
        showSearchField = false
        searchFieldFocused = false
    }

    /// 滑动/点按封面触发的收键盘:延迟 120ms 兜底(组合防御),
    /// 远短于 283 的停稳+450ms,几乎无感;期间重新打开搜索框
    /// 或退出搜索会取消,不误收。
    private func hideSearchFieldDeferred() {
        guard showSearchField else { return }
        hideSearchFieldTask?.cancel()
        hideSearchFieldTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            hideSearchField()
        }
    }

    /// 点 ✕ 退出搜索:轮播回歌单,正在放的歌继续不中断。
    /// 双击播放栏歌名/空白区回第一张封面(首页):关歌词、退搜索、
    /// 轮播定位第一项。无提示、无角标(佬明确不要)。
    /// 回正在播放歌曲的封面是点播放栏封面(onLocate),两者别混。
    private func goCoverHome() {
        showLyrics = false
        if isSearchMode { exitSearch() }
        hideSearchField()
        homeTick += 1
    }

    private func exitSearch() {
        searchTask?.cancel()
        loadMoreTask?.cancel()
        isLoadingMoreGlobal = false
        globalKeyword = ""
        globalNextOffset = 0
        globalHasMore = false
        hideSearchField()
        isSearchMode = false
        isGlobalSearch = false
        searchText = ""
        store.searchSongs = []
        store.exitSearchPlaybackQueue()
        scheduleImmersiveHide()
    }

    /// 本地搜打字即出结果(无防抖);全局搜防抖约 500ms 防风控,
    /// 回车/切换「全局」立即搜,缓存命中秒出。无结果不弹文字提示,
    /// 轮播显示空结果不闪回歌单;新结果到达前保留旧结果。
    /// 范围按搜索框「全局」开关:没选本地匹配喜欢列表,选了走网易云搜索。
    private func scheduleSearch(_ text: String, immediate: Bool = false) {
        searchTask?.cancel()
        loadMoreTask?.cancel()
        isLoadingMoreGlobal = false
        let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSearchMode else { return }
        if keyword.isEmpty {
            // 清空关键词回歌单浏览(displayAlbums 自动切回),旧结果清掉,
            // 下次输入不挂着上一轮结果。
            store.searchSongs = []
            globalKeyword = ""
            globalHasMore = false
            return
        }
        if !isGlobalSearch {
            globalKeyword = ""
            globalHasMore = false
            // 本地搜索在后台建索引/扫描,主线程不顿;结果回来时
            // 校验关键词仍是当前输入,旧结果不覆盖新输入。
            searchTask = Task { @MainActor in
                let results = await store.searchMyPlaylist(keyword: keyword)
                guard !Task.isCancelled, isSearchMode, !isGlobalSearch,
                      searchText.trimmingCharacters(in: .whitespacesAndNewlines) == keyword
                else { return }
                store.searchSongs = results
                searchGeneration += 1
            }
            return
        }
        // 全局:缓存命中(含已续拉的页)直接应用,不请求接口。
        if let cached = globalSearchCache[keyword] {
            globalKeyword = keyword
            globalNextOffset = cached.nextOffset
            globalHasMore = cached.hasMore
            store.searchSongs = cached.songs
            searchGeneration += 1
            return
        }
        searchTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
            }
            do {
                let page = try await NeteaseAPI.shared.searchSongs(keyword: keyword)
                guard !Task.isCancelled, isSearchMode, isGlobalSearch,
                      searchText.trimmingCharacters(in: .whitespacesAndNewlines) == keyword
                else { return }
                let hasMore = page.total.map { page.rawCount < $0 }
                    ?? (page.rawCount >= 30)
                globalSearchCache[keyword] = GlobalSearchCacheEntry(
                    songs: page.songs, nextOffset: page.rawCount, hasMore: hasMore)
                globalKeyword = keyword
                globalNextOffset = page.rawCount
                globalHasMore = hasMore
                store.searchSongs = page.songs
                searchGeneration += 1
            } catch APIError.sessionExpired {
                guard !Task.isCancelled else { return }
                store.errorText = "登录已过期，请点左上角重新登录"
            } catch {
                guard !Task.isCancelled else { return }
                store.errorText = "搜索失败，请稍后再试"
            }
        }
    }

    /// 全局搜索续拉:轮播中心距尾部 ≤5 时按 offset 拉下一页追加去重,
    /// 不递增 searchGeneration,中心不跳;无更多停止;失败静默保留
    /// 现有结果并进入 10 秒冷却,不弹错刷屏。
    private func loadMoreGlobalIfNeeded() {
        guard isSearchMode, isGlobalSearch, globalHasMore, !isLoadingMoreGlobal,
              !globalKeyword.isEmpty,
              searchText.trimmingCharacters(in: .whitespacesAndNewlines) == globalKeyword
        else { return }
        if let failedAt = loadMoreFailedAt, Date().timeIntervalSince(failedAt) < 10 {
            return
        }
        let keyword = globalKeyword
        let offset = globalNextOffset
        isLoadingMoreGlobal = true
        loadMoreTask = Task { @MainActor in
            defer { isLoadingMoreGlobal = false }
            do {
                let page = try await NeteaseAPI.shared.searchSongs(
                    keyword: keyword, offset: offset)
                guard !Task.isCancelled, isSearchMode, isGlobalSearch,
                      globalKeyword == keyword, globalNextOffset == offset
                else { return }
                var seen = Set(store.searchSongs.map(\.id))
                let appended = page.songs.filter { seen.insert($0.id).inserted }
                store.searchSongs += appended
                globalNextOffset = offset + page.rawCount
                globalHasMore = page.rawCount > 0
                    && (page.total.map { globalNextOffset < $0 } ?? (page.rawCount >= 30))
                globalSearchCache[keyword] = GlobalSearchCacheEntry(
                    songs: store.searchSongs,
                    nextOffset: globalNextOffset, hasMore: globalHasMore)
            } catch {
                guard !Task.isCancelled else { return }
                loadMoreFailedAt = Date()
            }
        }
    }

    private func bootstrap() {
        store.refreshRemoteConfig()
        // onAppear 在关 sheet/视图重现时都会再跑:已登录状态以
        // 服务端确认结果为准,只许 cookie 判定把未登录提升为已
        // 登录,不许把已登录冲回 false(cookie 形态对不上时曾
        // 发生:设置里已登录、主界面变未登录空态、歌单不加载)。
        if NeteaseAPI.shared.isLoggedIn() {
            store.isLoggedIn = true
        }
        if let savedUID = NeteaseAPI.shared.savedUID {
            store.uid = savedUID
        } else if !store.isLoggedIn {
            store.uid = 0
        }
        let savedName = UserDefaults.standard.string(forKey: "netease_name") ?? ""
        if !savedName.isEmpty || !store.isLoggedIn {
            store.username = savedName
        }
        let savedAvatar = NeteaseAPI.shared.savedAvatar
        if !savedAvatar.isEmpty || !store.isLoggedIn {
            store.avatarUrl = savedAvatar
        }
        AudioPlayer.shared.onTrackEnded = { store.playNext(origin: .automatic) }
        if store.autoLandscapePlayback {
            requestLockedLandscape()
        }
        scheduleImmersiveHide()
        if store.isLoggedIn {
            // 先用本地缓存立刻显示,不用等网络
            if store.uid > 0 {
                store.restoreCache(uid: store.uid)
            }
            refreshAvatar()
            // 有缓存先预加载一次封面（节流跳过网络刷新时也不漏补），
            // 且启动刷新走节流；无缓存必须强制拉取。
            let hasCache = !store.albums.isEmpty
            if hasCache { startCoverPreload(store.albums) }
            loadLiked(force: !hasCache)
            store.retryPendingPlayHistory()
        }
    }

    private func refreshAvatar() {
        Task { @MainActor in
            let url = await NeteaseAPI.shared.fetchAvatarURL()
            if !url.isEmpty { store.avatarUrl = url }
        }
    }

    private func loadLiked(force: Bool = false) {
        // uid 以服务端确认的登录结果为准:savedUID 没落盘时用
        // store.uid 兜底,不能 guard 直接 return 让歌单一直空。
        let uid = NeteaseAPI.shared.savedUID
            ?? (store.isLoggedIn && store.uid > 0 ? store.uid : nil)
        guard let uid else {
            if store.isLoggedIn {
                store.errorText = "登录状态异常，请点左上角重新登录"
            }
            return
        }
        if store.isLoading {
            // 加载中收到强制刷新先记下,结束立刻补跑,不丢请求。
            if force { loadLikedPendingForce = true }
            return
        }
        // 回前台等自动刷新受 10 分钟节流；强制刷新（登录/设置关闭/
        // 启动无缓存）不受限。歌单还空着时自动刷新也不受节流:
        // 已登录就必须把歌单加载出来,不能被节流挡在空态。
        let mustLoad = force || store.albums.isEmpty
        guard store.shouldRefreshLiked(uid: uid, force: mustLoad) else { return }
        store.uid = uid
        store.isLoading = true
        store.errorText = ""
        Task { @MainActor in
            defer {
                store.isLoading = false
                if loadLikedPendingForce {
                    loadLikedPendingForce = false
                    loadLiked(force: true)
                }
            }
            // 歌单为空时瞬时失败自动重试几次(4G/VPN 抖动常见),
            // 不要一次失败就空着没下文;已有内容时失败静默保留。
            var lastError: Error?
            for attempt in 0..<3 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
                do {
                    let songs = try await NeteaseAPI.shared.fetchLikedSongs(uid: uid)
                    guard store.uid == uid, store.isLoggedIn else { return }
                    if songs.isEmpty {
                        // 空结果不覆盖已有列表;歌单本就空时也不能
                        // 当成功记节流,否则 10 分钟内不再自动加载。
                        store.markLikedRefreshFailed(uid: uid)
                        store.errorText = store.songs.isEmpty
                            ? "歌单加载为空，点屏幕重试"
                            : "刷新失败，已保留本地曲库"
                        return
                    }
                    // 仅成功且通过空结果保护后记录刷新时间。
                    store.markLikedRefreshSucceeded(uid: uid)
                    // 完整比较（含歌名/封面/时长）：无变化时不写盘、
                    // 不替换列表、不重新预加载封面，避免无谓开销与转盘刷新。
                    if songs != store.songs {
                        store.saveCache(uid: uid, songs: songs)
                        store.apply(songs: songs)
                        startCoverPreload(store.albums)
                    }
                    return
                } catch APIError.sessionExpired {
                    // 登录过期：保留现有列表与缓存，引导重新登录。
                    guard store.uid == uid else { return }
                    store.markLikedRefreshFailed(uid: uid)
                    store.errorText = "登录已过期，请点左上角重新登录"
                    return
                } catch {
                    lastError = error
                    if !store.albums.isEmpty { break }
                }
            }
            guard store.uid == uid, let lastError else { return }
            store.markLikedRefreshFailed(uid: uid)
            // 失败原因必须看得见:歌单空时明确提示且空态可点重试;
            // 已有缓存内容时后台刷新失败不打扰用户。
            if store.albums.isEmpty && !effectiveSearchMode {
                store.errorText = "歌单加载失败，点屏幕重试"
            }
            _ = lastError
        }
    }

    /// 后台预加载全部喜欢歌曲的封面；磁盘中已存在的图片会自动跳过。
    private func startCoverPreload(_ albums: [NeteaseAlbum]) {
        guard !albums.isEmpty else { return }
        // 预加载进度没有界面展示，不回写状态，避免每张封面完成都触发界面失效。
        CoverPreloadCoordinator.shared.configure(albums: albums) { _, _ in }
    }

    /// 预加载后续 3 首的播放地址,并预热下一首的音频资源与封面
    private func preloadNext() {
        guard let cur = store.currentSong else { return }
        var upcoming: [NeteaseSong] = []
        var last = cur
        for _ in 0..<3 {
            guard let n = store.nextSongAfter(last) else { break }
            upcoming.append(n)
            last = n
        }
        guard let first = upcoming.first else { return }
        AudioPlayer.shared.warmAddress(upcoming.map(\.id))
        AudioPlayer.shared.warmAsset(for: first.id)
    }
}

/// 横屏层级展开阶段。
enum PlaybackTransitionStage: Int {
    case idle = 0
    case center = 1
    case near = 2
    case far = 3
    case reflection = 4
}

@MainActor
enum PlaybackOrientation {
    static func apply(locked: Bool) {
        // 锁定横屏:只允许左右横屏;关闭后允许所有常规方向,由系统传感器决定。
        let mask: UIInterfaceOrientationMask = locked
            ? [.landscapeLeft, .landscapeRight]
            : .allButUpsideDown

        // 在前台激活回调中同步提交方向请求，不再额外 Dispatch 到下一轮主队列，
        // 尽量缩短 App 恢复后先显示旧竖屏布局的时间。
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }

        for scene in scenes {
            let current = scene.interfaceOrientation
            let alreadyInRequestedOrientation: Bool
            if mask == .allButUpsideDown {
                alreadyInRequestedOrientation = false
            } else {
                alreadyInRequestedOrientation = current.isLandscape
            }
            guard !alreadyInRequestedOrientation else { continue }

            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                AppLog.playback.error("orientation update failed")
            }
        }
    }
}

// MARK: - Liquid Glass 背景(iOS 26+ 用 glassEffect,低版本回退到毛玻璃)

/// 液态玻璃:透亮毛玻璃 + 斜向光泽 + 边缘高光描边 + 顶部内高光 + 柔和阴影。
/// 播放栏三样式、设置面板、按钮共用;radius 大到接近高度一半即胶囊。
struct GlassBarBackground: View {
    var radius: CGFloat = 26
    /// 更透明版本(仅设置页用):白色填充减半、光边细线提亮;
    /// 默认 false,播放栏/搜索栏/横幅等其它界面样子不变。
    var transparent: Bool = false
    /// 清透折射玻璃(仅播放栏三样式):iOS 26 原生 clear Liquid Glass,
    /// 零底色、零 tint、不加彩色光晕,边缘折射弯曲栏后内容;
    /// 只换材质层,栏的结构排版按钮尺寸形状全不变。
    /// 低版本系统无原生折射,保留原毛玻璃样子不降级。
    var clearRefraction: Bool = false
    /// 只有播放栏三样式吃主题材质(底色/描边/圆角/发光);
    /// 设置页/搜索框/横幅/板块条保持原材质原圆角,不被主题改。
    var themed: Bool = false
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        let theme = themeManager.current
        // 主题只换材质层:圆角/底色/描边/发光,结构尺寸不变;
        // 默认主题走原路径,样子与原来完全一致。
        let shape = RoundedRectangle(
            cornerRadius: (themed && !theme.isDefault)
                ? (theme.barCornerRadius ?? radius) : radius,
            style: .continuous)
        ZStack {
            if clearRefraction, #available(iOS 26.0, *) {
                Color.clear.glassEffect(.clear, in: shape)
            } else {
                Color.clear.background(.ultraThinMaterial, in: shape)
            }

            if themed, !theme.isDefault, let barBackground = theme.barBackground {
                shape.fill(barBackground)
            }

            if !clearRefraction {
            shape.fill(
                LinearGradient(
                    colors: transparent
                        ? [Color.white.opacity(0.10),
                           Color.white.opacity(0.02),
                           Color.white.opacity(0.05)]
                        : [Color.white.opacity(0.22),
                           Color.white.opacity(0.06),
                           Color.white.opacity(0.14)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            }

            // 顶部内高光:上沿一条渐隐亮边,模拟玻璃折射。
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(transparent ? 0.85 : 0.55),
                             Color.white.opacity(0.05)],
                    startPoint: .top,
                    endPoint: .center
                ),
                // 透明版上沿只提亮不加粗:细线 1px 级。
                lineWidth: transparent ? 1.0 : 1.2
            )
            .blur(radius: 0.6)

            if themed, !theme.isDefault, let barBorder = theme.barBorder {
                shape.strokeBorder(barBorder, lineWidth: 1.0)
            }

            // 浅色主题白底播放栏边界弱:补一圈主题前景色淡描边,
            // 只换材质可读性,不改栏尺寸位置。
            if themed, theme.isLightBackground {
                shape.strokeBorder(theme.foreground.opacity(0.22),
                                   lineWidth: 1.0)
            }

            // 边缘高光描边。
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(transparent ? 0.55 : 0.38),
                             Color.white.opacity(transparent ? 0.22 : 0.10)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.8
            )
        }
        .clipShape(shape)
        .shadow(color: (themed && !theme.isDefault)
                    ? (theme.barGlow ?? .black.opacity(0.35))
                    : .black.opacity(0.35),
                radius: 14, y: 6)
    }
}

/// 圆形液态玻璃按钮底(切歌/设置等),点击区域由外层 frame 决定不变。
struct LiquidGlassCircle: View {
    var diameter: CGFloat = 34
    var body: some View {
        Circle()
            .fill(.ultraThinMaterial)
            .overlay {
                Circle().fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.24), Color.white.opacity(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            }
            .overlay {
                Circle().strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.45), Color.white.opacity(0.10)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
            }
            .frame(width: diameter, height: diameter)
            .shadow(color: .black.opacity(0.30), radius: 8, y: 3)
    }
}


// MARK: - 圆形液态交互(播放栏/搜索栏按钮共用)

/// 相邻按钮融合桥的共享状态:登记各按钮在播放栏坐标系里的 frame,
/// 拖动中的按钮把偏移报上来,容器据此在两按钮之间画融合桥。
/// 只在按压拖动时变化,静止时不发布、不重绘。
/// 播放栏原生触感:搜索/上一首/下一首按下轻,播放/暂停短按中,
/// 长按切换模式触发瞬间重,双击回封面成功轻。
enum PlayBarHaptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy)
    static func fire(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        switch style {
        case .light: light.prepare(); light.impactOccurred()
        case .medium: medium.prepare(); medium.impactOccurred()
        case .heavy: heavy.prepare(); heavy.impactOccurred()
        default: medium.prepare(); medium.impactOccurred()
        }
    }
}

final class LiquidMeltCoordinator: ObservableObject {
    @Published var frames: [String: CGRect] = [:]
    /// 双击回首页的排除区(圆形封面):登记 frame 但不参与融合桥。
    var excludedFrames: [String: CGRect] = [:]
    func registerExcluded(id: String, frame: CGRect) {
        excludedFrames[id] = frame
    }
    /// 点是否落在任一按钮/封面排除区内(双击回首页据此避开按钮)。
    func isExcluded(_ point: CGPoint) -> Bool {
        for frame in frames.values where frame.insetBy(dx: -4, dy: -4).contains(point) {
            return true
        }
        for frame in excludedFrames.values where frame.insetBy(dx: -4, dy: -4).contains(point) {
            return true
        }
        return false
    }
    @Published var activeID: String?
    @Published var activeOffset: CGSize = .zero

    func register(id: String, frame: CGRect) {
        if let old = frames[id],
           abs(old.minX - frame.minX) < 0.5, abs(old.minY - frame.minY) < 0.5,
           abs(old.width - frame.width) < 0.5, abs(old.height - frame.height) < 0.5 {
            return
        }
        frames[id] = frame
    }
}

/// 圆形液态按钮:静止完全透明、尺寸图标原样;按压出现圆形透明
/// 透镜并等比膨胀约 1.14 倍,按住拖动橡皮筋跟随(限幅约 10pt,
/// 不沿方向拉长变扁——圆形果冻),松手弹簧回弹带过冲。
/// 轻点(位移 < 8pt)触发原功能,拖动松手不误触发。
/// calmPress(播放键专用,佬拍板无液滴):无透镜、无融合桥、
/// 无橡皮筋跟随与果冻变形,按压只微微缩小,松手平滑还原。
struct LiquidButton<Label: View>: View {
    let id: String
    var coordinator: LiquidMeltCoordinator?
    /// 按下瞬间触感强度(与按压形变对齐):默认轻,播放键中。
    var hapticStyle: UIImpactFeedbackGenerator.FeedbackStyle = .light
    /// 长按 0.35 秒触发(播放键切模式);触发瞬间重触感,
    /// 松手不再触发短按 action。nil 表示无长按。
    var longPressAction: (() -> Void)? = nil
    /// 克制按压(播放键):去液滴/果冻,只微微缩小。
    var calmPress: Bool = false
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pressed = false
    @State private var offset: CGSize = .zero
    @State private var scale: CGFloat = 1
    @State private var longPressTask: Task<Void, Never>?
    @State private var longPressFired = false

    var body: some View {
        label()
            .background {
                GeometryReader { geo in
                    ZStack {
                        // 圆形透明透镜:直径取按钮短边 + 8,静止不可见。
                        Circle()
                            .fill(RadialGradient(
                                colors: [Color.white.opacity(0.35),
                                         Color.white.opacity(0.08),
                                         Color.white.opacity(0.02)],
                                center: UnitPoint(x: 0.34, y: 0.26),
                                startRadius: 0,
                                endRadius: max(geo.size.width, geo.size.height) * 0.75))
                            .overlay {
                                Circle().strokeBorder(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.70),
                                                 Color.white.opacity(0.15)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing),
                                    lineWidth: 1)
                            }
                            .frame(width: min(geo.size.width, geo.size.height) + 8,
                                   height: min(geo.size.width, geo.size.height) + 8)
                            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                            .opacity(pressed && !calmPress ? 1 : 0)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .onAppear {
                        coordinator?.register(
                            id: id, frame: geo.frame(in: .named("liquidMelt")))
                    }
                    .onChange(of: geo.frame(in: .named("liquidMelt"))) { _, frame in
                        coordinator?.register(id: id, frame: frame)
                    }
                }
            }
            .scaleEffect(scale)
            .offset(offset)
            .zIndex(pressed ? 10 : 0)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !pressed {
                            pressed = true
                            longPressFired = false
                            PlayBarHaptics.fire(hapticStyle)
                            if let longPressAction {
                                longPressTask?.cancel()
                                longPressTask = Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 350_000_000)
                                    guard !Task.isCancelled, pressed else { return }
                                    longPressFired = true
                                    PlayBarHaptics.fire(.heavy)
                                    longPressAction()
                                }
                            }
                            // calmPress 不报 active:融合桥永不在播放键旁出现。
                            if !calmPress { coordinator?.activeID = id }
                            if !reduceMotion {
                                if calmPress {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        scale = 0.95
                                    }
                                } else {
                                    withAnimation(.spring(response: 0.30,
                                                          dampingFraction: 0.55)) {
                                        scale = 1.14
                                    }
                                }
                            }
                        }
                        if hypot(value.translation.width,
                                 value.translation.height) > 12 {
                            longPressTask?.cancel()
                        }
                        if !reduceMotion, !calmPress {
                            // 橡皮筋跟随:横向限幅约 10pt、纵向约 7pt。
                            offset = CGSize(
                                width: 10 * tanh(value.translation.width / 26),
                                height: 7 * tanh(value.translation.height / 26))
                            coordinator?.activeOffset = offset
                        }
                    }
                    .onEnded { value in
                        pressed = false
                        longPressTask?.cancel()
                        coordinator?.activeID = nil
                        coordinator?.activeOffset = .zero
                        if calmPress {
                            withAnimation(.easeOut(duration: 0.18)) {
                                scale = 1
                                offset = .zero
                            }
                        } else {
                            withAnimation(.spring(response: 0.42,
                                                  dampingFraction: 0.52)) {
                                scale = 1
                                offset = .zero
                            }
                        }
                        // 轻点才触发;拖动后松手不误触发原功能;
                        // 长按已触发(切模式)时松手不再短按触发。
                        if !longPressFired,
                           hypot(value.translation.width,
                                 value.translation.height) < 8 {
                            action()
                        }
                        longPressFired = false
                    }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

/// 融合桥:拖动按钮靠近相邻按钮时,在两者之间画一条液态桥,
/// 间距越小越明显;静止/远离时完全不画。
/// 播放键永不参与(佬拍板无液滴):播放键作 active 或邻居时
/// 都不画,避免小液态胶囊压上一首图标与进度环。
struct LiquidMeltBridge: View {
    @ObservedObject var coordinator: LiquidMeltCoordinator

    var body: some View {
        GeometryReader { _ in
            if let bridge = bridgeGeometry {
                Capsule()
                    .fill(RadialGradient(
                        colors: [Color.white.opacity(0.28),
                                 Color.white.opacity(0.06)],
                        center: .center, startRadius: 0,
                        endRadius: max(bridge.rect.width, 26)))
                    .overlay {
                        Capsule().strokeBorder(
                            Color.white.opacity(0.45), lineWidth: 0.8)
                    }
                    .frame(width: bridge.rect.width, height: 26)
                    .position(x: bridge.rect.midX, y: bridge.rect.midY)
                    .opacity(bridge.opacity)
                    .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(false)
    }

    private var bridgeGeometry: (rect: CGRect, opacity: Double)? {
        guard let activeID = coordinator.activeID, activeID != "play",
              let active = coordinator.frames[activeID] else { return nil }
        let shifted = active.offsetBy(dx: coordinator.activeOffset.width,
                                      dy: coordinator.activeOffset.height)
        // 找水平方向最近的相邻按钮(同排,y 中心接近)。
        var best: CGRect?
        var bestGap: CGFloat = .greatestFiniteMagnitude
        for (id, frame) in coordinator.frames where id != activeID && id != "play" {
            guard abs(frame.midY - shifted.midY) < 30 else { continue }
            let gap = frame.minX > shifted.maxX
                ? frame.minX - shifted.maxX
                : shifted.minX - frame.maxX
            if gap < bestGap { bestGap = gap; best = frame }
        }
        guard let neighbor = best, bestGap < 20 else { return nil }
        let x1 = min(shifted.maxX, neighbor.maxX) - 8
        let x2 = max(shifted.minX, neighbor.minX) + 8
        guard x2 > x1 else { return nil }
        let opacity = Double(min(1, max(0.15, (20 - bestGap) / 16)))
        return (CGRect(x: x1, y: shifted.midY - 13,
                       width: x2 - x1, height: 26), opacity)
    }
}

struct NowPlayingBar: View {
    let song: NeteaseSong
    var isImmersiveHidden = false
    var onLocate: () -> Void = {}
    /// 双击歌名/歌手/空白区回封面首页(不含圆形封面与右侧按钮)。
    var onHome: () -> Void = {}
    /// 搜索态:搜索图标右边出现 ✕ 退出图标,平常只有搜索一个图标。
    var isSearchMode = false
    var onSearch: () -> Void = {}
    var onExitSearch: () -> Void = {}
    @EnvironmentObject var store: AppStore
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var player = AudioPlayer.shared
    @ObservedObject private var themeManager = ThemeManager.shared
    /// 黑胶唱片旋转角度累积：暂停时冻结当前角度，恢复时接着转，不跳变。
    /// 融合桥协调器只存引用、不订阅其发布：拖动时 activeOffset 每帧
    /// 变化只重绘 LiquidMeltBridge（它 @ObservedObject 观察），不牵动
    /// 整条播放栏 body 重算。本栏不读 melt 的任何 @Published 值，
    /// 只在手势里查排除区、登记封面排除区并传给按钮/桥。
    @State private var melt = LiquidMeltCoordinator()
    /// 长按切模式的黑白小提示:只在切换瞬间弹,平时不留模式角标。
    @State private var modeToast: PlaybackMode?
    @State private var modeToastTask: Task<Void, Never>?
    @State private var discBaseAngle: Double = 0
    @State private var discStartDate: Date? = nil

    private var isCompactLandscape: Bool { verticalSizeClass == .compact }
    private var theme: ResolvedTheme { themeManager.current }
    /// 进度色:默认沿用服务器强调色,主题时用主题进度色。
    private var progressAccent: Color {
        theme.isDefault ? store.remoteConfig.accentColor
            : (theme.progress ?? theme.accent)
    }
    /// 三样式等长居中,以悬浮胶囊长度为准,横竖屏一致。
    private var barMaxWidth: CGFloat { 400 }
    /// 流光只在播放中、界面可见且 App 在前台时跑，锁屏后台与沉浸隐藏都不耗电。
    private var glowActive: Bool {
        player.isPlaying && store.playbackGlowEnabled && store.remoteConfig.glowEnabledByServer
            && !isImmersiveHidden
            && scenePhase == .active && !reduceMotion
    }
    private var coverSize: CGFloat { isCompactLandscape ? 43 : 50 }

    var body: some View {
        Group {
            switch store.playerBarStyle {
            case .glass: glassBar
            case .vinyl: vinylBar
            case .capsule: capsuleBar
            }
        }
        .coordinateSpace(name: "liquidMelt")
        .overlay { LiquidMeltBridge(coordinator: melt) }
        // 双击歌名/歌手及空白区回封面首页:simultaneous 不拦截
        // 单击与按钮点按;落点在封面/任一按钮排除区内则不触发。
        // 无提示、无角标,成功轻触感。
        .simultaneousGesture(
            SpatialTapGesture(count: 2).onEnded { value in
                guard !melt.isExcluded(value.location) else { return }
                PlayBarHaptics.fire(.light)
                onHome()
            }
        )
        .overlay(alignment: .top) {
            if let modeToast {
                HStack(spacing: 6) {
                    Image(systemName: modeToast.systemImage)
                        .font(.system(size: 13, weight: .semibold))
                    Text(modeToast.title)
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundColor(theme.foreground)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.black.opacity(0.85)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.8))
                .offset(y: -46)
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: modeToast)
        .onChange(of: player.isPlaying) { _, playing in
            updateDiscRotation(playing: playing)
        }
        .onAppear { updateDiscRotation(playing: player.isPlaying) }
    }

    /// 长按播放键:顺序→随机→单曲循环,弹黑白小提示约 1.2 秒。
    private func cycleModeWithToast() {
        let mode = store.cyclePlaybackMode()
        modeToastTask?.cancel()
        modeToast = mode
        modeToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            modeToast = nil
        }
    }

    /// 封面按钮共用修饰:轻触感 + 登记双击排除区(尺寸排版原样)。
    private func coverButton<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Button {
            PlayBarHaptics.fire(.light)
            onLocate()
        } label: {
            content()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("定位当前专辑")
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        melt.registerExcluded(id: "cover",
                                              frame: geo.frame(in: .named("liquidMelt")))
                    }
                    .onChange(of: geo.frame(in: .named("liquidMelt"))) { _, frame in
                        melt.registerExcluded(id: "cover", frame: frame)
                    }
            }
        }
    }

    /// 搜索纯图标(上一首左边)+ 搜索态才出现的 ✕。
    private var searchButtons: some View {
        HStack(spacing: 0) {
            LiquidButton(id: "search", coordinator: melt) { onSearch() } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: theme.iconWeight ?? .medium))
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("搜索")
            if isSearchMode {
                LiquidButton(id: "exitSearch", coordinator: melt) { onExitSearch() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("退出搜索")
                .transition(.opacity.combined(with: .scale(scale: 0.7)))
            }
        }
        .buttonStyle(.plain)
        .foregroundColor(theme.foreground)
        .animation(.easeInOut(duration: 0.22), value: isSearchMode)
    }

    // MARK: 玻璃流光（原样式）

    private var glassBar: some View {
        HStack(spacing: isCompactLandscape ? 10 : 16) {
            coverButton {
                Cover(key: song.albumCoverUrl)
                    .frame(width: coverSize, height: coverSize)
                    .clipShape(RoundedRectangle(cornerRadius: theme.coverCornerRadius, style: .continuous))
                    .offset(y: 0)
            }

            VStack(alignment: .center, spacing: isCompactLandscape ? 2 : 5) {
                if isCompactLandscape {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(song.name)
                            .font(theme.font(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .foregroundColor(theme.foreground)
                            .layoutPriority(1)
                        Text(song.artist)
                            .font(theme.font(size: 9))
                            .lineLimit(1)
                            .foregroundColor(theme.foreground.opacity(0.58))
                            .layoutPriority(0)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .offset(y: 1)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(song.name)
                            .font(theme.font(size: 15, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundColor(theme.foreground)
                            .layoutPriority(1)
                        Text(song.artist)
                            .font(theme.font(size: 10.5))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundColor(theme.foreground.opacity(0.60))
                            .layoutPriority(0)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                }

                GlassProgressRow(accentColor: progressAccent, foreground: theme.foreground,
                                 isCompactLandscape: isCompactLandscape,
                                 duration: player.duration)

                HStack(spacing: isCompactLandscape ? 10 : 16) {
                    searchButtons

                    LiquidButton(id: "prev", coordinator: melt) { store.playPrevious() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: isCompactLandscape ? 17 : 16, weight: theme.iconWeight ?? .medium))
                            .frame(width: 44, height: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("上一首")

                    LiquidButton(id: "play", coordinator: melt, hapticStyle: .medium,
                                 longPressAction: { cycleModeWithToast() },
                                 calmPress: true) { player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: isCompactLandscape ? 24 : 23, weight: theme.iconWeight ?? .semibold))
                            .foregroundColor(theme.playIcon)
                            .background {
                                if let playBackground = theme.playBackground {
                                    Circle().fill(playBackground)
                                        .frame(width: 40, height: 40)
                                }
                            }
                            .frame(width: 48, height: 42)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                    LiquidButton(id: "next", coordinator: melt) { store.playNext() } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: isCompactLandscape ? 17 : 16, weight: theme.iconWeight ?? .medium))
                            .frame(width: 44, height: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("下一首")
                }
                .buttonStyle(.plain)
                .foregroundColor(theme.foreground)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, isCompactLandscape ? 3 : 0)
                .offset(y: isCompactLandscape ? -1 : 0)
            }
        }
        .padding(.horizontal, isCompactLandscape ? 13 : 12)
        .padding(.top, isCompactLandscape ? 0 : 8)
        .padding(.bottom, isCompactLandscape ? 0 : 8)
        .frame(maxWidth: barMaxWidth)
        .background { GlassBarBackground(radius: isCompactLandscape ? 20 : 22, clearRefraction: true, themed: true) }
        .borderBeam(.md, colorVariant: .colorful, theme: .dark, active: glowActive,
                    borderRadius: isCompactLandscape ? 20.0 : 22.0, strength: 1.0,
                    tuning: BeamTuning(strokeOpacity: 1.6, innerOpacity: 1.4, bloomOpacity: 1.6,
                                       glowBrightness: 1.6, glowSaturate: 1.4))
        .frame(maxWidth: .infinity, alignment: .center)
        // 横竖屏尺寸重排由系统旋转事务协调，避免播放栏额外延迟动画。
    }

    // MARK: 黑胶唱片

    private var discSpinning: Bool {
        player.isPlaying && !isImmersiveHidden && scenePhase == .active && !reduceMotion
    }

    private func discAngle(at date: Date) -> Double {
        guard discSpinning, let start = discStartDate else { return discBaseAngle }
        // 9 秒一圈，与样机一致。
        return discBaseAngle + date.timeIntervalSince(start) * 40
    }

    private func updateDiscRotation(playing: Bool) {
        if playing {
            if discStartDate == nil { discStartDate = Date() }
        } else if let start = discStartDate {
            discBaseAngle += Date().timeIntervalSince(start) * 40
            discStartDate = nil
        }
    }

    private var vinylBar: some View {
        HStack(spacing: 8) {
            coverButton {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !discSpinning)) { context in
                    Cover(key: song.albumCoverUrl)
                        .frame(width: isCompactLandscape ? 43 : 54, height: isCompactLandscape ? 43 : 54)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color(white: 0.15), lineWidth: 3))
                        .overlay(
                            Circle()
                                .fill(Color.black)
                                .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1.5))
                                .frame(width: 13, height: 13)
                        )
                        .rotationEffect(.degrees(discAngle(at: context.date)))
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(song.name)
                    .font(theme.font(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .foregroundColor(theme.foreground)
                Text(song.artist)
                    .font(theme.font(size: 12))
                    .lineLimit(1)
                    .foregroundColor(theme.foreground.opacity(0.55))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            searchButtons
            transportButton("backward.end.fill", size: 19, label: "上一首", width: 36) { store.playPrevious() }
            LiquidButton(id: "play", coordinator: melt, hapticStyle: .medium,
                                 longPressAction: { cycleModeWithToast() },
                                 calmPress: true) { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 25, weight: theme.iconWeight ?? .semibold))
                    .foregroundColor(theme.playIcon)
                    .background {
                        if let playBackground = theme.playBackground {
                            Circle().fill(playBackground)
                                .frame(width: 42, height: 42)
                        }
                    }
                    .frame(width: 44, height: 46)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
            transportButton("forward.end.fill", size: 19, label: "下一首", width: 36) { store.playNext() }
        }
        .padding(.horizontal, 14)
        .padding(.top, isCompactLandscape ? 7 : 12)
        .padding(.bottom, isCompactLandscape ? 10 : 15)
        .frame(maxWidth: barMaxWidth)
        .background { GlassBarBackground(radius: 20, clearRefraction: true, themed: true) }
        .overlay(alignment: .bottom) { EdgeProgressControl(accentColor: progressAccent, foreground: theme.foreground, duration: player.duration) }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: 悬浮胶囊

    private var capsuleBar: some View {
        HStack(spacing: 7) {
            coverButton {
                Cover(key: song.albumCoverUrl)
                    .frame(width: 44, height: 44)
                    .clipShape(Circle())
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(song.name)
                    .font(theme.font(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .foregroundColor(theme.foreground)
                Text(song.artist)
                    .font(theme.font(size: 12))
                    .lineLimit(1)
                    .foregroundColor(theme.foreground.opacity(0.55))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            searchButtons
            transportButton("backward.end.fill", size: 18, label: "上一首", width: 36) { store.playPrevious() }

            LiquidButton(id: "play", coordinator: melt, hapticStyle: .medium,
                                 longPressAction: { cycleModeWithToast() },
                                 calmPress: true) { player.toggle() } label: {
                CapsuleProgressRing(accentColor: progressAccent, foreground: theme.foreground, trackOpacity: theme.isLightBackground ? 0.34 : 0.18, duration: player.duration) {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: theme.iconWeight ?? .semibold))
                        .foregroundColor(theme.playIcon)
                        .background {
                            if let playBackground = theme.playBackground {
                                Circle().fill(playBackground)
                                    .frame(width: 36, height: 36)
                            }
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            transportButton("forward.end.fill", size: 18, label: "下一首", width: 36) { store.playNext() }
        }
        .padding(8)
        .padding(.trailing, 4)
        .frame(maxWidth: barMaxWidth)
        .background { GlassBarBackground(radius: 32, clearRefraction: true, themed: true) }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func transportButton(_ systemName: String, size: CGFloat, label: String,
                                 width: CGFloat = 40,
                                 action: @escaping () -> Void) -> some View {
        LiquidButton(id: label, coordinator: melt, action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: theme.iconWeight ?? .medium))
                .foregroundColor(theme.foreground)
                .frame(width: width, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}


// MARK: - 进度小视图(只观察进度时钟,隔离 0.5 秒一次的进度刷新)

/// 玻璃样式的时间+进度行:拖动状态自持,进度更新只重绘这一行,
/// 不牵连播放栏本体、流光与轮播。视觉与原来完全一致。
private struct GlassProgressRow: View {
    var accentColor: Color = .white
    var foreground: Color = .white
    let isCompactLandscape: Bool
    let duration: Double
    @ObservedObject private var clock = AudioPlayer.shared.clock
    @State private var isScrubbing = false
    @State private var previewTime: Double = 0

    private var total: Double { max(duration, 0.01) }
    private var displayedTime: Double {
        isScrubbing ? previewTime : min(max(clock.currentTime, 0), total)
    }

    var body: some View {
        if isCompactLandscape {
            HStack(spacing: 7) {
                Text(NowPlayingBar.format(displayedTime))
                    .font(.system(size: 8, weight: .regular, design: .monospaced))
                    .foregroundColor(foreground.opacity(0.58))
                    .fixedSize()
                progressControl
                    .frame(maxWidth: .infinity)
                Text(NowPlayingBar.format(duration))
                    .font(.system(size: 8, weight: .regular, design: .monospaced))
                    .foregroundColor(foreground.opacity(0.58))
                    .fixedSize()
            }
            .frame(maxWidth: .infinity)
            .frame(height: 10)
            .padding(.horizontal, 3)
        } else {
            HStack(spacing: 8) {
                Text(NowPlayingBar.format(displayedTime))
                    .font(.system(size: 9, weight: .regular, design: .monospaced))
                    .foregroundColor(foreground.opacity(0.58))
                    .frame(width: 30, alignment: .leading)
                progressControl
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 3)
                Text(NowPlayingBar.format(duration))
                    .font(.system(size: 9, weight: .regular, design: .monospaced))
                    .foregroundColor(foreground.opacity(0.58))
                    .frame(width: 30, alignment: .trailing)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 12)
            .padding(.horizontal, 2)
        }
    }

    private var progressControl: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let progress = min(max(displayedTime / total, 0), 1)
            let thumbX = width * progress

            let trackHeight: CGFloat = isCompactLandscape ? 1.6 : 1.8
            let controlHeight: CGFloat = isCompactLandscape ? 8 : 10

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(foreground.opacity(0.22))
                    .frame(height: trackHeight)

                Capsule()
                    .fill(accentColor.opacity(0.95))
                    .frame(width: max(2, thumbX), height: trackHeight)

                Circle()
                    .fill(foreground)
                    .frame(width: isCompactLandscape ? 6 : 8, height: isCompactLandscape ? 6 : 8)
                    .position(x: min(max(thumbX, isCompactLandscape ? 3 : 4), max(width - (isCompactLandscape ? 3 : 4), isCompactLandscape ? 3 : 4)), y: controlHeight / 2)
            }
            .frame(height: controlHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        isScrubbing = true
                        previewTime = min(max(value.location.x / width, 0), 1) * total
                    }
                    .onEnded { value in
                        guard duration > 0 else {
                            isScrubbing = false
                            return
                        }
                        let finalProgress = min(max(value.location.x / width, 0), 1)
                        let finalTime = finalProgress * total
                        previewTime = finalTime
                        isScrubbing = false
                        AudioPlayer.shared.seek(to: finalTime)
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("播放进度")
            .accessibilityValue("\(NowPlayingBar.format(displayedTime)) / \(NowPlayingBar.format(duration))")
        }
        .frame(height: isCompactLandscape ? 8 : 10)
        .disabled(duration <= 0)
    }
}

/// 黑胶样式贴在栏底边的进度，可拖动跳转。只观察进度时钟。
private struct EdgeProgressControl: View {
    var accentColor: Color = .white
    var foreground: Color = .white
    let duration: Double
    @ObservedObject private var clock = AudioPlayer.shared.clock
    @State private var isScrubbing = false
    @State private var previewTime: Double = 0

    private var total: Double { max(duration, 0.01) }
    private var displayedTime: Double {
        isScrubbing ? previewTime : min(max(clock.currentTime, 0), total)
    }

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let progress = min(max(displayedTime / total, 0), 1)
            ZStack(alignment: .bottomLeading) {
                Rectangle().fill(foreground.opacity(0.14)).frame(height: 3)
                Rectangle()
                    .fill(accentColor)
                    .frame(width: width * progress, height: 3)
            }
            .frame(height: 14, alignment: .bottom)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        isScrubbing = true
                        previewTime = min(max(value.location.x / width, 0), 1) * total
                    }
                    .onEnded { value in
                        guard duration > 0 else {
                            isScrubbing = false
                            return
                        }
                        let finalTime = min(max(value.location.x / width, 0), 1) * total
                        previewTime = finalTime
                        isScrubbing = false
                        AudioPlayer.shared.seek(to: finalTime)
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("播放进度")
            .accessibilityValue("\(NowPlayingBar.format(displayedTime)) / \(NowPlayingBar.format(duration))")
        }
        .frame(height: 14)
        .disabled(duration <= 0)
    }
}

/// 悬浮胶囊的环形进度+播放按钮:环只观察进度时钟。
private struct CapsuleProgressRing<Content: View>: View {
    var accentColor: Color = .white
    var foreground: Color = .white
    /// 浅底上轨道加深才看得清;默认 0.18 与原来一致。
    var trackOpacity: Double = 0.18
    let duration: Double
    @ViewBuilder let content: () -> Content
    @ObservedObject private var clock = AudioPlayer.shared.clock

    var body: some View {
        let total = max(duration, 0.01)
        let displayedTime = min(max(clock.currentTime, 0), total)
        ZStack {
            Circle()
                .stroke(foreground.opacity(trackOpacity), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: min(max(displayedTime / total, 0), 1))
                .stroke(accentColor,
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            content()
        }
        .frame(width: 48, height: 48)
    }
}

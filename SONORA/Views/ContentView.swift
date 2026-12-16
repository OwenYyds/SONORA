import SwiftUI
import UIKit

/// 播放页呈现状态：独立于底部栏模型，开关播放页不会让根视图（TabView）重绘
@MainActor
final class PlayerPresentationModel: ObservableObject {
    @Published var isPresented = false
    /// 迷你播放器在屏幕坐标系中的位置：播放页展开/收起动画以此为起点
    @Published var miniPlayerFrame: CGRect = .zero
    /// Zoom 转场期间隐藏真实 mini player，避免和 shell 内的 mini player 快照重叠。
    @Published var hidesMiniPlayer = false
    /// 系统底部配件当前是否为折叠的 inline 形态；快照需要复用同一套紧凑布局。
    @Published var miniPlayerIsCompact = false

    func updateMiniPlayerCompact(_ compact: Bool) {
        guard compact != miniPlayerIsCompact else { return }
        miniPlayerIsCompact = compact
    }

    func updateMiniPlayerFrame(_ frame: CGRect) {
        guard frame.height > 1, abs(frame.minY - miniPlayerFrame.minY) > 0.5 || abs(frame.height - miniPlayerFrame.height) > 0.5 else { return }
        miniPlayerFrame = frame
    }
}

struct ContentView: View {
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    #if DEBUG
    // 仅调试钩子使用：不放进正式构建，避免下载/歌单/音源变化触发根视图重绘
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var playlists: PlaylistStore
    #endif
    @StateObject private var model = BottomChromeModel()
    @StateObject private var playerPresentation = PlayerPresentationModel()
    @StateObject private var shareCenter = ShareCenter.shared
    @Namespace private var playerNamespace

    private var tabSelection: Binding<AppTab> {
        Binding(
            get: { model.selectedTab },
            set: { newValue in
                // 只有再次点击当前 Tab 才回到 1 级页面（重建导航栈）；
                // 切换到其他 Tab 保留其页面状态，避免每次切换都重建整个页面导致卡顿
                if newValue == model.selectedTab {
                    model.rootTokens[newValue] = UUID()
                }
                model.selectedTab = newValue
            }
        )
    }

    var body: some View {
        TabView(selection: tabSelection) {
            // role: .search —— 系统会把搜索做成独立按钮，Tab 栏收起后仍留在最右侧
            Tab("搜索", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                tabRoot(.search)
                    .id(model.rootToken(for: .search))
            }
            Tab("媒体库", systemImage: "square.stack", value: AppTab.library) {
                tabRoot(.library)
                    .id(model.rootToken(for: .library))
            }
        }
        .tint(Color(uiColor: .systemBlue))
        // 原生 Liquid Glass Tab 栏：滚动时自动收起（两态），与 Apple Music 同一套系统行为
        .tabBarMinimizeBehavior(.onScrollDown)
        // 原生底部配件：迷你播放器随 Tab 栏一起展开/收起
        .tabViewBottomAccessory(isEnabled: (player.current ?? player.lastPlayed) != nil) {
            MiniPlayerAccessoryView(
                player: player,
                coordinator: coordinator,
                isPresented: $playerPresentation.isPresented,
                isHidden: playerPresentation.hidesMiniPlayer,
                namespace: playerNamespace,
                onFrameChange: { frame in
                    playerPresentation.updateMiniPlayerFrame(frame)
                },
                onCompactChange: { compact in
                    playerPresentation.updateMiniPlayerCompact(compact)
                }
            )
        }
        .overlay {
            // 播放页放在独立宿主里：开关播放页只重绘该层，不影响 TabView
            PlayerOverlayHost(
                presentation: playerPresentation,
                namespace: playerNamespace
            )
        }
        .onAppear {
            KeyboardDismissManager.shared.installIfNeeded()
        }
        .task {
            #if DEBUG
            if let tab = ProcessInfo.processInfo.environment["LX_AUTO_TAB"] {
                if tab == "library" || tab == "playlists" || tab == "downloads" { model.selectedTab = .library }
                if tab == "settings" || tab == "sources" { model.selectedTab = .settings }
                if tab == "search" { model.selectedTab = .search }
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_TAB_SWITCH"] == "1" {
                try? await Task.sleep(nanoseconds: 9_000_000_000)
                DebugLog.write("[TABSW] -> settings")
                model.select(.settings)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                DebugLog.write("[TABSW] -> library")
                model.select(.library)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                DebugLog.write("[TABSW] -> search")
                model.select(.search)
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_TEST_LYRIC_WY"] == "1" {
                await sources.reloadIfNeeded()
                for _ in 0..<20 where sources.info == nil {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    await sources.reloadIfNeeded()
                }
                if let tracks = try? await SearchService.shared.search(platform: .wy, keyword: "晴天 周杰伦", page: 1, limit: 5),
                   let first = tracks.first {
                    await coordinator.play(track: first, queue: tracks)
                }
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_TEST_FALLBACK"] == "1" {
                await sources.reloadIfNeeded()
                for _ in 0..<20 where sources.info == nil {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    await sources.reloadIfNeeded()
                }
                let track = MusicTrack(
                    platform: .mg,
                    songmid: "1140505222",
                    name: "圣诞星",
                    singer: "周杰伦",
                    albumName: "圣诞星",
                    albumId: "1140505221",
                    interval: "03:30",
                    imageURL: nil,
                    payload: [
                        "source": "mg", "songmid": "1140505222", "name": "圣诞星",
                        "singer": "周杰伦", "albumName": "圣诞星", "albumId": "1140505221",
                        "interval": "03:30", "copyrightId": "60054704965",
                        "types": [["type": "128k", "size": ""]],
                        "_types": ["128k": ["size": ""]], "typeUrl": [String: Any](),
                        "meta": ["songId": "1140505222", "albumName": "圣诞星", "copyrightId": "60054704965"],
                    ]
                )
                await coordinator.play(track: track, queue: [track])
            }
            #endif
        }
        .overlay {
            // 全局规则：tips / 确认框统一显示在屏幕居中偏上
            TipOverlay()
        }
        .sheet(item: $shareCenter.item) { item in
            ActivityShareSheet(url: item.url)
        }
        .overlay(alignment: .top) {
            if let message = coordinator.transientMessage {
                PlaybackToastBanner(message: message)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: coordinator.transientMessage)
        .onChange(of: player.current?.id) { _, _ in
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_OPEN_PLAYER"] == "1",
               player.current != nil || player.lastPlayed != nil {
                playerPresentation.isPresented = true
            }
            #endif
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_DOWNLOAD"] == "1",
               let keyword = ProcessInfo.processInfo.environment["LX_AUTO_DOWNLOAD_KEYWORD"] {
                let count = Int(ProcessInfo.processInfo.environment["LX_AUTO_DOWNLOAD_COUNT"] ?? "3") ?? 3
                await sources.reloadIfNeeded()
                for _ in 0..<20 where sources.info == nil {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    await sources.reloadIfNeeded()
                }
                try? await Task.sleep(nanoseconds: 800_000_000)
                if let tracks = try? await SearchService.shared.search(
                    platform: .kw, keyword: keyword, page: 1, limit: 10
                ) {
                    for track in tracks.prefix(count) {
                        await downloads.enqueue(track: track, source: sources)
                    }
                }
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_TEST_PLAYLIST_PAGING"] == "1" {
                let keyword = ProcessInfo.processInfo.environment["LX_AUTO_PLAYLIST_KEYWORD"] ?? "周杰伦"
                let platform = MusicPlatform(rawValue: ProcessInfo.processInfo.environment["LX_AUTO_PLAYLIST_PLATFORM"] ?? "kw") ?? .kw
                if let list = try? await SearchService.shared.searchPlaylists(platform: platform, keyword: keyword, page: 1, limit: 5),
                   let first = list.first {
                    DebugLog.write("[PLTEST] playlist=\(first.name) id=\(first.rawID)")
                    for page in 1...3 {
                        if let songs = try? await SearchService.shared.playlistSongs(first, page: page, limit: 100) {
                            DebugLog.write("[PLTEST] page=\(page) count=\(songs.count) first=\(songs.first?.name ?? "-")")
                        } else {
                            DebugLog.write("[PLTEST] page=\(page) failed")
                        }
                    }
                }
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_SHARE_PROBE"] == "1" {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                for record in downloads.records.prefix(3) {
                    let url = await downloads.prepareShareURL(for: record.musicTrack, source: sources)
                    DebugLog.write("[SHARE] \(record.name) -> \(url?.lastPathComponent ?? "nil")")
                }
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_PLAY_PLAYLIST"] == "1" {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if let playlist = playlists.playlists.first {
                    let index = Int(ProcessInfo.processInfo.environment["LX_AUTO_PLAYLIST_INDEX"] ?? "0") ?? 0
                    let tracks = playlist.tracks.map(\.musicTrack)
                    if tracks.indices.contains(index) {
                        await coordinator.play(track: tracks[index], queue: tracks)
                    }
                }
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_COLLAPSE"] == "1" {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                model.isCollapsed = true
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_OPEN_PLAYER"] == "1" {
                // 已经处于播放状态时也打开播放页（用于验证转场动画）
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if player.current != nil || player.lastPlayed != nil, !playerPresentation.isPresented {
                    playerPresentation.isPresented = true
                }
            }
            #endif
        }
        .onChange(of: player.current?.id) { _, _ in
            model.hasTrack = player.current != nil
            if player.current == nil { model.isCollapsed = false }
        }
        .task(id: player.current?.id ?? player.lastPlayed?.id) {
            // 提前把封面放进内存缓存，迷你播放器 → 播放页的转场才不会闪白
            guard let track = player.current ?? player.lastPlayed else { return }
            if let url = track.imageURL {
                _ = await CoverImageStore.shared.load(url)
            } else if track.platform == .kw, let url = await CoverService.shared.coverURL(for: track) {
                _ = await CoverImageStore.shared.load(url)
            }
        }
        .onChange(of: player.errorMessage) { _, value in
            if let value, !value.isEmpty {
                TipCenter.shared.error(value)
                player.dismissError()
            }
        }
        .onChange(of: coordinator.errorMessage) { _, value in
            if let value, !value.isEmpty {
                TipCenter.shared.error(value)
                coordinator.dismissError()
            }
        }
    }
}


/// 播放页 overlay 宿主：独立观察呈现状态，避免根视图随开关播放页重绘
struct PlayerOverlayHost: View {
    @EnvironmentObject private var player: PlayerEngine
    @ObservedObject var presentation: PlayerPresentationModel
    var namespace: Namespace.ID

    private var windowSafeAreaTop: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?.safeAreaInsets.top ?? 59
    }

    var body: some View {
        if player.current != nil || player.lastPlayed != nil {
            GeometryReader { proxy in
                PlayerOverlayShell(
                    presentation: presentation,
                    namespace: namespace,
                    proxy: proxy,
                    windowSafeTop: windowSafeAreaTop
                )
            }
            .ignoresSafeArea()
        }
    }
}

/// 真正观察播放页呈现状态并执行 mini player ↔ 全屏 Zoom 转场的叶子视图。
/// 单独拆出是为了避免 GeometryReader 内容闭包不随 @ObservedObject 更新。
private struct PlayerOverlayShell: View {
    @EnvironmentObject private var player: PlayerEngine
    @ObservedObject var presentation: PlayerPresentationModel
    var namespace: Namespace.ID
    let proxy: GeometryProxy
    let windowSafeTop: CGFloat

    @State private var shellVisible = false
    @State private var shellExpanded = false
    @State private var snapshotVisible = false

    private let spring = Animation.spring(response: 0.50, dampingFraction: 0.88)

    var body: some View {
        let fullSize = proxy.size
        let fullRect = CGRect(origin: .zero, size: fullSize)
        let containerFrame = proxy.frame(in: .global)
        let miniGlobal = presentation.miniPlayerFrame
        let hasMini = miniGlobal.width > 40 && miniGlobal.height > 20
        let miniLocal = hasMini
            ? CGRect(
                x: miniGlobal.minX - containerFrame.minX,
                y: miniGlobal.minY - containerFrame.minY,
                width: miniGlobal.width,
                height: miniGlobal.height
            )
            : CGRect(x: 20, y: fullSize.height - 112, width: fullSize.width - 40, height: 56)

        let shellFrame = shellExpanded ? fullRect : miniLocal
        let safeTop = max(proxy.safeAreaInsets.top, windowSafeTop)
        let contentScale = max(0.84, min(0.96, miniLocal.width / max(1, fullSize.width)))
        let contentCenter = shellExpanded
            ? CGPoint(x: fullSize.width * 0.5, y: fullSize.height * 0.5)
            : CGPoint(
                x: shellFrame.width * 0.5,
                y: (fullSize.height * contentScale) * 0.5 - (safeTop + 10) * contentScale
            )
        // 展开后不再裁剪圆角，避免播放页背景/UIKit 图层在屏幕边缘露出底层内容。
        let cornerRadius = shellExpanded
            ? 0
            : min(miniLocal.height * 0.5, 28)
        let snapshotSize = miniLocal.size
        let snapshotCenter = CGPoint(
            x: shellFrame.width * 0.5,
            y: shellFrame.height - snapshotSize.height * 0.5
        )
        let track = player.current ?? player.lastPlayed

        // 参考 GlowMusic 的 Zoom 转场：
        // 外层 shell 从 mini player 胶囊矩形扩展/收缩到全屏；
        // 内层播放页始终是全屏尺寸，展开时轻微缩放并淡入；
        // 收起时播放页淡出，同时 shell 底部的 mini player 快照淡入，最后交接给真实 mini player。
        ZStack(alignment: .topLeading) {
            PlayerView(
                namespace: namespace,
                isPresented: $presentation.isPresented,
                topSafeAreaInset: safeTop
            )
                .frame(width: fullSize.width, height: fullSize.height)
                .ignoresSafeArea(edges: .bottom)
                .scaleEffect(shellExpanded ? 1 : contentScale)
                .position(x: contentCenter.x, y: contentCenter.y)
                .opacity(shellExpanded ? 1 : 0)
                .animation(
                    // 展开：先让 mini 快照退场，再让全屏内容淡入；收起：全屏内容先淡出，快照后淡入。
                    // 两段错开，避免收缩末尾同时出现“播放页标题 + mini player 快照”的重影。
                    shellExpanded
                        ? .easeOut(duration: 0.20).delay(0.12)
                        : .easeIn(duration: 0.16).delay(0.24),
                    value: shellExpanded
                )

            if let track {
                MiniPlayerSnapshotView(
                    player: player,
                    track: track,
                    isCompact: presentation.miniPlayerIsCompact
                )
                    .frame(width: snapshotSize.width, height: snapshotSize.height)
                    .position(x: snapshotCenter.x, y: snapshotCenter.y)
                    .opacity(snapshotVisible ? 1 : 0)
                    .animation(.easeOut(duration: 0.12), value: snapshotVisible)
            }
        }
        .frame(width: shellFrame.width, height: shellFrame.height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .position(x: shellFrame.midX, y: shellFrame.midY)
        .animation(spring, value: shellExpanded)
        .opacity(shellVisible ? 1 : 0)
        .allowsHitTesting(presentation.isPresented)
        .onAppear {
            shellVisible = presentation.isPresented
            shellExpanded = presentation.isPresented
            snapshotVisible = false
            presentation.hidesMiniPlayer = presentation.isPresented
        }
        .onChange(of: presentation.isPresented) { _, presented in
            if presented {
                // 真实 mini player 先隐藏，shell 内的快照接替它，避免两层重叠。
                snapshotVisible = false
                presentation.hidesMiniPlayer = true
                shellVisible = true
                // 先让 shell 在 mini player 位置出现一帧，再展开，避免直接跳到全屏。
                DispatchQueue.main.async {
                    withAnimation(spring) { shellExpanded = true }
                }
            } else {
                presentation.hidesMiniPlayer = true
                withAnimation(spring) { shellExpanded = false }
                withAnimation(.easeOut(duration: 0.12).delay(0.42)) {
                    snapshotVisible = true
                }
                Task {
                    // 先让真实 mini player 接管，再撤掉 shell，避免最后时刻快照盖在真实配件上。
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !presentation.isPresented else { return }
                    snapshotVisible = false
                    presentation.hidesMiniPlayer = false
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard !presentation.isPresented else { return }
                    shellVisible = false
                }
            }
        }
    }
}

/// 收起/展开过程中显示在 shell 底部的 mini player 快照。
/// 不参与真实交互，只负责在最后交接给系统 tabViewBottomAccessory。
private struct MiniPlayerSnapshotView: View {
    @ObservedObject var player: PlayerEngine
    let track: MusicTrack
    let isCompact: Bool

    var body: some View {
        HStack(spacing: isCompact ? 8 : 10) {
            TrackCover(
                track: track,
                size: isCompact ? 30 : 36,
                cornerRadius: isCompact ? 7 : 8
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(track.name)
                    .font(.system(size: isCompact ? 13 : 15, weight: .semibold))
                    .lineLimit(1)
                Text(track.singer)
                    .font(.system(size: isCompact ? 11 : 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            // 与 MiniPlayerAccessoryView 保持完全一致的按钮组与紧凑态布局。
            HStack(spacing: isCompact ? 2 : 4) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: isCompact ? 16 : 17, weight: .semibold))
                    .frame(width: isCompact ? 32 : 36, height: isCompact ? 32 : 36)
                if !isCompact {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 36, height: 36)
                }
            }
            .foregroundStyle(.primary)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

/// 三个 Tab 的内容：常驻保留滚动位置，底部预留自绘底部系统的高度
extension ContentView {
    @ViewBuilder
    func tabRoot(_ tab: AppTab) -> some View {
        Group {
            switch tab {
            case .search:
                SearchView()
            case .library:
                LibraryView()
            case .settings:
                SettingsView()
            }
        }
        .environmentObject(model)
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("lx.preferredQuality") private var preferredQualityRaw = AudioQuality.k128.rawValue

    static var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    private var sourceConfigured: Bool { sources.stored != nil }

    private var sourceStatusText: String {
        if !sourceConfigured { return "未配置" }
        if sources.isLoading { return "加载中" }
        return sources.info == nil ? "未配置" : "已配置"
    }

    private var sourceStatusColor: Color {
        if !sourceConfigured { return .red }
        if sources.isLoading { return .orange }
        return sources.info == nil ? .red : .green
    }
    @AppStorage("lx.downloadQuality") private var downloadQualityRaw = AudioQuality.k320.rawValue
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var playlists: PlaylistStore
    @StateObject private var sync = LXSyncManager()
    @EnvironmentObject private var chrome: BottomChromeModel
    @State private var cacheSize: Int64 = 0

    private var cacheSizeText: String {
        ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file)
    }

    private func refreshCacheSize() {
        cacheSize = Int64(URLCache.shared.currentDiskUsage)
    }


    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                Section {
                    NavigationLink {
                        SourcesView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(AM.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("音源")
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(sourceStatusColor)
                                        .frame(width: 7, height: 7)
                                    Text(sourceStatusText)
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                } header: {
                    Text("音源")
                }

                Section {
                    Picker("播放音质", selection: $preferredQualityRaw) {
                        ForEach(AudioQuality.allCases) { quality in
                            Text(quality.title).tag(quality.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                } header: {
                    Text("播放")
                }

                Section {
                    Picker("下载音质", selection: $downloadQualityRaw) {
                        ForEach(AudioQuality.allCases) { quality in
                            Text(quality.title).tag(quality.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                } header: {
                    Text("下载")
                }

                Section {
                    TextField("http://192.168.1.2:9527", text: $sync.serverURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("同步密码", text: $sync.password)
                    Button {
                        Task { await sync.startSync(store: playlists) }
                    } label: {
                        HStack(spacing: 8) {
                            if sync.isSyncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(sync.isSyncing ? "同步中…" : "开始同步")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(sync.isSyncing || sync.serverURL.isEmpty || sync.password.isEmpty)
                    if sync.isSyncing {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(sync.status.isEmpty ? "同步中…" : sync.status)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else if !sync.status.isEmpty {
                        Text(sync.status)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("LX 数据同步")
                }
                .id("syncSection")

                Section {
                    LabeledContent("缓存大小", value: cacheSizeText)
                    Button(role: .destructive) {
                        MusicURLCache.shared.clear()
                        URLCache.shared.removeAllCachedResponses()
                        CoverService.shared.clearCache()
                        refreshCacheSize()
                        TipCenter.shared.show("已清除缓存")
                    } label: {
                        Label("清除缓存", systemImage: "trash")
                    }
                } header: {
                    Text("缓存")
                }

                Section("关于") {
                    LabeledContent("名称", value: "SONORA")
                    LabeledContent("版本", value: Self.appVersion)
                }

                Section {
                    Color.clear
                        .frame(height: 72)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .background(KeyboardDismissSheetBridge())
            .alert(
                "本地与云端歌单不一致",
                isPresented: Binding(
                    get: { sync.pendingConflict != nil },
                    set: { presented in
                        if !presented { sync.cancelConflict() }
                    }
                ),
                presenting: sync.pendingConflict
            ) { _ in
                Button("覆盖云端（以本地为最新）", role: .destructive) {
                    Task { await sync.resolveConflict(.useLocal, store: playlists) }
                }
                Button("覆盖本地（以云端为最新）", role: .destructive) {
                    Task { await sync.resolveConflict(.useRemote, store: playlists) }
                }
                Button("取消", role: .cancel) {
                    sync.cancelConflict()
                }
            } message: { conflict in
                Text("本机：\(conflict.localPlaylists) 个歌单、\(conflict.localTracks) 首歌曲\n云端：\(conflict.remotePlaylists) 个歌单、\(conflict.remoteTracks) 首歌曲\n请选择以哪一方为准。")
            }
            .task {
                refreshCacheSize()
                #if DEBUG
                if ProcessInfo.processInfo.environment["LX_AUTO_SCROLL_SYNC"] == "1" {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    withAnimation { proxy.scrollTo("syncSection", anchor: .center) }
                }
                #endif
            }
            }
            .task {
                #if DEBUG
                if let url = ProcessInfo.processInfo.environment["LX_AUTO_SYNC_URL"],
                   let password = ProcessInfo.processInfo.environment["LX_AUTO_SYNC_PASSWORD"] {
                    sync.serverURL = url
                    sync.password = password
                    await sync.startSync(store: playlists)
                }
                #endif
            }
            .onChange(of: sync.errorMessage) { _, value in
                if let value, !value.isEmpty {
                    TipCenter.shared.error(value)
                    sync.dismissError()
                }
            }
            .onChange(of: sync.status) { _, value in
                if value.hasPrefix("已") {
                    TipCenter.shared.show(value)
                } else if value.hasPrefix("服务器没有") {
                    TipCenter.shared.show(value, symbol: "info.circle.fill", tint: .blue)
                }
            }
        }
        .overlay {
            TipOverlay()
        }
    }
}


struct DownloadManagerView: View {
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var downloads: DownloadManager

    private var hasActive: Bool {
        downloads.currentTrack != nil || !downloads.pending.isEmpty
    }

    var body: some View {
        List {
            Section {
                if !hasActive {
                    Text("暂无正在下载的歌曲")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                } else {
                    if let track = downloads.currentTrack {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                TrackCover(track: track, size: 44, cornerRadius: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.name)
                                        .font(.system(size: 16, weight: .medium))
                                        .lineLimit(1)
                                    Text("\(track.singer) · \(Int((downloads.currentProgress * 100).rounded()))%")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Button {
                                    downloads.cancel(track)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 20))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("取消下载")
                            }
                            ProgressView(value: downloads.currentProgress)
                                .tint(AM.accent)
                        }
                        .padding(.vertical, 2)
                    }

                    ForEach(downloads.pending) { track in
                        HStack(spacing: 12) {
                            TrackCover(track: track, size: 36, cornerRadius: 6)
                                .opacity(0.55)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.name)
                                    .font(.system(size: 15))
                                    .lineLimit(1)
                                Text("等待下载")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Button {
                                downloads.cancel(track)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("取消排队")
                        }
                    }
                }
            } header: {
                HStack {
                    Text("正在下载")
                    Spacer()
                    if !downloads.pending.isEmpty {
                        Button("取消排队") { downloads.cancelPending() }
                            .font(.caption)
                            .textCase(nil)
                    }
                }
            }

            Section {
                if downloads.history.isEmpty {
                    Text("暂无记录")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(downloads.history) { entry in
                        HStack(spacing: 10) {
                            Image(systemName: entry.success ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(entry.success ? Color.green : Color.red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .font(.system(size: 14))
                                    .lineLimit(1)
                                Text(entry.success
                                     ? "\(entry.singer) · \(Self.timeText(entry.date))"
                                     : "\(entry.message ?? "下载失败") · \(Self.timeText(entry.date))")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if !entry.success {
                                Button {
                                    Task { await downloads.retry(entry, source: sources) }
                                } label: {
                                    Text("重试")
                                        .font(.system(size: 13, weight: .medium))
                                        .padding(.horizontal, 12)
                                        .frame(height: 28)
                                        .background(AM.accent.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(AM.accent)
                            }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("下载历史")
                    Spacer()
                    if !downloads.history.isEmpty {
                        Button("清空") { downloads.clearHistory() }
                            .font(.caption)
                            .textCase(nil)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle("下载管理")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M月d日 HH:mm"
        return formatter.string(from: date)
    }
}

enum DownloadSortOption: String, CaseIterable, Identifiable {
    case recent = "最近下载"
    case name = "按歌名"
    case artist = "按歌手"
    case quality = "按音质"

    var id: String { rawValue }
}

struct DownloadsView: View {
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @State private var query = ""
    @State private var trackForPlaylist: MusicTrack?
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var sortOption: DownloadSortOption = .recent

    private var filteredRecords: [DownloadRecord] {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        var list = downloads.records
        if !keyword.isEmpty {
            list = list.filter {
                LibrarySearch.matches(keyword, fields: [$0.name, $0.singer, $0.quality])
            }
        }
        switch sortOption {
        case .recent:
            return list
        case .name:
            return list.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        case .artist:
            return list.sorted { $0.singer.localizedCompare($1.singer) == .orderedAscending }
        case .quality:
            let order: [String: Int] = ["flac24bit": 4, "flac": 3, "320k": 2, "128k": 1]
            return list.sorted { (order[$0.quality] ?? 0) > (order[$1.quality] ?? 0) }
        }
    }

    var body: some View {
        Group {
            if downloads.records.isEmpty {
                ContentUnavailableView("还没有下载", systemImage: "arrow.down.circle")
            } else {
                List {
                    Section {
                        LibraryInlineSearchBar(text: $query, prompt: "搜索已下载歌曲")
                            .librarySearchRow()
                    }

                    if filteredRecords.isEmpty {
                        ContentUnavailableView.search(text: query)
                            .listRowInsets(EdgeInsets(top: 40, leading: 16, bottom: 40, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    } else {
                        if !isSelecting {
                            Section {
                                AMPlayShuffleBar(
                                    isEnabled: !filteredRecords.isEmpty,
                                    onPlay: { playAll(filteredRecords) },
                                    onShuffle: { shuffleAll(filteredRecords) }
                                )
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                            }
                        }

                        ForEach(filteredRecords) { record in
                            if isSelecting {
                                Button {
                                    toggleSelection(record.id)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: selectedIDs.contains(record.id) ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 20))
                                            .foregroundStyle(selectedIDs.contains(record.id) ? AM.accent : Color.secondary)
                                        rowLabel(record)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            } else {
                                row(record)
                            }
                        }
                        .onDelete(perform: downloads.remove)
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.immediately)
                .safeAreaInset(edge: .bottom) {
                    if isSelecting {
                        selectionBar
                    }
                }
            }
        }
        .navigationTitle("已下载")
        .toolbar {
            if isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selectedIDs.count == filteredRecords.count ? "取消全选" : "全选") {
                        if selectedIDs.count == filteredRecords.count {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(filteredRecords.map(\.id))
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        isSelecting = false
                        selectedIDs.removeAll()
                    }
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Section("排序方式") {
                            ForEach(DownloadSortOption.allCases) { option in
                                Button {
                                    sortOption = option
                                } label: {
                                    if sortOption == option {
                                        Label(option.rawValue, systemImage: "checkmark")
                                    } else {
                                        Text(option.rawValue)
                                    }
                                }
                            }
                        }
                        Divider()
                        Button {
                            selectedIDs.removeAll()
                            isSelecting = true
                        } label: {
                            Label("选择歌曲", systemImage: "checkmark.circle")
                        }
                        Button(role: .destructive) {
                            TipCenter.shared.confirm(
                                "确定删除全部 \(downloads.records.count) 首已下载歌曲？",
                                confirmTitle: "删除全部"
                            ) {
                                downloads.removeAll()
                            }
                        } label: {
                            Label("删除全部", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("管理已下载")
                }
            }
        }
        .sheet(item: $trackForPlaylist) { track in
            AddToPlaylistView(track: track)
        }
        .onChange(of: downloads.errorMessage) { _, value in
            if let value, !value.isEmpty {
                TipCenter.shared.error(value)
                downloads.dismissError()
            }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_PLAY_DOWNLOAD"] == "1",
               let first = downloads.records.first {
                play(first)
            }
            #endif
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 12) {
            Text("已选 \(selectedIDs.count) 首")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            Spacer()
            Button(role: .destructive) {
                let ids = selectedIDs
                guard !ids.isEmpty else { return }
                downloads.remove(ids: ids)
                selectedIDs.removeAll()
                if downloads.records.isEmpty { isSelecting = false }
            } label: {
                Label("删除所选", systemImage: "trash")
                    .font(.system(size: 15, weight: .semibold))
            }
            .disabled(selectedIDs.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func rowLabel(_ record: DownloadRecord) -> some View {
        let isCurrent = player.current?.id == record.id
        return HStack(spacing: 12) {
            TrackCover(track: track(for: record), size: AM.rowCoverSize, cornerRadius: AM.coverCorner)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isCurrent ? AM.accent : Color.primary)
                    .lineLimit(1)
                Text("\(record.singer) · \(record.quality)")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
        }
    }

    private func row(_ record: DownloadRecord) -> some View {
        let isCurrent = player.current?.id == record.id
        return HStack(spacing: 12) {
            TrackCover(track: track(for: record), size: AM.rowCoverSize, cornerRadius: AM.coverCorner)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isCurrent ? AM.accent : Color.primary)
                    .lineLimit(1)
                Text("\(record.singer) · \(record.quality)")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isCurrent {
                NowPlayingBars(isPlaying: player.isPlaying)
            }
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(AM.accent)
                .accessibilityLabel("已下载")

            Menu {
                Button {
                    play(record)
                } label: {
                    Label(
                        isCurrent && player.isPlaying ? "暂停" : "播放",
                        systemImage: isCurrent && player.isPlaying ? "pause.fill" : "play.fill"
                    )
                }

                Button {
                    trackForPlaylist = record.musicTrack
                } label: {
                    Label("添加到歌单", systemImage: "text.badge.plus")
                }

                ShareSongButton(track: record.musicTrack)

                Button(role: .destructive) {
                    if let index = downloads.records.firstIndex(where: { $0.id == record.id }) {
                        downloads.remove(at: IndexSet(integer: index))
                    }
                } label: {
                    Label("删除下载", systemImage: "trash")
                }

                Section {
                    Text("\(record.platform.title) · \(record.quality)")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .listRowSeparator(.hidden)
        .overlay(alignment: .bottom) {
            AMHairline().padding(.leading, AM.rowCoverSize + 12)
        }
        .onTapGesture { play(record) }
    }

    private func playAll(_ records: [DownloadRecord]) {
        guard let first = records.first else { return }
        coordinator.isShuffle = false
        play(first, queue: records)
    }

    private func shuffleAll(_ records: [DownloadRecord]) {
        guard let random = records.randomElement() else { return }
        coordinator.isShuffle = true
        play(random, queue: records)
    }

    private func track(for record: DownloadRecord) -> MusicTrack {
        var track = record.musicTrack
        track.localCoverURL = downloads.coverURL(record)
        return track
    }

    private func play(_ record: DownloadRecord, queue: [DownloadRecord]? = nil) {
        if player.current?.id == record.id, queue == nil {
            player.toggle()
            return
        }
        Task {
            await coordinator.play(record: record, queue: queue ?? downloads.records)
        }
    }
}

// MARK: - Custom playlists

struct PlaylistsView: View {
    @EnvironmentObject private var chrome: BottomChromeModel
    @EnvironmentObject private var store: PlaylistStore
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @State private var showNameEditor = false
    @State private var renameID: String?
    @State private var nameInput = ""
    @State private var query = ""
    @State private var openFirst = false

    private var filteredPlaylists: [UserPlaylist] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return store.playlists }
        return store.playlists.filter { playlist in
            if LibrarySearch.matches(query, fields: [playlist.name]) { return true }
            return playlist.tracks.contains {
                LibrarySearch.matches(query, fields: [$0.musicTrack.name, $0.musicTrack.singer])
            }
        }
    }

    var body: some View {
        Group {
            if store.playlists.isEmpty {
                ContentUnavailableView("还没有歌单", systemImage: "music.note.list")
            } else {
                List {
                    Section {
                        LibraryInlineSearchBar(text: $query, prompt: "搜索播放列表、歌曲")
                            .librarySearchRow()
                    }

                    if filteredPlaylists.isEmpty {
                        ContentUnavailableView.search(text: query)
                            .listRowInsets(EdgeInsets(top: 40, leading: 16, bottom: 40, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(filteredPlaylists) { playlist in
                            NavigationLink {
                                PlaylistDetailView(playlistID: playlist.id)
                            } label: {
                                row(playlist)
                            }
                            .contextMenu {
                                Button {
                                    beginRename(playlist)
                                } label: {
                                    Label("修改名称", systemImage: "pencil")
                                }
                            }
                        }
                        .onDelete(perform: store.remove)
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .navigationTitle("播放列表")
        .navigationDestination(isPresented: $openFirst) {
            if let first = store.playlists.first {
                PlaylistDetailView(playlistID: first.id)
            }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_OPEN_PLAYLIST"] == "1" {
                openFirst = true
            }
            #endif
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    renameID = nil
                    nameInput = ""
                    showNameEditor = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .overlay {
            if showNameEditor {
                PlaylistNameEditorOverlay(
                    title: renameID == nil ? "新建歌单" : "修改歌单名称",
                    confirmTitle: renameID == nil ? "创建" : "保存",
                    initialName: nameInput,
                    originalName: renameID == nil ? nil : nameInput,
                    onCancel: { showNameEditor = false },
                    onSave: { newName in
                        if let renameID {
                            store.rename(renameID, name: newName)
                        } else {
                            _ = store.create(name: newName)
                        }
                        showNameEditor = false
                    }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: showNameEditor)
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_PLAY_PLAYLIST"] == "1",
               let playlist = store.playlists.first {
                let index = Int(ProcessInfo.processInfo.environment["LX_AUTO_PLAYLIST_INDEX"] ?? "0") ?? 0
                let tracks = playlist.tracks.map(\.musicTrack)
                if tracks.indices.contains(index) {
                    await coordinator.play(track: tracks[index], queue: tracks)
                }
            }
            #endif
        }
    }

    private func beginRename(_ playlist: UserPlaylist) {
        renameID = playlist.id
        nameInput = playlist.name
        showNameEditor = true
    }

    private func row(_ playlist: UserPlaylist) -> some View {
        HStack(spacing: 12) {
            if let first = playlist.tracks.first {
                TrackCover(track: first.musicTrack, size: AM.rowCoverSize, cornerRadius: AM.coverCorner)
            } else {
                RoundedRectangle(cornerRadius: AM.coverCorner)
                    .fill(Color.secondary.opacity(0.12))
                    .frame(width: AM.rowCoverSize, height: AM.rowCoverSize)
                    .overlay(Image(systemName: "music.note.list").foregroundStyle(.secondary))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                Text("歌单 · \(playlist.tracks.count) 首")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// 歌单名称编辑浮层：固定在页面顶部，不占用底部输入法区域。
struct PlaylistNameEditorOverlay: View {
    let title: String
    let confirmTitle: String
    let originalName: String?
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @State private var name: String
    @FocusState private var isFocused: Bool

    init(
        title: String,
        confirmTitle: String,
        initialName: String,
        originalName: String? = nil,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String) -> Void
    ) {
        self.title = title
        self.confirmTitle = confirmTitle
        self.originalName = originalName
        self.onCancel = onCancel
        self.onSave = onSave
        _name = State(initialValue: initialName)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        guard !trimmedName.isEmpty else { return false }
        if let originalName {
            return trimmedName != originalName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return true
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Button("取消") { onCancel() }
                        .font(.system(size: 16))
                    Spacer(minLength: 0)
                    Text(title)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button(confirmTitle) { save() }
                        .font(.system(size: 16, weight: .semibold))
                        .disabled(!canSave)
                }
                .padding(.horizontal, 4)

                HStack(spacing: 10) {
                    TextField("歌单名称", text: $name)
                        .font(.system(size: 17))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .focused($isFocused)
                        .onSubmit {
                            if canSave { save() }
                        }

                    if !name.isEmpty {
                        Button {
                            name = ""
                            isFocused = false
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 17))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空名称")
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 48)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemBackground))
                )
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.regularMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
            .padding(.horizontal, 16)
            .padding(.top, 10)
        }
        .task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            isFocused = true
        }
    }

    private func save() {
        let value = trimmedName
        guard !value.isEmpty else { return }
        onSave(value)
    }
}

enum PlaylistSortOption: String, CaseIterable, Identifiable {
    case added = "默认顺序"
    case name = "按歌名"
    case artist = "按歌手"
    case duration = "按时长"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .added: return "list.number"
        case .name: return "textformat.abc"
        case .artist: return "person"
        case .duration: return "clock"
        }
    }
}

struct PlaylistDetailView: View {
    let playlistID: String
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: PlaylistStore
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var sources: SourceManager

    @State private var query = ""
    @State private var sortOption: PlaylistSortOption = .added
    @State private var showRename = false
    @State private var renameName = ""

    private var playlist: UserPlaylist? { store.playlist(id: playlistID) }

    private var tracks: [MusicTrack] {
        (playlist?.tracks ?? []).map { track(for: $0) }
    }

    private var allDownloaded: Bool {
        !tracks.isEmpty && tracks.allSatisfy { downloads.isDownloaded($0) }
    }

    /// 搜索 + 排序后的可见条目
    private var visibleSaved: [SavedTrack] {
        guard let playlist else { return [] }
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var items = playlist.tracks
        if !keyword.isEmpty {
            items = items.filter { saved in
                let t = track(for: saved)
                return t.name.lowercased().contains(keyword)
                    || t.singer.lowercased().contains(keyword)
                    || t.albumName.lowercased().contains(keyword)
            }
        }
        switch sortOption {
        case .added:
            return items
        case .name:
            return items.sorted { track(for: $0).name.localizedCompare(track(for: $1).name) == .orderedAscending }
        case .artist:
            return items.sorted { track(for: $0).singer.localizedCompare(track(for: $1).singer) == .orderedAscending }
        case .duration:
            return items.sorted { track(for: $0).duration < track(for: $1).duration }
        }
    }

    private var visibleTracks: [MusicTrack] {
        visibleSaved.map { track(for: $0) }
    }

    var body: some View {
        Group {
            if let playlist, !playlist.tracks.isEmpty {
                List {
                    Section {
                        // 搜索框随列表滚动：在顶部时可见，向上滚动自然滑出
                        playlistSearchBar
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)

                        header(playlist)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

                    if visibleSaved.isEmpty {
                        ContentUnavailableView.search(text: query)
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(visibleSaved) { saved in
                            row(saved, playlistID: playlist.id)
                                .swipeActions {
                                    Button(role: .destructive) {
                                        store.removeTrack(saved.id, from: playlistID)
                                    } label: {
                                        Label("移除", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.immediately)
            } else {
                ContentUnavailableView("歌单还是空的", systemImage: "music.note.list")
            }
        }
        .navigationTitle(playlist?.name ?? "歌单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        renameName = playlist?.name ?? ""
                        showRename = true
                    } label: {
                        Label("修改名称", systemImage: "pencil")
                    }
                    Divider()
                    Section("排序方式") {
                        ForEach(PlaylistSortOption.allCases) { option in
                            Button {
                                sortOption = option
                            } label: {
                                if sortOption == option {
                                    Label(option.rawValue, systemImage: "checkmark")
                                } else {
                                    Label(option.rawValue, systemImage: option.symbol)
                                }
                            }
                        }
                    }
                    Divider()
                    Button(role: .destructive) {
                        store.delete(playlistID)
                        dismiss()
                    } label: {
                        Label("移除该播放列表", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                }
                .accessibilityLabel("播放列表设置")
            }
        }
        .overlay {
            if showRename {
                PlaylistNameEditorOverlay(
                    title: "修改歌单名称",
                    confirmTitle: "保存",
                    initialName: playlist?.name ?? renameName,
                    originalName: playlist?.name ?? renameName,
                    onCancel: { showRename = false },
                    onSave: { newName in
                        store.rename(playlistID, name: newName)
                        showRename = false
                    }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: showRename)
    }

    private var playlistSearchBar: some View {
        LibraryInlineSearchBar(text: $query, prompt: "搜索歌曲")
    }

    // MARK: - 头部

    @ViewBuilder
    private func header(_ playlist: UserPlaylist) -> some View {
        VStack(spacing: 14) {
            PlaylistCollage(tracks: Array(tracks.prefix(4)))
                .frame(width: 220, height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 12, y: 6)

            VStack(spacing: 3) {
                Text(playlist.name)
                    .font(.system(size: 26, weight: .bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text("\(tracks.count) 首歌曲")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 16) {
                // 随机播放
                glassCircleButton(systemImage: "shuffle", size: 52) {
                    shuffleAll()
                }
                .accessibilityLabel("随机播放")

                // 播放
                Button {
                    playAll()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 17, weight: .bold))
                        Text("播放")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(width: 170, height: 52)
                    .background(Capsule().fill(Color.primary))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放")

                // 下载：全部已下载时显示对勾
                glassCircleButton(
                    systemImage: allDownloaded ? "arrow.down.circle.fill" : "arrow.down",
                    size: 52
                ) {
                    if !allDownloaded {
                        let missing = tracks.filter { !downloads.isDownloaded($0) }.count
                        TipCenter.shared.confirm(
                            "将下载该歌单中尚未下载的 \(missing) 首歌曲",
                            confirmTitle: "下载全部",
                            destructive: false
                        ) {
                            downloadAll()
                        }
                    }
                }
                .accessibilityLabel(allDownloaded ? "已全部下载" : "下载全部")
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private func glassCircleButton(
        systemImage: String,
        size: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
    }

    /// 2×2 封面拼贴：不足 4 首时用已有封面补齐
    private struct PlaylistCollage: View {
        let tracks: [MusicTrack]

        private var padded: [MusicTrack] {
            var list = tracks
            while list.count < 4, let last = list.last ?? tracks.first {
                list.append(last)
            }
            return Array(list.prefix(4))
        }

        var body: some View {
            GeometryReader { proxy in
                let side = (proxy.size.width - 2) / 2
                let items = padded
                VStack(spacing: 2) {
                    HStack(spacing: 2) {
                        cell(items[0], side: side)
                        cell(items[1], side: side)
                    }
                    HStack(spacing: 2) {
                        cell(items[2], side: side)
                        cell(items[3], side: side)
                    }
                }
            }
        }

        private func cell(_ track: MusicTrack, side: CGFloat) -> some View {
            TrackCover(track: track, size: side, cornerRadius: 0)
                .frame(width: side, height: side)
                .clipped()
        }
    }

    // MARK: - 行

    private func row(_ saved: SavedTrack, playlistID: String) -> some View {
        let track = track(for: saved)
        let isCurrent = coordinator.currentTrack?.id == track.id
        let downloaded = downloads.isDownloaded(track)
        return HStack(spacing: 12) {
            TrackCover(track: track, size: AM.rowCoverSize, cornerRadius: AM.coverCorner)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isCurrent ? AM.accent : Color.primary)
                    .lineLimit(1)
                Text(track.subtitle)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)

            if isCurrent {
                NowPlayingBars(isPlaying: coordinator.isPlaying)
            }

            // 已下载统一使用向下箭头标识
            if downloaded {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(AM.accent)
                    .accessibilityLabel("已下载")
            }

            Menu {
                Button {
                    Task { await coordinator.play(track: track, queue: visibleTracks) }
                } label: {
                    Label("播放", systemImage: "play.fill")
                }

                Button {
                    Task { await downloads.enqueue(track: track, source: sources) }
                } label: {
                    Label(
                        downloaded ? "已下载" : "下载",
                        systemImage: downloaded ? "arrow.down.circle.fill" : "arrow.down.circle"
                    )
                }
                .disabled(downloaded || downloads.isDownloading(track))

                Button(role: .destructive) {
                    store.removeTrack(saved.id, from: playlistID)
                } label: {
                    Label("从歌单移除", systemImage: "minus.circle")
                }

                Section {
                    Text("\(track.platform.title) · \(track.interval)")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .listRowSeparator(.hidden)
        .overlay(alignment: .bottom) {
            AMHairline().padding(.leading, AM.rowCoverSize + 12)
        }
        .onTapGesture {
            Task { await coordinator.play(track: track, queue: visibleTracks) }
        }
    }

    private func track(for saved: SavedTrack) -> MusicTrack {
        var track = saved.musicTrack
        if let record = downloads.records.first(where: {
            $0.id == track.id || ($0.platform == track.platform && $0.songmid == track.songmid)
        }) {
            track.localCoverURL = downloads.coverURL(record)
        }
        return track
    }

    private func playAll() {
        Task { await coordinator.playAll(visibleTracks) }
    }

    private func shuffleAll() {
        Task { await coordinator.shuffleAll(visibleTracks) }
    }

    private func downloadAll() {
        guard !allDownloaded else { return }
        let missing = tracks.filter { !downloads.isDownloaded($0) }
        Task {
            for track in missing {
                await downloads.enqueue(track: track, source: sources)
            }
        }
    }
}

struct AddToPlaylistView: View {
    let track: MusicTrack
    @EnvironmentObject private var store: PlaylistStore
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        TrackCover(track: track, size: 46, cornerRadius: 8)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(track.name).lineLimit(1)
                            Text(track.singer)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("选择歌单") {
                    ForEach(store.playlists) { playlist in
                        Button {
                            let added = store.add(track, to: playlist.id)
                            if added {
                                TipCenter.shared.show(
                                    "已加入「\(playlist.name)」",
                                    symbol: "text.badge.plus",
                                    tint: AM.accent
                                )
                            } else {
                                TipCenter.shared.show(
                                    "《\(track.name)》已在「\(playlist.name)」中",
                                    symbol: "info.circle.fill",
                                    tint: .blue
                                )
                            }
                            dismiss()
                        } label: {
                            HStack {
                                Text(playlist.name)
                                Spacer()
                                Text("\(playlist.tracks.count) 首")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("新建歌单") {
                    TextField("歌单名称", text: $newName)
                    Button("新建并添加") {
                        let playlist = store.create(name: newName)
                        if store.add(track, to: playlist.id) {
                            TipCenter.shared.show(
                                "已加入「\(playlist.name)」",
                                symbol: "text.badge.plus",
                                tint: AM.accent
                            )
                        }
                        dismiss()
                    }
                    .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("添加到歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Charts

/// 榜单浏览（平台切换 + 卡片网格），可嵌入搜索页空态或独立弹出
struct ChartsBoardBrowser: View {
    @State private var platform: MusicPlatform = .wy
    @State private var selectedBoard: ChartBoard?

    private var boards: [ChartBoard] { ChartService.shared.boards(for: platform) }

    var body: some View {
        VStack(spacing: 0) {
            Picker("平台", selection: $platform) {
                ForEach(ChartService.chartPlatforms) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                    spacing: 12
                ) {
                    // 用位置作为 id：切换平台时复用同一批卡片视图，避免玻璃效果整体重建导致闪烁
                    ForEach(Array(boards.enumerated()), id: \.offset) { index, board in
                        Button {
                            selectedBoard = board
                        } label: {
                            ChartBoardCard(board: board, index: index)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 120)
                .transaction { $0.animation = nil }
            }
            .scrollDismissesKeyboard(.immediately)
        }
        // 榜单歌曲页以弹出窗口呈现，避免导航栈返回异常
        .sheet(item: $selectedBoard) { board in
            ChartSongsSheet(board: board)
        }
        .task {
            #if DEBUG
            if let value = ProcessInfo.processInfo.environment["LX_AUTO_CHART_PLATFORM"],
               let selected = MusicPlatform(rawValue: value) {
                platform = selected
            }
            #endif
        }
    }
}

/// 榜单歌曲页的弹出窗口容器（带关闭按钮）
struct ChartSongsSheet: View {
    let board: ChartBoard
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ChartSongsView(board: board)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("关闭") { dismiss() }
                    }
                }
        }
        // sheet 是独立层级，需要在本层再挂一次全局提示层
        .overlay {
            TipOverlay()
        }
    }
}

struct ChartBoardCard: View {
    let board: ChartBoard
    let index: Int

    /// 每个平台 3 套同色系渐变，按序号轮换：既保持平台辨识度，又不至于所有卡片一模一样
    private var palette: [Color] {
        let pairs: [(Double, Double, Double, Double, Double, Double)]
        switch board.platform {
        case .kw:
            pairs = [
                (0.99, 0.45, 0.20, 0.86, 0.16, 0.35),
                (0.99, 0.62, 0.24, 0.90, 0.28, 0.18),
                (0.95, 0.35, 0.45, 0.72, 0.10, 0.30),
            ]
        case .kg:
            pairs = [
                (0.16, 0.55, 0.95, 0.36, 0.28, 0.85),
                (0.20, 0.70, 0.92, 0.18, 0.35, 0.75),
                (0.42, 0.45, 0.95, 0.28, 0.18, 0.62),
            ]
        case .tx:
            pairs = [
                (0.18, 0.72, 0.55, 0.10, 0.42, 0.62),
                (0.24, 0.78, 0.62, 0.08, 0.50, 0.45),
                (0.15, 0.62, 0.70, 0.08, 0.35, 0.55),
            ]
        case .wy:
            pairs = [
                (0.92, 0.18, 0.28, 0.55, 0.10, 0.32),
                (0.95, 0.30, 0.42, 0.62, 0.08, 0.25),
                (0.85, 0.15, 0.45, 0.45, 0.06, 0.30),
            ]
        default:
            pairs = [(0.5, 0.5, 0.5, 0.2, 0.2, 0.2)]
        }
        let pair = pairs[index % pairs.count]
        return [
            Color(red: pair.0, green: pair.1, blue: pair.2),
            Color(red: pair.3, green: pair.4, blue: pair.5),
        ]
    }

    /// 音源图标
    private var platformSymbol: String {
        switch board.platform {
        case .kw: return "music.note"
        case .kg: return "music.mic"
        case .tx: return "music.note.list"
        case .wy: return "cloud"
        case .mg: return "waveform"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(board.name)
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .shadow(color: .black.opacity(0.18), radius: 4, y: 1)

            Spacer(minLength: 8)

            // 音源徽章：液态玻璃胶囊
            HStack(spacing: 6) {
                Image(systemName: platformSymbol)
                    .font(.system(size: 11, weight: .semibold))
                Text(board.platform.title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glassEffect(.regular, in: Capsule())
        }
        .padding(14)
        .frame(height: 148)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.system(size: 46, weight: .bold))
                .foregroundStyle(.white.opacity(0.18))
                .offset(x: 6, y: -6)
        }
        // 卡片：红色主题的液态玻璃（保留平台配色，改为玻璃质感）
        .glassEffect(
            .regular.tint(palette[0].opacity(0.82)).interactive(),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
    }
}

struct ChartSongsView: View {
    let board: ChartBoard
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var playlists: PlaylistStore
    @EnvironmentObject private var player: PlayerEngine

    @State private var tracks: [MusicTrack] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var trackForPlaylist: MusicTrack?
    @State private var isSaving = false

    private var isFavorited: Bool {
        playlists.playlists.contains { $0.name == board.name }
    }

    private var allDownloaded: Bool {
        !tracks.isEmpty && tracks.allSatisfy { downloads.isDownloaded($0) }
    }

    var body: some View {
        List {
            Section {
                header
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            ForEach(tracks) { track in
                row(track)
            }
            if isLoading {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle("\(board.platform.title) · \(board.name)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await saveChart() }
                } label: {
                    Image(systemName: isFavorited ? "heart.fill" : "heart")
                        .foregroundStyle(isFavorited ? AM.accent : Color.primary)
                }
                .disabled(tracks.isEmpty || isSaving)
                .accessibilityLabel("收藏排行榜")
            }
        }
        .task { await load() }
        .sheet(item: $trackForPlaylist) { track in
            AddToPlaylistView(track: track)
                .environmentObject(playlists)
        }
        .onChange(of: errorMessage) { _, value in
            if let value, !value.isEmpty {
                TipCenter.shared.error(value)
                errorMessage = nil
            }
        }
    }

    // MARK: - 头部（与媒体库歌单页一致的样式）

    private var header: some View {
        VStack(spacing: 14) {
            ChartCollage(tracks: Array(tracks.prefix(4)))
                .frame(width: 220, height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 12, y: 6)

            VStack(spacing: 3) {
                Text(board.name)
                    .font(.system(size: 26, weight: .bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(tracks.isEmpty ? board.platform.title : "\(board.platform.title) · \(tracks.count) 首歌曲")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 16) {
                glassCircleButton(systemImage: "shuffle", size: 52) {
                    shuffleAll()
                }
                .accessibilityLabel("随机播放")

                Button {
                    playAll()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 17, weight: .bold))
                        Text("播放")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(width: 170, height: 52)
                    .background(Capsule().fill(Color.primary))
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)
                .accessibilityLabel("播放")

                glassCircleButton(systemImage: allDownloaded ? "arrow.down.circle.fill" : "arrow.down", size: 52) {
                    if !allDownloaded {
                        let missing = tracks.filter { !downloads.isDownloaded($0) }.count
                        TipCenter.shared.confirm(
                            "将下载该榜单中尚未下载的 \(missing) 首歌曲",
                            confirmTitle: "下载全部",
                            destructive: false
                        ) {
                            downloadAll()
                        }
                    }
                }
                .accessibilityLabel(allDownloaded ? "已全部下载" : "下载全部")
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private func glassCircleButton(
        systemImage: String,
        size: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
    }

    private struct ChartCollage: View {
        let tracks: [MusicTrack]

        private var padded: [MusicTrack] {
            var list = tracks
            while list.count < 4, let last = list.last ?? tracks.first {
                list.append(last)
            }
            return Array(list.prefix(4))
        }

        var body: some View {
            GeometryReader { proxy in
                let side = (proxy.size.width - 2) / 2
                let items = padded
                if items.count == 4 {
                    VStack(spacing: 2) {
                        HStack(spacing: 2) {
                            cell(items[0], side: side)
                            cell(items[1], side: side)
                        }
                        HStack(spacing: 2) {
                            cell(items[2], side: side)
                            cell(items[3], side: side)
                        }
                    }
                } else {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemFill))
                        .overlay {
                            Image(systemName: "chart.bar.fill")
                                .font(.system(size: 48, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                }
            }
        }

        private func cell(_ track: MusicTrack, side: CGFloat) -> some View {
            TrackCover(track: track, size: side, cornerRadius: 0)
                .frame(width: side, height: side)
                .clipped()
        }
    }

    // MARK: - 行（仅保留「…」操作按钮）

    private func row(_ track: MusicTrack) -> some View {
        let isCurrent = player.current?.id == track.id
        return HStack(spacing: 12) {
            TrackCover(track: track, size: AM.rowCoverSize, cornerRadius: AM.coverCorner)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isCurrent ? AM.accent : Color.primary)
                    .lineLimit(1)
                Text(track.subtitle)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)

            if isCurrent {
                NowPlayingBars(isPlaying: player.isPlaying)
            }

            if downloads.isDownloaded(track) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(AM.accent)
                    .accessibilityLabel("已下载")
            }

            Menu {
                Button {
                    trackForPlaylist = track
                } label: {
                    Label("加入歌单", systemImage: "text.badge.plus")
                }

                Button {
                    Task { await download(track) }
                } label: {
                    Label(downloads.isDownloaded(track) ? "已下载" : "下载", systemImage: downloads.isDownloaded(track) ? "arrow.down.circle.fill" : "arrow.down.circle")
                }
                .disabled(downloads.isDownloaded(track))
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .listRowSeparator(.hidden)
        .overlay(alignment: .bottom) {
            AMHairline().padding(.leading, AM.rowCoverSize + 12)
        }
        .onTapGesture {
            if player.current?.id == track.id {
                player.toggle()
            } else {
                Task { await coordinator.play(track: track, queue: tracks) }
            }
        }
    }

    // MARK: - 行为

    /// 收藏排行榜：把当前榜单歌曲存成本地歌单
    private func saveChart() async {
        guard !isSaving, !tracks.isEmpty else { return }
        if isFavorited {
            TipCenter.shared.show("已收藏过《\(board.name)》", symbol: "heart.fill", tint: AM.accent)
            return
        }
        isSaving = true
        defer { isSaving = false }
        let target = playlists.create(name: board.name)
        playlists.add(tracks, to: target.id)
        TipCenter.shared.show("已收藏《\(board.name)》· \(tracks.count) 首", symbol: "heart.fill", tint: AM.accent)
    }

    private func playAll() {
        Task { await coordinator.playAll(tracks) }
    }

    private func shuffleAll() {
        Task { await coordinator.shuffleAll(tracks) }
    }

    private func downloadAll() {
        guard !allDownloaded else { return }
        let missing = tracks.filter { !downloads.isDownloaded($0) }
        Task {
            for track in missing {
                await download(track)
            }
        }
    }

    private func load() async {
        guard tracks.isEmpty, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            tracks = try await ChartService.shared.songs(for: board)
            DebugLog.write("[CHART] \(board.platform.rawValue) \(board.name) count=\(tracks.count)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func download(_ track: MusicTrack) async {
        await sources.reloadIfNeeded()
        await downloads.enqueue(track: track, source: sources)
        if let error = downloads.errorMessage {
            errorMessage = error
        }
    }
}

struct PlaybackToastBanner: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }
}

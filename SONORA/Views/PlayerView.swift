import SwiftUI
import UIKit
import CoreImage
import MediaPlayer
import AVKit

struct MiniPlayerBar: View {
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    let track: MusicTrack
    var namespace: Namespace.ID? = nil
    @Binding var showPlayer: Bool

    var body: some View {
        HStack(spacing: 12) {
            cover

            VStack(alignment: .leading, spacing: 1) {
                Text(track.name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text(track.singer)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture { showPlayer = true }

            Spacer(minLength: 8)

            // 空间不足时（分屏、横屏等）自动收起「下一首」，只保留播放/暂停
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    playPauseButton
                    nextButton
                }
                playPauseButton
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(height: 54)
        .background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(alignment: .bottom) {
            // 播放进度：贴在卡片底部的细线，不参与布局
            GeometryReader { proxy in
                Capsule()
                    .fill(AM.accent.opacity(0.9))
                    .frame(width: max(0, proxy.size.width * player.progress), height: 2)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture { showPlayer = true }
        .padding(.horizontal, 10)
    }

    private var playPauseButton: some View {
        Button {
            player.toggle()
        } label: {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 19, weight: .medium))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var nextButton: some View {
        Button {
            Task { await coordinator.next() }
        } label: {
            Image(systemName: "forward.fill")
                .font(.system(size: 17, weight: .medium))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var cover: some View {
        let image = TrackCover(track: track, size: AM.miniCoverSize, cornerRadius: AM.coverCorner)
        if let namespace {
            image.matchedGeometryEffect(id: "nowPlayingCover", in: namespace, isSource: !showPlayer)
        } else {
            image
        }
    }
}

/// 播放页控件按压反馈：按下轻微缩小（Apple Music 手感）
struct PlayerPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.90 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct PlayerView: View {
    /// 歌词显示总开关：暂时关闭（Metal 歌词舞台导致播放页弹出卡顿，先移除歌词显示）
    static let lyricsDisplayEnabled = false

    var namespace: Namespace.ID? = nil
    @Binding var isPresented: Bool
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @EnvironmentObject private var playlists: PlaylistStore
    /// 下拉关闭的手势位移（@State：松手后保持位移，避免回弹到全屏再淡出造成闪烁）
    @State private var dragOffset: CGFloat = 0
    @State private var showQueue = false
    @State private var trackForPlaylist: MusicTrack?
    @State private var showLyrics = false

    /// 歌词层是否真正显示：播放列表打开时让位
    /// 当前处于歌词模式（与待播清单开关无关）：决定深色外观与背景压暗
    private var lyricsMode: Bool {
        Self.lyricsDisplayEnabled && (isPresented || isClosing) && showLyrics && revealLyrics
    }

    private var lyricsLayerVisible: Bool {
        // 关闭动画期间（isClosing）保持当前内容不变，避免淡出瞬间闪出封面
        lyricsMode && !showQueue
    }
    /// 正在执行关闭淡出动画：期间冻结页面内容
    @State private var isClosing = false
    /// 播放页正在展开/收起：期间暂停 Metal 渲染，避免过渡动画掉帧
    @State private var isTransitioning = false
    /// 展开动画期间先显示封面，保证与迷你播放器封面的视觉连续
    @State private var revealLyrics = false
    @State private var backgroundImage: UIImage?
    /// 预先算好的模糊背景（40x40 小图放大），比实时 .blur(radius:55) 便宜很多
    @State private var blurredBackground: UIImage?
    @StateObject private var lyrics = LyricsController()
    /// 歌词舞台控制器：由播放页常驻持有，切换歌词/封面/待播清单时不销毁重建
    @State private var lyricController = MetalLyricStageController()
    /// 已加载封面/歌词的歌曲 id：重复打开播放页时不重置，避免闪白
    @State private var loadedTrackID = ""
    @Environment(\.colorScheme) private var colorScheme

    private var hasLyrics: Bool { lyrics.status == .loaded }

    /// 播放页显示的歌曲：正在播放优先，其次上次播放（占位状态）
    private var displayTrack: MusicTrack? {
        player.current ?? player.lastPlayed
    }

    var body: some View {
        ZStack {
            // 歌词层铺满整屏，位于控件下方；播放页打开期间常驻挂载，仅切换可见性（避免重建 Metal 舞台）
            if Self.lyricsDisplayEnabled, displayTrack != nil {
                MetalLyricsView(
                    controller: lyricController,
                    lyrics: lyrics,
                    player: player,
                    track: displayTrack,
                    coverImage: backgroundImage,
                    isActive: lyricsLayerVisible,
                    pauseRendering: isTransitioning
                )
                .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.primary.opacity(0.3))
                    .frame(width: 36, height: 5)
                    .padding(.top, 8)

                header
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                Spacer(minLength: 12)

                Group {
                    if showQueue, isPresented {
                        queueSection
                            .frame(height: Self.middleAreaHeight)
                            .padding(.horizontal, 16)
                    } else {
                        contentArea
                            .frame(height: Self.middleAreaHeight)
                            .padding(.horizontal, 16)
                    }
                }

                Spacer(minLength: 16)

                progressBlock
                    .padding(.horizontal, 16)

                controls
                    .padding(.top, 12)

                volumeBlock
                    .padding(.horizontal, 16)
                    .padding(.top, 16)

                bottomBar
                    .padding(.top, 12)

            Spacer(minLength: 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.colorScheme, lyricsMode ? .dark : colorScheme)
        }
        .background(background)
        .offset(y: max(0, dragOffset))
        .gesture(
            DragGesture()
                .onChanged { value in
                    guard isPresented else { return }
                    dragOffset = max(0, value.translation.height)
                }
                .onEnded { value in
                    let shouldClose = value.translation.height > 120
                        || value.predictedEndTranslation.height > 280
                    if shouldClose {
                        // 保持当前下拉位移，由外层收起动画继续向下滑出并淡出
                        isPresented = false
                    } else {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            dragOffset = 0
                        }
                    }
                }
        )
        .overlay {
            // 全局规则：tips / 确认框统一显示在屏幕居中偏上
            TipOverlay()
        }
        .overlay(alignment: .top) {
            if let message = coordinator.transientMessage {
                PlaybackToastBanner(message: message)
                    .padding(.top, 46)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: coordinator.transientMessage)
        .statusBarHidden(false)
        .onChange(of: isPresented) { _, presented in
            if presented {
                isClosing = false
                dragOffset = 0
                // 歌词已加载：立即显示歌词，不再先闪封面
                revealLyrics = showLyrics
                isTransitioning = true
                Task {
                    try? await Task.sleep(nanoseconds: 360_000_000)
                    isTransitioning = false
                }
            } else {
                // 淡出期间冻结内容（保持歌词/封面不变），淡出结束后再复位
                isClosing = true
                isTransitioning = true
                Task {
                    try? await Task.sleep(nanoseconds: 520_000_000)
                    guard !isPresented else { return }
                    isClosing = false
                    revealLyrics = false
                    dragOffset = 0
                    isTransitioning = false
                }
            }
        }
        .task(id: displayTrack?.id) {
            // 预热 Metal 歌词舞台（MTKView + 渲染管线），打开播放页时不再现创建
            guard Self.lyricsDisplayEnabled, displayTrack != nil else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            _ = lyricController.makeOrReuseMTKView()
        }
        .task(id: displayTrack?.id) {
            guard let track = displayTrack else {
                loadedTrackID = ""
                backgroundImage = nil
                blurredBackground = nil
                showLyrics = false
                lyrics.clear()
                return
            }
            // 同一首歌重复打开播放页：沿用已加载的封面与歌词，避免闪白
            guard loadedTrackID != track.id else { return }
            // 预加载：切歌后稍等片刻（让播放先起来），提前把封面 / 模糊背景 / 歌词准备好，
            // 这样用户点开播放页时不再现下载封面、现解析歌词
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard displayTrack?.id == track.id else { return }
            loadedTrackID = track.id
            backgroundImage = nil
            showLyrics = false
            backgroundImage = await CoverService.shared.image(for: track)
            guard displayTrack?.id == track.id else { return }
            blurredBackground = await Self.makeBlurredBackground(from: backgroundImage)
            guard Self.lyricsDisplayEnabled else { return }
            await lyrics.load(track: track, source: sources)
            guard displayTrack?.id == track.id else { return }
            // 默认：有歌词显示歌词，没有歌词显示封面
            showLyrics = (lyrics.status == .loaded)
            if showLyrics, isPresented { revealLyrics = true }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_OPEN_QUEUE"] == "1" {
                showQueue = true
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_OPEN_LYRICS"] == "1", hasLyrics {
                showLyrics = true
            }
            #endif
        }
        .sheet(item: $trackForPlaylist) { track in
            AddToPlaylistView(track: track)
                .environmentObject(playlists)
        }
        .onChange(of: downloads.errorMessage) { _, value in
            if let value, !value.isEmpty {
                TipCenter.shared.error(value)
                downloads.dismissError()
            }
        }
    }

    /// 把封面缩到很小再模糊，结果作为静态背景图，避免每帧做高斯模糊
    private static func makeBlurredBackground(from image: UIImage?) async -> UIImage? {
        guard let image else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> UIImage? in
            let side: CGFloat = 40
            let format = UIGraphicsImageRendererFormat.default()
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
            let small = renderer.image { context in
                UIColor.black.setFill()
                context.fill(CGRect(x: 0, y: 0, width: side, height: side))
                image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
            }
            guard let ciImage = CIImage(image: small) else { return nil }
            // clampedToExtent 防止高斯模糊在边缘产生透明渐变
            let blurred = ciImage.clampedToExtent()
                .applyingGaussianBlur(sigma: 9)
                .cropped(to: ciImage.extent)
            let context = CIContext(options: [.useSoftwareRenderer: false])
            guard let cgImage = context.createCGImage(blurred, from: blurred.extent) else { return nil }
            return UIImage(cgImage: cgImage)
        }.value
    }

    // MARK: - 背景

    /// 深色模式用黑色压暗，浅色模式用白色提亮，保证文字在两种外观下都可读
    private var scrim: Color {
        colorScheme == .dark ? .black : .white
    }

    private var background: some View {
        ZStack {
            if let image = blurredBackground {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
            } else {
                LinearGradient(
                    colors: [AM.accent.opacity(0.55), Color.black],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            // 歌词模式下压暗背景，保证白色歌词可读（和 Apple Music 一致）
            // 用 lyricsMode 而非 lyricsLayerVisible：打开/收起待播清单时压暗程度不变，避免闪一下
            Color.black
                .opacity(lyricsMode ? (colorScheme == .dark ? 0.28 : 0.52) : 0)

            LinearGradient(
                stops: [
                    .init(color: scrim.opacity(colorScheme == .dark ? 0.28 : 0.42), location: 0),
                    .init(color: scrim.opacity(colorScheme == .dark ? 0.18 : 0.30), location: 0.45),
                    .init(color: scrim.opacity(colorScheme == .dark ? 0.55 : 0.62), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.45), value: player.current?.id)
    }

    // MARK: - 顶部：小封面 + 标题 + 收藏 + 更多

    private var header: some View {
        HStack(spacing: 12) {
            TrackCover(track: player.current ?? player.lastPlayed ?? placeholderTrack, size: 56, cornerRadius: 6)

            VStack(alignment: .leading, spacing: 2) {
                Text((player.current ?? player.lastPlayed)?.name ?? "未在播放")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text((player.current ?? player.lastPlayed)?.singer ?? "")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                trackForPlaylist = player.current
            } label: {
                Image(systemName: "star")
                    .font(.system(size: 19))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(player.current == nil)

            Menu {
                Button {
                    if let track = player.current {
                        Task { await downloads.enqueue(track: track, source: sources) }
                    }
                } label: {
                    Label(
                        (player.current.map { downloads.isDownloaded($0) } ?? false) ? "已下载" : "下载",
                        systemImage: "arrow.down.circle"
                    )
                }
                .disabled(player.current == nil || (player.current.map { downloads.isDownloaded($0) } ?? true))

                Button {
                    trackForPlaylist = player.current
                } label: {
                    Label("添加到歌单", systemImage: "text.badge.plus")
                }

                if let track = player.current, let url = downloads.shareURL(for: track) {
                    ShareLink(item: url) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }

                Section {
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 待播清单（内嵌在播放页中间区域）

    private var queueSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                modePill(
                    systemImage: "shuffle",
                    isOn: coordinator.isShuffle,
                    title: "随机播放"
                ) {
                    coordinator.toggleShuffle()
                }
                modePill(
                    systemImage: coordinator.repeatMode.systemImage,
                    isOn: coordinator.repeatMode != .off,
                    title: coordinator.repeatMode.title
                ) {
                    coordinator.cycleRepeatMode()
                }
                Spacer()
            }
            .padding(.bottom, 12)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text(coordinator.isShuffle ? "随机播放队列" : "待播清单")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.primary)
                    if coordinator.repeatMode != .off {
                        Text(coordinator.repeatMode == .one ? "单曲循环中" : "列表循环中")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 8)

                    ForEach(coordinator.queue.indices, id: \.self) { index in
                        queueRow(index)
                    }
                }
                .padding(.bottom, 8)
            }
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.92),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }

    private func modePill(systemImage: String, isOn: Bool, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isOn ? Color(uiColor: .systemBackground) : Color.primary.opacity(0.85))
                .frame(width: 62, height: 38)
                .background(
                    Capsule().fill(isOn ? Color.primary : Color.primary.opacity(0.1))
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func queueRow(_ index: Int) -> some View {
        let track = coordinator.queue[index]
        return HStack(spacing: 12) {
            TrackCover(track: track, size: 44, cornerRadius: 4)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(index == coordinator.currentIndex ? AM.accent : Color.primary)
                    .lineLimit(1)
                Text(track.singer)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if index == coordinator.currentIndex {
                NowPlayingBars(isPlaying: player.isPlaying)
            } else {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            Task { await coordinator.playAt(index) }
        }
    }

    // MARK: - 封面 / 歌词

    /// 歌词 / 封面 / 待播清单三种状态共用同一高度，切换时下方进度条不位移
    static let middleAreaHeight: CGFloat = 420

    private var contentArea: some View {
        Group {
            if lyricsLayerVisible {
                // 歌词舞台已移到整屏层，这里留空保持布局高度
                Color.clear
            } else {
                Group {
                    if let namespace {
                        TrackCover(
                            track: player.current ?? player.lastPlayed ?? placeholderTrack,
                            size: 300,
                            cornerRadius: AM.largeCoverCorner
                        )
                    } else {
                        TrackCover(
                            track: player.current ?? player.lastPlayed ?? placeholderTrack,
                            size: 300,
                            cornerRadius: AM.largeCoverCorner
                        )
                    }
                }
                .shadow(color: .black.opacity(0.35), radius: 16, y: 10)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            guard hasLyrics else { return }
            // 直接切换，不做透明度动画：Metal 歌词层常驻，动画 opacity 会每帧重合成
            showLyrics.toggle()
        }
    }

    // MARK: - 进度 / 控制 / 音量 / 底部

    private var progressBlock: some View {
        PlayerProgressBlock(progress: player.progressModel, player: player)
    }

    private var controls: some View {
        HStack(spacing: 58) {
            Button {
                Task { await coordinator.previous() }
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.primary)
                    .frame(width: 56, height: 56)
                    .contentShape(Rectangle())
            }
            Button {
                if player.current != nil {
                    player.toggle()
                } else if let last = player.lastPlayed {
                    Task { await coordinator.play(track: last, queue: [last]) }
                }
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.primary)
                    .frame(width: 74, height: 74)
                    .contentShape(Rectangle())
            }
            Button {
                Task { await coordinator.next() }
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.primary)
                    .frame(width: 56, height: 56)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(PlayerPressStyle())
    }

    private var volumeBlock: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            VolumeSlider()
                .frame(maxWidth: .infinity)
                .frame(height: 24)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            bottomButton(systemImage: "text.quote", enabled: Self.lyricsDisplayEnabled && hasLyrics, highlighted: showLyrics && !showQueue) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if showQueue {
                        showQueue = false
                        showLyrics = true
                    } else {
                        showLyrics.toggle()
                    }
                }
            }
            AirPlayRouteButton()
                .frame(maxWidth: .infinity)
                .frame(height: 40)
            bottomButton(
                systemImage: "list.bullet",
                enabled: true,
                highlighted: showQueue,
                badge: coordinator.repeatMode == .one ? "1" : nil
            ) {
                showQueue.toggle()
            }
        }
        .padding(.horizontal, 40)
    }

    private func bottomButton(
        systemImage: String,
        enabled: Bool,
        highlighted: Bool,
        badge: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(iconColor(enabled: enabled, highlighted: highlighted))
                .frame(width: 40, height: 40)
                .background {
                    if highlighted && enabled {
                        Circle().fill(Color.primary)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let badge {
                        Text(badge)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.primary)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(.ultraThinMaterial))
                            .offset(x: 4, y: 2)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlayerPressStyle())
        .disabled(!enabled)
    }

    private func iconColor(enabled: Bool, highlighted: Bool) -> Color {
        guard enabled else { return Color.primary.opacity(0.25) }
        return highlighted ? Color(uiColor: .systemBackground) : Color.primary.opacity(0.8)
    }

    private func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

}

/// 播放进度区：只观察高频进度模型，避免进度刷新带动整个播放页重绘
private struct PlayerProgressBlock: View {
    @ObservedObject var progress: PlayerProgress
    @ObservedObject var player: PlayerEngine

    var body: some View {
        VStack(spacing: 4) {
            Slider(value: Binding(
                get: { progress.fraction },
                set: { player.seek(to: $0) }
            ), in: 0...1)
            .tint(.primary)
            .disabled(player.duration <= 0)

            // 左侧已播时间 / 中间音质与来源徽章 / 右侧剩余时间，同一行对齐
            ZStack {
                HStack {
                    Text(Self.timeString(progress.fraction * player.duration))
                    Spacer()
                    Text(Self.remainingString(progress: progress.fraction, duration: player.duration))
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)

                qualityBadge
            }
            .frame(height: 24)
        }
    }

    @ViewBuilder
    private var qualityBadge: some View {
        if let track = player.current ?? player.lastPlayed {
            let quality = player.currentQuality ?? track.qualityOptions.last ?? .k128
            HStack(spacing: 5) {
                Image(systemName: Self.qualitySymbol(quality))
                    .font(.system(size: 11, weight: .semibold))
                Text(Self.qualityLabel(quality))
                    .font(.system(size: 12, weight: .semibold))
                Text("·")
                    .font(.system(size: 12, weight: .semibold))
                    .opacity(0.6)
                Text(track.platform.title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.primary.opacity(0.72))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(Self.qualityLabel(quality)) \(track.platform.title)")
        }
    }

    private static func qualityLabel(_ quality: AudioQuality) -> String {
        switch quality {
        case .flac24bit: return "Hi-Res 无损"
        case .flac: return "无损"
        case .k320: return "高品质"
        case .k128: return "标准"
        }
    }

    private static func qualitySymbol(_ quality: AudioQuality) -> String {
        switch quality {
        case .flac24bit, .flac: return "waveform"
        case .k320, .k128: return "music.note"
        }
    }

    private static func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static func remainingString(progress: Double, duration: Double) -> String {
        let remaining = duration - progress * duration
        guard remaining.isFinite, duration > 0 else { return "-00:00" }
        let total = Int(max(0, remaining.rounded()))
        return String(format: "-%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - 系统音量 / AirPlay

@MainActor
final class VolumeController: ObservableObject {
    static let shared = VolumeController()

    @Published private(set) var volume: Float = 0.5
    private let volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 20, height: 20))
    private var observer: NSKeyValueObservation?

    private init() {
        let session = AVAudioSession.sharedInstance()
        volume = session.outputVolume
        observer = session.observe(\.outputVolume) { [weak self] session, _ in
            Task { @MainActor in
                self?.volume = session.outputVolume
            }
        }
    }

    /// 通过系统 MPVolumeView 的内部 slider 调整系统音量
    func set(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        volume = clamped
        guard let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider.value = clamped
    }
}

/// Apple Music 风格的细音量条（读写系统音量）
struct VolumeSlider: View {
    @ObservedObject private var controller = VolumeController.shared

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let knobSize: CGFloat = 12
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.25))
                    .frame(height: 5)
                Capsule()
                    .fill(Color.primary.opacity(0.85))
                    .frame(width: width * CGFloat(controller.volume), height: 5)
                Circle()
                    .fill(Color.primary)
                    .frame(width: knobSize, height: knobSize)
                    .offset(x: min(max(width * CGFloat(controller.volume) - knobSize / 2, 0), width - knobSize))
            }
            .frame(height: 24)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let progress = min(max(value.location.x / width, 0), 1)
                        controller.set(Float(progress))
                    }
            )
            .background(VolumeViewHost(view: VolumeController.shared))
        }
        .frame(height: 24)
    }
}

/// 把 MPVolumeView 放进视图层级，保证内部 slider 能真正控制系统音量
private struct VolumeViewHost: UIViewRepresentable {
    let view: VolumeController

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        container.isUserInteractionEnabled = false
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct AirPlayRouteButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .white
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private extension PlayerView {
    var placeholderTrack: MusicTrack {
        MusicTrack(
            platform: .kw,
            songmid: "placeholder",
            name: "",
            singer: "",
            albumName: "",
            albumId: "",
            interval: "00:00",
            imageURL: nil,
            payload: [:]
        )
    }
}

/// 封面内存缓存：让同一张封面在迷你播放器与播放页之间瞬时复用，保证转场时封面连续
@MainActor
final class CoverImageStore {
    static let shared = CoverImageStore()
    private let cache = NSCache<NSURL, UIImage>()

    private init() {
        cache.countLimit = 200
    }

    func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: UIImage, for url: URL) {
        cache.setObject(image, forKey: url as NSURL)
    }

    private var localCache: [String: UIImage] = [:]

    func localImage(at path: String) -> UIImage? {
        if let cached = localCache[path] { return cached }
        guard let image = UIImage(contentsOfFile: path) else { return nil }
        localCache[path] = image
        return image
    }

    func load(_ url: URL) async -> UIImage? {
        if let cached = cached(url) { return cached }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        // 部分平台的封面需要 Referer / UA 才允许访问
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.kuwo.cn/", forHTTPHeaderField: "Referer")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let image = UIImage(data: data) else {
            DebugLog.write("[COVER] load failed \(url.host ?? "-")\(url.path)")
            return nil
        }
        store(image, for: url)
        return image
    }
}

struct TrackCover: View {
    let track: MusicTrack
    let size: CGFloat
    var cornerRadius: CGFloat = 10

    @State private var fetchedURL: URL?
    @State private var loadedImage: UIImage?

    private var displayURL: URL? {
        track.imageURL ?? fetchedURL
    }

    var body: some View {
        Group {
            if let local = track.localCoverURL,
               let image = CoverImageStore.shared.localImage(at: local.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if let image = resolvedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: track.id) {
            // 切歌时先清空上一首的封面状态，否则会一直显示上一张图
            loadedImage = nil
            fetchedURL = nil

            if let url = displayURL {
                if let cached = CoverImageStore.shared.cached(url) {
                    loadedImage = cached
                    return
                }
                if let image = await CoverImageStore.shared.load(url) {
                    loadedImage = image
                }
                return
            }
            guard track.localCoverURL == nil, track.platform == .kw else { return }
            if let url = await CoverService.shared.coverURL(for: track) {
                fetchedURL = url
                if let image = await CoverImageStore.shared.load(url) {
                    loadedImage = image
                }
            }
        }
    }

    /// 优先使用内存缓存，命中时同步出图（转场时封面不会闪白）
    private var resolvedImage: UIImage? {
        if let loadedImage { return loadedImage }
        guard let url = displayURL else { return nil }
        return CoverImageStore.shared.cached(url)
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.45), Color.secondary.opacity(0.12)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "music.note")
                .font(.system(size: max(16, size * 0.28), weight: .light))
                .foregroundStyle(Color.primary.opacity(0.9))
        }
    }
}

struct LyricsPanel: View {
    @ObservedObject var lyrics: LyricsController
    let track: MusicTrack?
    let progressSeconds: Double
    let onSeek: (Double) -> Void

    @EnvironmentObject private var sources: SourceManager
    @AppStorage("lx.showLyricTranslation") private var showTranslation = true
    @State private var isUserScrolling = false

    var body: some View {
        ZStack {
            switch lyrics.status {
            case .idle, .loading:
                VStack(spacing: 10) {
                    ProgressView().tint(.primary)
                    Text("正在加载歌词")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            case .unavailable(let message):
                VStack(spacing: 8) {
                    Image(systemName: "text.quote")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    Text(message)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    Text("轻点右上角图片按钮返回封面")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
            case .loaded:
                lyricsScroll
            }
        }
        .task(id: track?.id) {
            guard let track else { return }
            await lyrics.load(track: track, source: sources)
        }
        .onAppear { lyrics.update(progress: progressSeconds) }
        .onChange(of: progressSeconds) { _, value in
            lyrics.update(progress: value)
        }
    }

    private var lyricsScroll: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 16) {
                    Color.clear.frame(height: 56)
                    ForEach(Array(lyrics.lines.enumerated()), id: \.offset) { index, line in
                        lineView(line, isActive: index == lyrics.currentIndex)
                            .id(index)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onSeek(line.time)
                            }
                    }
                    Color.clear.frame(height: 72)
                }
                .padding(.horizontal, 4)
            }

            .onChange(of: lyrics.currentIndex) { _, index in
                guard index >= 0, !isUserScrolling else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
            .simultaneousGesture(
                DragGesture().onChanged { _ in
                    isUserScrolling = true
                }.onEnded { _ in
                    // 用户停止滚动 2 秒后恢复自动跟随
                    Task {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        isUserScrolling = false
                    }
                }
            )
        }
    }

    private func lineView(_ line: LyricLine, isActive: Bool) -> some View {
        VStack(alignment: .center, spacing: 3) {
            Text(line.text.isEmpty ? "♪" : line.text)
                .font(.system(size: isActive ? 22 : 17, weight: isActive ? .bold : .medium))
                .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.42))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
                .animation(.easeInOut(duration: 0.2), value: isActive)
            if showTranslation, let translation = line.translation, !translation.isEmpty {
                Text(translation)
                    .font(.system(size: isActive ? 15 : 13))
                    .foregroundStyle(isActive ? Color.primary.opacity(0.72) : Color.primary.opacity(0.32))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
}

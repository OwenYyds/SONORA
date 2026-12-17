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

/// 播放控制按钮：按下时缩放 + 圆形按压底色 + 弹性回弹，和 Apple Music 的播控手感一致。
private struct PlayerTransportButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .background {
                Circle()
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0))
                    .scaleEffect(configuration.isPressed ? 1 : 0.82)
            }
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

private struct PlayerTransportButton: View {
    let systemImage: String
    let buttonSize: CGFloat
    let iconSize: CGFloat
    var iconWeight: Font.Weight = .semibold
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundStyle(.primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: buttonSize, height: buttonSize)
                .contentShape(Circle())
        }
        .buttonStyle(PlayerTransportButtonStyle())
    }
}

struct PlayerView: View {
    var namespace: Namespace.ID? = nil
    @Binding var isPresented: Bool
    var topSafeAreaInset: CGFloat = 0
    var bottomSafeAreaInset: CGFloat = 0
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @EnvironmentObject private var playlists: PlaylistStore
    @EnvironmentObject private var favorites: FavoriteStore
    /// 下拉关闭的手势位移（@State：松手后保持位移，避免回弹到全屏再淡出造成闪烁）
    @State private var dragOffset: CGFloat = 0
    @State private var showQueue = false
    @State private var trackForPlaylist: MusicTrack?
    @State private var backgroundImage: UIImage?
    /// 预先算好的模糊背景（40x40 小图放大），比实时 .blur(radius:55) 便宜很多
    @State private var blurredBackground: UIImage?
    /// 已加载封面的歌曲 id：重复打开播放页时不重置，避免闪白
    @State private var loadedTrackID = ""
    /// 歌词加载与文档状态（高频播放时间不经过这里）
    @StateObject private var lyrics = LyricsController()
    @State private var showLyrics = false
    @AppStorage("lx.lyricsTranslation") private var showLyricTranslation = false
    /// 播放页展开/收起期间用静态快照，实时歌词层等转场结束后再启用
    @State private var isPageTransitioning = false
    @State private var liveLyricsVisible = false
    /// 全屏歌词：暂时隐藏播放控件，只保留顶部歌曲信息栏和歌词；按住歌词上下滑动切换
    @State private var isLyricsFullscreen = false
    /// 全屏切换动画期间暂停歌词/背景的高频刷新，避免 120Hz 设备上抢帧
    @State private var isLyricsTransitioning = false
    @State private var fullscreenTransitionToken = UUID()
    /// 播放页展开/收起转场代次：快速开关时丢弃过期延迟任务
    @State private var pageTransitionToken = UUID()
    /// 实测顶部 / 底部区域高度，用于把剩余高度弹性分配给歌词区
    @State private var headerHeight: CGFloat = 80
    @State private var bottomChromeHeight: CGFloat = 280
    @Environment(\.colorScheme) private var colorScheme

    /// 播放页显示的歌曲：正在播放优先，其次上次播放（占位状态）
    private var displayTrack: MusicTrack? {
        player.current ?? player.lastPlayed
    }

    /// 待播清单在展开/收起动画期间也要保持挂载，避免页面先露出歌词/封面。
    private var isQueueVisible: Bool {
        showQueue && (isPresented || isPageTransitioning) && !isLyricsFullscreen
    }

    var body: some View {
        GeometryReader { proxy in
            // 歌词/封面区与两段间距都按可用高度弹性计算，并限制在最小 / 最大值之间，
            // 避免大屏上固定高度 + 无限 Spacer 把歌词和控件越拉越远。
            let metrics = layoutMetrics(totalHeight: proxy.size.height)
            ZStack {
                VStack(spacing: 0) {
                    if !isLyricsFullscreen {
                        Capsule()
                            .fill(Color.primary.opacity(0.3))
                            .frame(width: 36, height: 5)
                            .padding(.top, 8)
                            .transition(.opacity)
                    }

                    // 全屏歌词保留 Apple Music 顶部歌曲信息栏，只隐藏播放控制区。
                    header
                        .padding(.horizontal, 16)
                        .padding(.top, isLyricsFullscreen ? 8 : 12)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }

                    if isLyricsFullscreen {
                        Spacer(minLength: 8)
                    } else {
                        Color.clear.frame(height: metrics.topGap)
                    }

                    // 歌词/封面与待播清单共用同一容器：切换时只隐藏内容，不销毁重建歌词层，
                    // 避免从待播清单切回歌词时重新布局、跳行或闪烁。
                    ZStack {
                        contentArea
                            .opacity(isQueueVisible ? 0 : 1)
                            .allowsHitTesting(!isQueueVisible || isLyricsFullscreen)
                        if isQueueVisible {
                            // 待播清单和播放页是同一个视图层级：展开/收起时整页一起位移，
                            // 不再单独淡入，避免出现“列表先出现、页面后展开”的割裂感。
                            queueSection
                        }
                    }
                    .frame(height: isLyricsFullscreen ? nil : metrics.middleHeight)
                    .frame(maxHeight: isLyricsFullscreen ? .infinity : nil)
                    .padding(.horizontal, isLyricsFullscreen ? 0 : 16)

                    if !isLyricsFullscreen {
                        Color.clear.frame(height: metrics.bottomGap)
                        // 只做位移，不做整块底部控件的透明度动画，避免包含 UIKit 控件的层级离屏合成。
                        bottomChrome
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomChromeHeight = $0 }
                            .transition(.move(edge: .bottom))
                    }
                }
                .padding(.top, topSafeAreaInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        // 全局提示统一由根 ContentView 的 TipOverlay 渲染（位于播放页 overlay 之上）：
        // 播放页内再挂一层会导致同一条提示同时渲染两次。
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
            let token = UUID()
            pageTransitionToken = token
            if presented {
                dragOffset = 0
                isLyricsFullscreen = false
                isLyricsTransitioning = false
                isPageTransitioning = true
                liveLyricsVisible = false
                Task {
                    try? await Task.sleep(nanoseconds: 360_000_000)
                    guard pageTransitionToken == token, isPresented else { return }
                    isPageTransitioning = false
                    liveLyricsVisible = lyrics.hasLyrics
                }
            } else {
                liveLyricsVisible = false
                isLyricsFullscreen = false
                isLyricsTransitioning = false
                isPageTransitioning = true
                // 收起动画结束后复位下拉位移
                Task {
                    try? await Task.sleep(nanoseconds: 520_000_000)
                    guard pageTransitionToken == token, !isPresented else { return }
                    dragOffset = 0
                    isPageTransitioning = false
                }
            }
        }
        .task(id: displayTrack?.id) {
            guard let track = displayTrack else {
                loadedTrackID = ""
                backgroundImage = nil
                blurredBackground = nil
                showLyrics = false
                liveLyricsVisible = false
                lyrics.clear()
                return
            }
            // 同一首歌重复打开播放页：沿用已加载的封面与歌词，避免闪白
            guard loadedTrackID != track.id else { return }
            // 切歌后立即清掉上一首的歌词与已加载标记，避免标题已变但旧歌词仍显示，
            // 也避免快速切回同一首歌时因 loadedTrackID 命中而跳过加载。
            lyrics.clear()
            showLyrics = false
            liveLyricsVisible = false
            backgroundImage = nil
            blurredBackground = nil
            loadedTrackID = ""
            // 预加载：切歌后稍等片刻（让播放先起来），提前把封面 / 模糊背景 / 歌词准备好，
            // 这样用户点开播放页时不再现下载封面、现解析歌词
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, displayTrack?.id == track.id else { return }
            let image = await CoverService.shared.image(for: track)
            guard !Task.isCancelled, displayTrack?.id == track.id else { return }
            backgroundImage = image
            let blurred = await Self.makeBlurredBackground(from: image)
            guard !Task.isCancelled, displayTrack?.id == track.id else { return }
            blurredBackground = blurred

            // 歌词在后台加载/解析，不阻塞播放与播放页转场
            await lyrics.load(track: track, source: sources)
            guard !Task.isCancelled, displayTrack?.id == track.id else { return }
            // 全部加载完成后再标记已加载，避免中途取消后回到该曲目时被误判为已加载
            loadedTrackID = track.id
            showLyrics = lyrics.hasLyrics
            if isPresented, !isPageTransitioning, lyrics.hasLyrics {
                liveLyricsVisible = true
            }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_OPEN_QUEUE"] == "1" {
                showQueue = true
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_OPEN_LYRICS"] == "1", lyrics.hasLyrics {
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
    }

    // MARK: - 弹性布局

    private struct LayoutMetrics {
        let middleHeight: CGFloat
        let topGap: CGFloat
        let bottomGap: CGFloat
    }

    /// 把可用高度分配给「歌词/封面区」和两段间距：
    /// 中间区域弹性占比并限制在 [240, 560]，顶部间距 [8, 28]，底部（歌词↔控件）间距 [12, 32]。
    private func layoutMetrics(totalHeight: CGFloat) -> LayoutMetrics {
        // 顶部把手：5pt 胶囊 + 8pt 上间距
        let handleHeight: CGFloat = 13
        let usable = max(0, totalHeight - topSafeAreaInset - handleHeight - headerHeight - bottomChromeHeight)
        var middle = min(max(usable * 0.62, 240), 560)
        var remaining = max(0, usable - middle)
        var topGap = min(max(remaining * 0.4, 8), 28)
        var bottomGap = min(max(remaining - topGap, 12), 32)
        remaining = max(0, usable - middle - topGap - bottomGap)
        if remaining > 0 {
            // 仍有空间时优先扩大歌词/封面区（不超过上限）
            let extra = min(remaining, 560 - middle)
            middle += extra
            remaining -= extra
        }
        if remaining > 0 {
            // 超过中间区域上限后，再把余量分给间距（仍不超过各自上限）
            let extraTop = min(remaining, 28 - topGap)
            topGap += extraTop
            remaining -= extraTop
            let extraBottom = min(remaining, 32 - bottomGap)
            bottomGap += extraBottom
        }
        return LayoutMetrics(middleHeight: middle, topGap: topGap, bottomGap: bottomGap)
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
            // 兜底层必须不透明：封面缺失或加载失败时，避免播放页透出底层 Tab 内容。
            Color(uiColor: .systemBackground)
            ReactiveBackgroundView(
                image: blurredBackground,
                isActive: isPresented && !isPageTransitioning && !isLyricsTransitioning,
                energyProvider: { player.audioEnergy }
            )
            LinearGradient(
                stops: [
                    .init(color: scrim.opacity(colorScheme == .dark ? 0.22 : 0.30), location: 0),
                    .init(color: scrim.opacity(colorScheme == .dark ? 0.14 : 0.20), location: 0.45),
                    .init(color: scrim.opacity(colorScheme == .dark ? 0.50 : 0.55), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
    }

    private var currentIsFavorite: Bool {
        player.current.map { favorites.isFavorite($0) } ?? false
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
                guard let track = player.current else { return }
                withAnimation(.easeInOut(duration: 0.18)) {
                    favorites.toggle(track)
                }
            } label: {
                Image(systemName: currentIsFavorite ? "star.fill" : "star")
                    .font(.system(size: 19))
                    .foregroundStyle(currentIsFavorite ? Color.red : Color.primary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(player.current == nil)
            .accessibilityLabel(currentIsFavorite ? "取消收藏" : "收藏歌曲")

            Menu {
                Button {
                    if let track = player.current {
                        Task { await downloads.enqueue(track: track, source: sources) }
                    }
                } label: {
                    Label(
                        (player.current.map { downloads.isDownloaded($0) } ?? false) ? "已下载" : "下载",
                        systemImage: (player.current.map { downloads.isDownloaded($0) } ?? false) ? "arrow.down.circle.fill" : "arrow.down.circle"
                    )
                }
                .disabled(player.current == nil || (player.current.map { downloads.isDownloaded($0) } ?? true))

                Button {
                    trackForPlaylist = player.current
                } label: {
                    Label("添加到歌单", systemImage: "text.badge.plus")
                }

                if let track = player.current, downloads.isDownloaded(track) {
                    ShareSongButton(track: track)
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

                    ForEach(Array(coordinator.queue.enumerated()), id: \.offset) { index, track in
                        queueRow(index: index, track: track)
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

    private func queueRow(index: Int, track: MusicTrack) -> some View {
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

    private var contentArea: some View {
        Group {
            if showLyrics, let document = lyrics.document, !document.isEmpty {
                // 歌词视图始终使用同一套 CALayer 渲染；页面转场只暂停刷新，不切换到快照，
                // 避免展开过程中出现字体/字号切换。
                GeometryReader { proxy in
                    // 顶部 / 底部渐隐：长度随区域高度弹性变化并限制在最小 / 最大值之间
                    //（顶部 20...64pt，底部 24...72pt，且不超过高度的 25% / 30%），
                    // 避免歌词在区域上下边缘被生硬裁切。
                    let height = max(proxy.size.height, 1)
                    let topFade = min(min(max(height * 0.08, 20), 64), height * 0.25)
                    let bottomFade = min(min(max(height * 0.10, 24), 72), height * 0.30)
                    let topLocation = topFade / height
                    let bottomLocation = max(topLocation, 1 - bottomFade / height)
                    KaraokeLyricsView(
                        document: document,
                        player: player,
                        isActive: liveLyricsVisible && !isPageTransitioning && !isQueueVisible && !isLyricsTransitioning,
                        isFullscreen: isLyricsFullscreen,
                        isTransitioning: isLyricsTransitioning,
                        isPageTransitioning: isPageTransitioning,
                        showsTranslation: showLyricTranslation,
                        onSetFullscreen: { fullscreen in
                            let token = UUID()
                            fullscreenTransitionToken = token
                            isLyricsTransitioning = true
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                                isLyricsFullscreen = fullscreen
                            }
                            Task {
                                try? await Task.sleep(nanoseconds: 500_000_000)
                                guard fullscreenTransitionToken == token else { return }
                                isLyricsTransitioning = false
                            }
                        },
                        onSeek: { seconds in
                            player.seek(toSeconds: seconds)
                        }
                    )
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: topLocation),
                                .init(color: .black, location: bottomLocation),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
            } else {
                TrackCover(
                    track: player.current ?? player.lastPlayed ?? placeholderTrack,
                    size: 300,
                    cornerRadius: AM.largeCoverCorner
                )
                .shadow(color: .black.opacity(0.35), radius: 16, y: 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 底部播放区

    private var bottomChrome: some View {
        VStack(spacing: 0) {
            // 与歌词区的间距由外层 layoutMetrics 的 bottomGap 弹性控制，这里不再放无限 Spacer
            progressBlock
                .padding(.horizontal, 16)

            controls
                .padding(.top, 12)

            volumeBlock
                .padding(.horizontal, 16)
                .padding(.top, 16)

            bottomBar
                .padding(.top, 12)
                // 底栏按钮整体高于屏幕底部：Home Indicator 安全区 + 24pt 呼吸空间（最小 24pt）
                .padding(.bottom, max(24, bottomSafeAreaInset + 24))
        }
    }

    // MARK: - 进度 / 控制 / 音量 / 底部

    private var progressBlock: some View {
        PlayerProgressBlock(progress: player.progressModel, player: player)
    }

    private var controls: some View {
        HStack(spacing: 58) {
            PlayerTransportButton(
                systemImage: "backward.fill",
                buttonSize: 56,
                iconSize: 28
            ) {
                Task { await coordinator.previous() }
            }
            PlayerTransportButton(
                systemImage: player.isPlaying ? "pause.fill" : "play.fill",
                buttonSize: 74,
                iconSize: 44
            ) {
                if player.current != nil {
                    player.toggle()
                } else if player.lastPlayed != nil {
                    // 占位状态：继续上次退出时的歌单
                    Task { await coordinator.resumeLastQueue() }
                }
            }
            PlayerTransportButton(
                systemImage: "forward.fill",
                buttonSize: 56,
                iconSize: 28
            ) {
                Task { await coordinator.next() }
            }
        }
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
            bottomButton(
                systemImage: "text.quote",
                enabled: lyrics.hasLyrics,
                highlighted: showLyrics && !showQueue
            ) {
                // 待播清单打开时，点歌词按钮应直接切回歌词页，而不是只切换 showLyrics。
                if showQueue {
                    showQueue = false
                    showLyrics = true
                } else {
                    showLyrics.toggle()
                }
            }
            bottomButton(
                systemImage: "translate",
                enabled: lyrics.hasLyrics,
                highlighted: showLyricTranslation
            ) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showLyricTranslation.toggle()
                }
            }
            .accessibilityLabel(showLyricTranslation ? "关闭歌词翻译" : "开启歌词翻译")
            .accessibilityValue(showLyricTranslation ? "已开启" : "已关闭")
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
            }
            .foregroundStyle(.primary.opacity(0.72))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Self.qualityLabel(quality))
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
    /// 必须真正加入视图层级，内部 slider 才能控制系统音量
    let volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 20, height: 20))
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
            .background(VolumeViewHost(controller: VolumeController.shared))
        }
        .frame(height: 24)
    }
}

/// 把 MPVolumeView 放进视图层级，保证内部 slider 能真正控制系统音量
private struct VolumeViewHost: UIViewRepresentable {
    let controller: VolumeController

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        container.isUserInteractionEnabled = false
        container.clipsToBounds = true
        let volumeView = controller.volumeView
        volumeView.alpha = 0.01
        volumeView.frame = container.bounds
        volumeView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(volumeView)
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
    private let localCache = NSCache<NSString, UIImage>()
    private var inflight: [URL: Task<UIImage?, Never>] = [:]

    private init() {
        // 同时限制张数和像素总大小，避免长列表浏览后封面常驻内存
        cache.countLimit = 200
        cache.totalCostLimit = 96 * 1024 * 1024
        localCache.countLimit = 200
        localCache.totalCostLimit = 96 * 1024 * 1024
    }

    private func cost(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 1 }
        return max(1, cgImage.bytesPerRow * cgImage.height)
    }

    func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: UIImage, for url: URL) {
        cache.setObject(image, forKey: url as NSURL, cost: cost(of: image))
    }

    /// 本地封面异步读取 + 解码，避免列表滚动时在 body 里同步读盘
    func loadLocal(at path: String) async -> UIImage? {
        let key = path as NSString
        if let cached = localCache.object(forKey: key) { return cached }
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let raw = UIImage(contentsOfFile: path) else { return nil }
            return raw.preparingForDisplay() ?? raw
        }.value
        if let image {
            localCache.setObject(image, forKey: key, cost: cost(of: image))
        }
        return image
    }

    func load(_ url: URL) async -> UIImage? {
        if let cached = cached(url) { return cached }
        // 同一张封面被列表/迷你播放器/播放页同时请求时合并为一次下载
        if let task = inflight[url] { return await task.value }
        let task = Task { [weak self] in
            await self?.fetch(url) ?? nil
        }
        inflight[url] = task
        let image = await task.value
        inflight.removeValue(forKey: url)
        return image
    }

    private func fetch(_ url: URL) async -> UIImage? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        // 部分平台的封面需要 Referer / UA 才允许访问
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.kuwo.cn/", forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let raw = UIImage(data: data) else {
            DebugLog.write("[COVER] load failed \(url.host ?? "-")\(url.path)")
            return nil
        }
        // 后台解码位图，避免首次显示时在主线程解码
        let image = await raw.byPreparingForDisplay() ?? raw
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

    /// 任务 key 同时包含封面地址：同一首歌后补到 imageURL（占位→真实播放、换源补全）时也要重新加载
    private var coverTaskID: String {
        "\(track.id)|\(track.imageURL?.absoluteString ?? "")|\(track.localCoverURL?.path ?? "")"
    }

    var body: some View {
        Group {
            if let image = resolvedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: coverTaskID) {
            // 切歌或封面地址变化时先清空上一首的封面状态，否则会一直显示上一张图
            loadedImage = nil
            fetchedURL = nil

            // 本地下载封面：异步读盘解码，命中内存缓存时瞬时出图
            if let local = track.localCoverURL {
                if let image = await CoverImageStore.shared.loadLocal(at: local.path) {
                    guard !Task.isCancelled else { return }
                    loadedImage = image
                }
                return
            }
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

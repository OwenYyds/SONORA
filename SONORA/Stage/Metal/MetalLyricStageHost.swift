import Foundation
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

// MARK: - 原生零延迟按压高亮手势识别器（不阻塞 Pan 与 Tap，实现 0ms 按下 0.95× 压缩 + 10pt 拖拽取消）

private final class MetalPressHighlightGestureRecognizer: UIGestureRecognizer {
    var onTouchDown: ((CGPoint) -> Void)?
    var onTouchUp: (() -> Void)?
    var onTouchCancel: (() -> Void)?

    private var beganPoint: CGPoint?
    private var reportedDown: Bool = false

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard touches.count == 1, let touch = touches.first, let view else {
            cancelIfNeeded()
            state = .failed
            return
        }
        let pt = touch.location(in: view)
        beganPoint = pt
        reportedDown = true
        onTouchDown?(pt)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard reportedDown, let began = beganPoint, let touch = touches.first, let view else { return }
        let pt = touch.location(in: view)
        if hypot(pt.x - began.x, pt.y - began.y) > 10.0 {
            cancelIfNeeded()
            state = .failed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if reportedDown {
            reportedDown = false
            onTouchUp?()
        }
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        cancelIfNeeded()
        state = .cancelled
    }

    override func reset() {
        super.reset()
        beganPoint = nil
        reportedDown = false
    }

    private func cancelIfNeeded() {
        if reportedDown {
            reportedDown = false
            onTouchCancel?()
        }
    }
}

// MARK: - 原生 Metal 120Hz 歌词舞台控制器与 MTKView 宿主

@MainActor
final class MetalLyricStageController: NSObject, MTKViewDelegate, UIGestureRecognizerDelegate {
    var onReady: (() -> Void)?
    var onSeek: ((Double, String) -> Void)?
    var onPalette: ((String, [String]) -> Void)?
    var onBrowsingChanged: ((Bool) -> Void)?
    var onError: ((String) -> Void)?
    var onCanvasTap: (() -> Void)?
    /// 原版全屏底部热区轻点唤出播控（0x9819cc）：仅唤出播控，不误触该位置歌词跳转
    var onBottomTapRevealControls: (() -> Void)?
    /// 窗口触摸事件通知（对齐 Apple Music `WindowDidReceiveEvent` 0x1005d5950）：播控可见时顺延 4.0s 自动隐藏倒计时
    var onWindowInteraction: (() -> Void)?
    /// 歌词松手滚动速度触发播控显隐（对齐 Apple Music `scrollViewWillEndDragging` 0x997d28）：true=上滑隐藏，false=下滑唤出
    var onScrollControlsVisibilityChanged: ((Bool) -> Void)?

    private var renderer: MetalLyricRenderer?
    private let clock = MetalPlaybackClock()
    private let scroll = MetalCascadeSpringScrollEngine()
    private let tapFeedbackGenerator = UISelectionFeedbackGenerator()

    // 强引用常驻单实例 MTKView，收起播放页后零销毁重建，确保流体配色与字体图集 100% 持久保活
    private var mtkView: MTKView?
    private var currentPalette: MetalExtractedPalette?
    private var currentArtworkImage: UIImage?
    private var showLyricsLayer: Bool = false
    private weak var panGesture: UIPanGestureRecognizer?
    private weak var tapGesture: UITapGestureRecognizer?
    private weak var pressHighlightGesture: MetalPressHighlightGestureRecognizer?

    // 曲目与状态
    private var currentTrackId: String = ""
    /// 当前已加载歌词的曲目 id（供外部判断是否需要重新 loadTrack）
    var loadedTrackID: String { currentTrackId }
    private var currentTrackDuration: Double = 180
    private var currentManualGlowTrackKey: String = ""
    private var lines: [MetalLyricLine] = []
    private var glowChoices: [String: MetalManualGlowResolver.LineChoice] = [:]
    private var manualGlowBackup: [String: [ManualGlowMark]] = [:]
    private var manualGlowGlyphs: [ObjectIdentifier: MetalManualGlowMarkState] = [:]
    private var manualGlowVersion: Int = 0

    private var config: EngineConfigModel = .default
    private var renderProfile: StageRenderProfile = .balanced
    private var showTranslation: Bool = true
    private var topInsetPx: Double = 138
    private var targetBottomInsetPx: Double = 248
    private var displayedBottomInsetPx: Double = 248
    private var bottomInsetVelocity: Double = 0
    private var bottomInsetActivateAtSec: Double = 0
    private var hasInitializedBottomInset: Bool = false
    private var leftInsetPx: Double = 0
    private var rightInsetPx: Double = 0
    private var pausedVisual: Bool = true
    /// 应用前后台 GPU 执行许可标志：在 willResignActive / didEnterBackground 瞬间立即阻断 Metal 提交，避免后台 GPU 拒单花屏
    private var isAppActiveForGPU: Bool = (UIApplication.shared.applicationState != .background)
    private var lifecycleObservers: [NSObjectProtocol] = []

    // 原版全屏与底部唤出热区状态（对齐 SyncedLyricsViewController.isFullScreen / bottomTapAreaHeight / mode）
    private var isControlsHidden: Bool = false
    private var bottomTapAreaHeight: Double = 0
    private var isScrollingDownMode: Bool = false
    private var lastObservedActiveLine: Int = -1

    private var timelineSeq: Int = -1
    private var needsClockAnchor: Bool = true
    private var lastBrowsing: Bool = false
    private var announcedReady: Bool = false

    // 渲染时间与 120Hz 动态节能调度
    private var lastFramePerfSec: Double?
    private var interactiveBoostUntil: Double = 0
    private var pendingTap: (lineIndex: Int, targetSec: Double, expiresAt: Double)?
    private var isTouchingPan: Bool = false
    private var panLastY: CGFloat = 0
    private var inertiaVelocityPtPerSec: Double = 0
    private var suppressScrollUntil: Double = 0
    private var lastScrollMotionPerfSec: Double = -10
    private var scrollIndicatorAlpha: Double = 0
    private var currentViewWidth: Double = 402
    private var currentViewHeight: Double = 874

    // 原版 Apple Music Spring A（mass=1, stiffness=300, damping=40）用于底部歌词边罩 120Hz 顺滑过渡
    private static let bottomInsetSpringStiffness: Double = 300.0
    private static let bottomInsetSpringDamping: Double = 40.0
    private static let bottomInsetHideDelaySec: Double = 0.10

    override init() {
        super.init()
        installAppLifecycleObservers()
    }

    deinit {
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func installAppLifecycleObservers() {
        let nc = NotificationCenter.default
        let willResign = nc.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppBackgrounding()
            }
        }
        let didEnterBg = nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppBackgrounding()
            }
        }
        let willEnterFg = nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppForegrounding()
            }
        }
        let didBecomeActive = nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppForegrounding()
            }
        }
        lifecycleObservers = [willResign, didEnterBg, willEnterFg, didBecomeActive]
    }

    private func handleAppBackgrounding() {
        isAppActiveForGPU = false
        stopInertia()
        mtkView?.isPaused = true
        lastFramePerfSec = nil
    }

    private func handleAppForegrounding() {
        let wasInactive = !isAppActiveForGPU
        isAppActiveForGPU = true
        if wasInactive {
            renderer?.handleForegroundResume()
        }
        lastFramePerfSec = nil
        if !pausedVisual {
            mtkView?.isPaused = false
            wakeInteractive(duration: 1.5)
        }
    }

    // MARK: - MTKView 持久化挂载（单实例保活，切回封面或收起播放页零销毁重载）

    func makeOrReuseMTKView() -> MTKView {
        if let existing = mtkView {
            return existing
        }

        let device = MTLCreateSystemDefaultDevice()
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        view.framebufferOnly = true
        view.isOpaque = false
        view.backgroundColor = .clear
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.enableSetNeedsDisplay = false
        view.isPaused = pausedVisual || !isAppActiveForGPU
        view.preferredFramesPerSecond = targetActiveFps()
        view.contentScaleFactor = targetContentScale()
        view.delegate = self

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.delegate = self
        view.addGestureRecognizer(pan)
        self.panGesture = pan

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        self.tapGesture = tap

        let press = MetalPressHighlightGestureRecognizer()
        press.cancelsTouchesInView = false
        press.delaysTouchesBegan = false
        press.delaysTouchesEnded = false
        press.delegate = self
        press.onTouchDown = { [weak self] pt in
            self?.handlePressDown(at: pt)
        }
        press.onTouchUp = { [weak self] in
            self?.handlePressRelease(immediate: false)
        }
        press.onTouchCancel = { [weak self] in
            self?.handlePressRelease(immediate: true)
        }
        view.addGestureRecognizer(press)
        self.pressHighlightGesture = press

        self.mtkView = view

        if let device {
            do {
                let r = try MetalLyricRenderer(device: device, colorPixelFormat: view.colorPixelFormat)
                r.drawsBackdrop = true
                self.renderer = r
                if let pal = currentPalette {
                    r.setPalette(pal, immediate: true)
                }
                if let img = currentArtworkImage {
                    r.setArtworkImage(img, immediate: true)
                }
                applyLayoutAndResizeIfReady()
                if !lines.isEmpty {
                    r.setLines(lines, config: config, manualGlowGlyphs: manualGlowGlyphs, manualGlowVersion: manualGlowVersion)
                    resetScroll()
                }
                if !announcedReady {
                    announcedReady = true
                    onReady?()
                }
            } catch {
                #if DEBUG
                NSLog("[MetalStage] 初始化失败: %@", error.localizedDescription)
                #endif
                onError?("metal-unavailable")
            }
        } else {
            onError?("metal-unavailable")
        }

        return view
    }

    // MARK: - 渲染档位与 120Hz 调度

    private func targetContentScale() -> CGFloat {
        let traitScale = mtkView?.traitCollection.displayScale ?? 0
        let native: CGFloat = traitScale > 0 ? traitScale : 3.0
        switch renderProfile {
        case .balanced: return min(native, 2.0)
        case .cool: return min(native, 1.5)
        case .ultra: return native
        }
    }

    private func targetActiveFps() -> Int {
        switch renderProfile {
        case .balanced: return 120
        case .cool: return 60
        case .ultra: return 120
        }
    }

    func applyRenderProfile(_ profile: StageRenderProfile) {
        renderProfile = profile
        guard let view = mtkView else { return }
        view.contentScaleFactor = targetContentScale()
        wakeInteractive(duration: 1.5)
        updatePreferredFrameRate(nowPerfSec: CACurrentMediaTime())
    }

    private func wakeInteractive(duration: Double = 1.8) {
        let now = CACurrentMediaTime()
        interactiveBoostUntil = max(interactiveBoostUntil, now + duration)
        if !pausedVisual && isAppActiveForGPU {
            mtkView?.isPaused = false
            mtkView?.preferredFramesPerSecond = 120
        }
    }

    private func updatePreferredFrameRate(nowPerfSec: Double) {
        guard let view = mtkView else { return }
        if pausedVisual || !isAppActiveForGPU {
            if !view.isPaused {
                view.isPaused = true
            }
            return
        }
        if view.isPaused {
            view.isPaused = false
        }

        let isTransitioning = renderer?.isPaletteTransitioning ?? false
        let showingLyrics = showLyricsLayer || (renderer?.isShowingLyricsContent ?? false)

        let desiredFps: Int
        if !showingLyrics {
            // 封面模式仅运行原版真实封面流体背景（跳过全部字形与外光 Pass）：
            // 播放/切歌过渡期间锁 30fps（与背景刷新率 1:1 对齐零空转），暂停时 10fps 轻柔呼吸
            desiredFps = (clock.isPlaying || isTransitioning) ? 30 : 10
        } else {
            let isBottomInsetAnimating = abs(targetBottomInsetPx - displayedBottomInsetPx) > 0.25
                || abs(bottomInsetVelocity) > 0.5
                || nowPerfSec < bottomInsetActivateAtSec

            let interacting = isTouchingPan
                || scroll.isScrubbing
                || abs(inertiaVelocityPtPerSec) > 12
                || scrollIndicatorAlpha > 0.005
                || nowPerfSec < interactiveBoostUntil
                || scroll.hasActiveMotion
                || isBottomInsetAnimating
                || isTransitioning

            if interacting {
                desiredFps = 120
            } else if clock.isPlaying {
                desiredFps = targetActiveFps()
            } else {
                // 暂停且歌词静止时降至 10fps 极省电，触摸/拖动/切歌毫秒级唤回 120Hz
                desiredFps = 10
            }
        }

        if view.preferredFramesPerSecond != desiredFps {
            view.preferredFramesPerSecond = desiredFps
        }
    }

    // MARK: - 外部业务接口（对齐 LyricStageController）

    func loadTrack(
        id: String,
        durationSec: Double,
        coverDataUrl: String?,
        lyricFormat: LyricFormat,
        lyricContent: String,
        translationLrc: String?,
        manualGlowTrackKey: String?,
        albumPalette: AlbumPalette?,
        chineseScriptMode: ChineseScriptMode = .original
    ) {
        let changed = (currentTrackId != id)
        currentTrackId = id
        currentTrackDuration = max(1, durationSec)
        currentManualGlowTrackKey = manualGlowTrackKey ?? id

        if changed {
            stopInertia()
            clock.loadExternal(durationSec: currentTrackDuration, initialPositionSec: 0, isPlaying: false)
            needsClockAnchor = true
            timelineSeq = -1
        }

        var parsed = MetalLyricParser.parseAuto(content: lyricContent, format: lyricFormat)
        parsed = MetalLyricParser.attachTranslationLrc(parsed, translationLrc: translationLrc)
        self.lines = parsed
        // 先基于原词建立手动高光键索引，再就地转换逐字与译文繁简（保留同一 MetalLyricSyllable 实例 ObjectIdentifier，手动高光 100% 不失效）
        self.glowChoices = MetalManualGlowResolver.buildLineChoices(from: parsed)
        if chineseScriptMode != .original {
            MetalLyricParser.applyChineseScript(to: parsed, mode: chineseScriptMode)
        }
        syncManualGlowGlyphs()

        if let albumPalette {
            let pal = MetalExtractedPalette.fromAlbumPalette(albumPalette)
            currentPalette = pal
            renderer?.setPalette(pal, immediate: false)
        }
        if let coverDataUrl, !coverDataUrl.isEmpty, let img = decodeImageFromDataUrl(coverDataUrl) {
            if albumPalette == nil {
                let pal = MetalExtractedPalette.fromAlbumPalette(ArtworkCacheActor.extractPalette(from: img))
                currentPalette = pal
                renderer?.setPalette(pal, immediate: false)
            }
            if currentArtworkImage == nil {
                currentArtworkImage = img
                renderer?.setArtworkImage(img, immediate: false)
            }
        }

        if let r = renderer {
            applyLayoutAndResizeIfReady()
            r.setLines(parsed, config: config, manualGlowGlyphs: manualGlowGlyphs, manualGlowVersion: manualGlowVersion)
            resetScroll()
        }
        wakeInteractive(duration: 2.0)
    }

    func updatePalette(_ palette: AlbumPalette, immediate: Bool = false) {
        let pal = MetalExtractedPalette.fromAlbumPalette(palette)
        currentPalette = pal
        renderer?.setPalette(pal, immediate: immediate)
        wakeInteractive(duration: 1.4)
    }

    func updateArtwork(_ image: UIImage?, immediate: Bool = false) {
        currentArtworkImage = image
        renderer?.setArtworkImage(image, immediate: immediate)
        if !pausedVisual && isAppActiveForGPU {
            updatePreferredFrameRate(nowPerfSec: CACurrentMediaTime())
        }
    }

    func setLyricsLayerVisible(_ visible: Bool) {
        guard showLyricsLayer != visible else { return }
        showLyricsLayer = visible
        if visible {
            wakeInteractive(duration: 0.8)
        } else {
            updatePreferredFrameRate(nowPerfSec: CACurrentMediaTime())
        }
    }

    func setScrubbing(_ scrubbing: Bool) {
        if scrubbing {
            stopInertia()
            pendingTap = nil
        }
        scroll.setScrubbing(scrubbing)
        publishBrowsing()
        wakeInteractive(duration: scrubbing ? 2.4 : 1.5)
    }

    func syncClock(
        trackKey: String,
        positionSec: Double,
        durationSec: Double,
        isPlaying: Bool,
        timelineSeq seq: Int,
        positionCalibrated: Bool = true,
        discontinuity: Bool = false,
        wakeInteractiveFrameRate: Bool = false
    ) {
        guard !currentTrackId.isEmpty,
              trackKey == currentTrackId,
              seq > self.timelineSeq,
              positionSec.isFinite else { return }

        let dur = durationSec > 0 ? durationSec : currentTrackDuration
        let pos = max(0, min(dur, positionSec))
        let isInitialAnchor = needsClockAnchor

        // 原版 1.0 秒点按防回跳守卫（0x97d4f8）：
        // 1) 若是本次点按 seek 自身回传的确认快照（含 discontinuity 握手与完成回执）：只平滑校时，绝不销毁 pendingTap 或重打断正在飞行的点按弹簧
        // 2) 若是非 discontinuity 的滞后旧进度快照：直接忽略防回跳
        // 3) 仅当收到跳往其他位置的全新外部 discontinuity（如拖动进度条/锁屏切段）时，才解除 pendingTap 接管
        if !isInitialAnchor, let tap = pendingTap {
            let now = CACurrentMediaTime()
            if now < tap.expiresAt {
                if abs(pos - tap.targetSec) <= 0.65 {
                    self.timelineSeq = seq
                    if discontinuity {
                        clock.loadExternal(durationSec: dur, initialPositionSec: pos, isPlaying: isPlaying)
                    }
                    clock.syncExternal(
                        positionSec: pos,
                        isPlaying: isPlaying,
                        durationSec: dur,
                        timelineSeq: seq,
                        positionCalibrated: positionCalibrated,
                        trackKey: trackKey
                    )
                    if wakeInteractiveFrameRate || discontinuity {
                        wakeInteractive(duration: 1.6)
                    } else {
                        updatePreferredFrameRate(nowPerfSec: now)
                    }
                    return
                } else if !discontinuity {
                    self.timelineSeq = seq
                    return
                }
            }
        }

        if isInitialAnchor || discontinuity {
            clock.loadExternal(durationSec: dur, initialPositionSec: pos, isPlaying: isPlaying)
            needsClockAnchor = false
        }
        self.timelineSeq = seq
        clock.syncExternal(
            positionSec: pos,
            isPlaying: isPlaying,
            durationSec: dur,
            timelineSeq: seq,
            positionCalibrated: positionCalibrated,
            trackKey: trackKey
        )

        if isInitialAnchor {
            resetScroll()
        } else if discontinuity {
            pendingTap = nil
            isScrollingDownMode = false
            let effectivePos = clock.getTime()
            if let active = renderer?.findActiveLineIndex(nowSec: effectivePos) {
                scroll.exitBrowsing(targetLineIdx: active, isTap: false)
            } else {
                scroll.exitBrowsing()
            }
            publishBrowsing()
        }

        if discontinuity || wakeInteractiveFrameRate {
            wakeInteractive(duration: 1.6)
        } else {
            updatePreferredFrameRate(nowPerfSec: CACurrentMediaTime())
        }
    }

    func updateConfig(_ newConfig: EngineConfigModel) {
        config = newConfig
        renderer?.syncLongNoteConfig(config, manualGlowGlyphs: manualGlowGlyphs, manualGlowVersion: manualGlowVersion)
        wakeInteractive(duration: 1.2)
    }

    func updateManualGlowMarks(_ marksByTrack: [String: [ManualGlowMark]]) {
        manualGlowBackup = marksByTrack
        syncManualGlowGlyphs()
        renderer?.syncLongNoteConfig(config, manualGlowGlyphs: manualGlowGlyphs, manualGlowVersion: manualGlowVersion)
        wakeInteractive(duration: 1.2)
    }

    func updateOptions(
        showTranslation: Bool? = nil,
        lyricOffsetSec: Double? = nil,
        pausedVisual: Bool? = nil,
        topInsetPx: Double? = nil,
        bottomInsetPx: Double? = nil,
        leftInsetPx: Double? = nil,
        rightInsetPx: Double? = nil
    ) {
        var layoutDirty = false
        if let st = showTranslation, st != self.showTranslation {
            self.showTranslation = st
            layoutDirty = true
        }
        if let offset = lyricOffsetSec {
            clock.setTimeOffset(offset)
        }
        if let pv = pausedVisual {
            self.pausedVisual = pv
            if pv {
                stopInertia()
                mtkView?.isPaused = true
                lastFramePerfSec = nil
            } else if isAppActiveForGPU {
                mtkView?.isPaused = false
                wakeInteractive(duration: 1.2)
            }
        }
        if let t = topInsetPx, abs(t - self.topInsetPx) > 0.5 {
            self.topInsetPx = t
            layoutDirty = true
        }
        if let b = bottomInsetPx, abs(b - self.targetBottomInsetPx) > 0.5 {
            if !hasInitializedBottomInset || self.pausedVisual {
                self.targetBottomInsetPx = b
                self.displayedBottomInsetPx = b
                self.bottomInsetVelocity = 0
                self.bottomInsetActivateAtSec = 0
                self.hasInitializedBottomInset = true
                layoutDirty = true
            } else {
                // 对齐原版 0x1001bb928：收起播控（歌词底边下延）延迟 0.10s 后沿 Spring A (300/40) 展开；唤出播控 0.0s 立刻收紧
                let isCollapsing = b < self.targetBottomInsetPx
                self.targetBottomInsetPx = b
                self.bottomInsetActivateAtSec = CACurrentMediaTime() + (isCollapsing ? Self.bottomInsetHideDelaySec : 0.0)
                wakeInteractive(duration: 1.0)
            }
        }
        if let l = leftInsetPx, abs(l - self.leftInsetPx) > 0.5 {
            self.leftInsetPx = l
            layoutDirty = true
        }
        if let r = rightInsetPx, abs(r - self.rightInsetPx) > 0.5 {
            self.rightInsetPx = r
            layoutDirty = true
        }
        if layoutDirty {
            applyLayoutAndResizeIfReady()
        }
    }

    /// 同步原版全屏隐藏态与底部唤出热区高度（精确等于原播控区占据高度）
    func updateFullscreenControlsState(isHidden: Bool, bottomTapAreaHeight: Double) {
        self.isControlsHidden = isHidden
        self.bottomTapAreaHeight = max(0, bottomTapAreaHeight)
        if !isHidden {
            self.isScrollingDownMode = false
        }
    }

    func notifyManualSeekStarted() {
        stopInertia()
        suppressScrollUntil = CACurrentMediaTime() + 0.32
        wakeInteractive(duration: 1.5)
    }

    // MARK: - 内部排版与同步

    private func syncManualGlowGlyphs() {
        let marks = manualGlowBackup[currentManualGlowTrackKey] ?? []
        manualGlowGlyphs = MetalManualGlowResolver.resolveGlyphs(choices: glowChoices, marks: marks)
        manualGlowVersion &+= 1
    }

    private func resetScroll() {
        pendingTap = nil
        guard let r = renderer else { return }
        let time = clock.getTime()
        let layout = r.getPlaybackLayout(nowSec: time)
        let active = r.findActiveLineIndex(nowSec: time)
        let anchorDocY = layout.focus?.docY ?? (active < layout.lineYs.count ? layout.lineYs[active] : nil)
        scroll.reset(
            lineLayoutYs: layout.lineYs,
            viewportHeight: currentViewHeight,
            totalContentHeight: r.totalContentHeight,
            firstLineDocY: r.firstLineDocY,
            actualContentBottom: r.actualContentBottom,
            anchorDocY: anchorDocY
        )
        publishBrowsing()
    }

    private func publishBrowsing() {
        let nowBrowsing = scroll.isBrowsing
        if lastBrowsing != nowBrowsing {
            lastBrowsing = nowBrowsing
            onBrowsingChanged?(nowBrowsing)
        }
    }

    private func applyLayoutAndResizeIfReady() {
        guard let r = renderer, let view = mtkView else { return }
        let bounds = view.bounds
        let w = max(240.0, Double(bounds.width))
        let h = max(320.0, Double(bounds.height))
        currentViewWidth = w
        currentViewHeight = h

        let scale = Double(view.contentScaleFactor > 0 ? view.contentScaleFactor : targetContentScale())
        let fbW = max(2, Int(round(w * scale)))
        let fbH = max(2, Int(round(h * scale)))

        let left = min(w * 0.4, max(0, leftInsetPx))
        let right = min(w * 0.4, max(0, rightInsetPx))
        let top = min(0.55, max(0, topInsetPx / h))
        let bottom = min(0.86 - top, max(0, displayedBottomInsetPx / h))
        scroll.setAnchorYRatio(max(0.25, top + 0.08))

        r.resize(cssWidth: w, cssHeight: h, drawableWidth: fbW, drawableHeight: fbH, config: config)
        let stageLayout = MetalStageLayout(
            contentLeftPx: left,
            contentWidthPx: max(0, w - left - right),
            edgeTopStart: top > 0 ? top : nil,
            edgeTopSolid: top > 0 ? (top + 0.06) : nil,
            edgeBotSolid: bottom > 0 ? (1.0 - bottom - 0.06) : nil,
            edgeBotEnd: bottom > 0 ? (1.0 - bottom) : nil,
            showTranslation: showTranslation,
            mobileTypography: true,
            widescreen: false
        )
        _ = r.setStageLayout(stageLayout, config: config)
        scroll.updateLayoutMetrics(
            lineLayoutYs: r.lineDocYs,
            viewportHeight: h,
            totalContentHeight: r.totalContentHeight,
            firstLineDocY: r.firstLineDocY,
            actualContentBottom: r.actualContentBottom
        )
    }

    private func stepBottomInsetSpring(nowPerfSec: Double, dtSec: Double, renderer: MetalLyricRenderer) {
        let diff = targetBottomInsetPx - displayedBottomInsetPx
        guard abs(diff) > 0.1 || abs(bottomInsetVelocity) > 0.2 else { return }
        guard nowPerfSec >= bottomInsetActivateAtSec else { return }

        let subSteps = max(1, Int(ceil(dtSec / (1.0 / 240.0))))
        let h = dtSec / Double(subSteps)
        var y = displayedBottomInsetPx
        var v = bottomInsetVelocity
        for _ in 0..<subSteps {
            let acc = Self.bottomInsetSpringStiffness * (targetBottomInsetPx - y) - Self.bottomInsetSpringDamping * v
            v += acc * h
            y += v * h
        }
        if abs(targetBottomInsetPx - y) < 0.15 && abs(v) < 0.3 {
            y = targetBottomInsetPx
            v = 0
        }
        displayedBottomInsetPx = y
        bottomInsetVelocity = v

        let hView = max(320.0, currentViewHeight)
        let top = min(0.55, max(0, topInsetPx / hView))
        let bottom = min(0.86 - top, max(0, displayedBottomInsetPx / hView))
        renderer.updateEdgeMask(
            edgeTopStart: top > 0 ? top : nil,
            edgeTopSolid: top > 0 ? (top + 0.06) : nil,
            edgeBotSolid: bottom > 0 ? (1.0 - bottom - 0.06) : nil,
            edgeBotEnd: bottom > 0 ? (1.0 - bottom) : nil
        )
    }

    private func decodeImageFromDataUrl(_ dataUrl: String) -> UIImage? {
        guard let comma = dataUrl.firstIndex(of: ",") else { return nil }
        let b64 = String(dataUrl[dataUrl.index(after: comma)...])
        guard let data = Data(base64Encoded: b64) else { return nil }
        return UIImage(data: data)
    }

    // MARK: - MTKViewDelegate (原生 120Hz 渲染循环)

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        applyLayoutAndResizeIfReady()
    }

    func draw(in view: MTKView) {
        guard !pausedVisual, isAppActiveForGPU, UIApplication.shared.applicationState != .background, let r = renderer else { return }
        let nowPerfSec = CACurrentMediaTime()
        let dtSec = min(0.05, max(0.0005, nowPerfSec - (lastFramePerfSec ?? (nowPerfSec - (1.0 / 120.0)))))
        lastFramePerfSec = nowPerfSec

        // 手指按住拖动期间保持刷新交互时间，确保原版 3.0s 恢复倒计时从松手后算起
        if isTouchingPan {
            scroll.touchBrowsingInteraction(nowPerfSec: nowPerfSec)
        }

        // 推进 120Hz 原版 Spring A 底部柔化边罩动画（收起延迟 0.10s / 展开 0.0s）
        stepBottomInsetSpring(nowPerfSec: nowPerfSec, dtSec: dtSec, renderer: r)

        // 120Hz 锁帧原生惯性减速（与渲染帧完美同步，零抖动）
        if !isTouchingPan && abs(inertiaVelocityPtPerSec) > 12 {
            if nowPerfSec >= suppressScrollUntil {
                let stepPx = inertiaVelocityPtPerSec * dtSec
                scroll.applyUserScroll(deltaY: stepPx, nowPerfSec: nowPerfSec, direct: true)
                lastScrollMotionPerfSec = nowPerfSec
            }
            let decay = pow(0.998, dtSec * 1000.0)
            inertiaVelocityPtPerSec *= decay
            if abs(inertiaVelocityPtPerSec) <= 12 {
                inertiaVelocityPtPerSec = 0
            }
        }

        // 原版 Apple Music 滚动条逻辑：仅在手指滑动与惯性滚动期间浮现，静止约 0.5s 后平滑淡出（不在静止读词时滞留）
        let wantsIndicator = scroll.isBrowsing && (
            isTouchingPan
            || abs(inertiaVelocityPtPerSec) > 15
            || (nowPerfSec - lastScrollMotionPerfSec) < 0.50
        )
        let targetIndicatorAlpha = wantsIndicator ? 1.0 : 0.0
        let indicatorRate = wantsIndicator ? 24.0 : 7.5
        scrollIndicatorAlpha += (targetIndicatorAlpha - scrollIndicatorAlpha) * (1.0 - exp(-indicatorRate * dtSec))
        if scrollIndicatorAlpha < 0.004 && !wantsIndicator {
            scrollIndicatorAlpha = 0
        }

        let nowSec = clock.getTime(nowSec: nowPerfSec)
        let activeLineIndex = r.findActiveLineIndex(nowSec: nowSec)
        if let tap = pendingTap {
            let tappedFinished = tap.lineIndex < lines.count
                && activeLineIndex > tap.lineIndex
                && nowSec >= lines[tap.lineIndex].endTime
            if nowPerfSec >= tap.expiresAt || tappedFinished {
                pendingTap = nil
            }
        }
        let effectiveActiveLine = pendingTap?.lineIndex ?? activeLineIndex
        if !scroll.isBrowsing && effectiveActiveLine != lastObservedActiveLine {
            lastObservedActiveLine = effectiveActiveLine
            // 对齐原版 0x98ef38：自动换行滚动后重置下翻浏览态，使全屏底部唤出热区恢复生效
            isScrollingDownMode = false
        }

        let layout: MetalLyricRenderer.PlaybackLyricLayout? = pendingTap != nil ? nil : r.getPlaybackLayout(nowSec: nowSec)
        scroll.step(
            dtSec: dtSec,
            nowPerfSec: nowPerfSec,
            activeLineIndex: effectiveActiveLine,
            lineLayoutYs: layout?.lineYs ?? r.lineDocYs,
            config: config,
            interludeFocus: layout?.focus,
            visibleTopY: topInsetPx,
            visibleBottomY: max(topInsetPx + 80.0, currentViewHeight - displayedBottomInsetPx)
        )

        r.renderFrame(
            in: view,
            nowSec: nowSec,
            elapsedPerfSec: nowPerfSec,
            dtSec: dtSec,
            activeLineIndex: effectiveActiveLine,
            scrollEngine: scroll,
            config: config,
            scrollIndicatorAlpha: scrollIndicatorAlpha,
            showLyricsLayer: showLyricsLayer,
            isPlayingBackdrop: clock.isPlaying
        )
        publishBrowsing()
        updatePreferredFrameRate(nowPerfSec: nowPerfSec)
    }

    // MARK: - 原生零延迟 120Hz 滑动与轻点手势

    private func stopInertia() {
        inertiaVelocityPtPerSec = 0
        isTouchingPan = false
    }

    private func isInBottomRevealArea(_ pt: CGPoint) -> Bool {
        guard isControlsHidden, !isScrollingDownMode, bottomTapAreaHeight > 0 else { return false }
        return Double(pt.y) > currentViewHeight - bottomTapAreaHeight
    }

    private func handlePressDown(at pt: CGPoint) {
        let now = CACurrentMediaTime()
        if !isControlsHidden {
            onWindowInteraction?()
        }
        guard let r = renderer, !lines.isEmpty, !currentTrackId.isEmpty else { return }
        if Double(pt.y) < max(120.0, topInsetPx - 8.0) { return }
        // 全屏态点底部唤出热区不显示歌词行按压高亮，明确区分「唤出播控」与「点选歌词」
        if isInBottomRevealArea(pt) { return }
        // 非全屏态且落在底部播控区之内不触发歌词按压
        if !isControlsHidden && Double(pt.y) > currentViewHeight - max(0, targetBottomInsetPx - 20.0) { return }

        let hitIndex = r.hitTestLine(y: Double(pt.y), x: Double(pt.x), springStates: scroll.states)
        guard hitIndex >= 0, hitIndex < lines.count else { return }
        tapFeedbackGenerator.prepare()
        scroll.setPressedLine(hitIndex, nowPerfSec: now, immediateRelease: false)
        wakeInteractive(duration: 1.0)
    }

    private func handlePressRelease(immediate: Bool) {
        let now = CACurrentMediaTime()
        scroll.setPressedLine(nil, nowPerfSec: now, immediateRelease: immediate)
        wakeInteractive(duration: 0.9)
    }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        guard let view = gr.view else { return }
        let now = CACurrentMediaTime()
        let pt = gr.location(in: view)

        switch gr.state {
        case .began:
            stopInertia()
            scroll.setPressedLine(nil, nowPerfSec: now, immediateRelease: true)
            isTouchingPan = true
            panLastY = pt.y
            lastScrollMotionPerfSec = now
            if !isControlsHidden {
                onWindowInteraction?()
            }
            wakeInteractive(duration: 2.0)
        case .changed:
            let delta = Double(pt.y - panLastY)
            panLastY = pt.y
            if abs(delta) > 0.01 && now >= suppressScrollUntil {
                pendingTap = nil
                let scrollStep = -delta // 正值=向下翻看后续歌词，负值=向上回翻前面歌词
                scroll.applyUserScroll(deltaY: scrollStep, nowPerfSec: now, direct: true)
                lastScrollMotionPerfSec = now
                publishBrowsing()
            }
            wakeInteractive(duration: 2.0)
        case .ended, .cancelled, .failed:
            isTouchingPan = false
            let vy = Double(gr.velocity(in: view).y)
            let scrollVelY = -vy // 与 UIScrollView velocity.y 同向：>0 向下翻后续歌词，<0 向上回翻前面歌词
            let clamped = max(-4200.0, min(4200.0, scrollVelY))
            if abs(clamped) > 60 && now >= suppressScrollUntil {
                inertiaVelocityPtPerSec = clamped
                wakeInteractive(duration: 2.2)
            }
            // 对齐原版 Apple Music `scrollViewWillEndDragging(_:withVelocity:targetContentOffset:)` (0x997d28)：
            // - 松手向上扫（scrollVelY > 45pt/s）：进入下翻态并收起播控
            // - 松手向下扫（scrollVelY < -45pt/s）：退出下翻态并唤出播控
            // - 慢拖停稳松手（|scrollVelY| <= 45pt/s）：保持播控当前状态不变，绝不误触发
            if gr.state == .ended && now >= suppressScrollUntil {
                if scrollVelY > 45.0 {
                    if !isScrollingDownMode {
                        isScrollingDownMode = true
                        onScrollControlsVisibilityChanged?(true)
                    }
                } else if scrollVelY < -45.0 {
                    isScrollingDownMode = false
                    onScrollControlsVisibilityChanged?(false)
                }
            }
        default:
            break
        }
    }

    @objc private func handleTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended, let view = gr.view else { return }
        let pt = gr.location(in: view)
        let now = CACurrentMediaTime()

        // 1. 全屏隐藏态点击底部播控原占位热区（0x9819cc）：只唤出播控，绝不误触底下歌词跳句
        if isInBottomRevealArea(pt) {
            scroll.setPressedLine(nil, nowPerfSec: now, immediateRelease: true)
            if let reveal = onBottomTapRevealControls {
                reveal()
            } else {
                onCanvasTap?()
            }
            return
        }

        // 2. 播控可见态任意轻点顺延 4.0s 自动收起倒计时（对齐 WindowDidReceiveEvent）；
        //    全屏隐藏态点击热区之上的歌词行不弹出播控，保持原版沉浸体验
        if !isControlsHidden {
            onWindowInteraction?()
        }

        guard let r = renderer, !lines.isEmpty, !currentTrackId.isEmpty else { return }
        // 顶部抬头区域不触发歌词点选跳转
        if Double(pt.y) < max(120.0, topInsetPx - 8.0) { return }
        let hitIndex = r.hitTestLine(y: Double(pt.y), x: Double(pt.x), springStates: scroll.states)
        guard hitIndex >= 0, hitIndex < lines.count else { return }

        // 原版点按跳转完整序列（0x981f84..0x9828fc）：
        // 触觉反馈 -> 解除 3s 滑词锁 -> 逐字扫光复位 -> 乐观即时起滚 + 1.0s 防回跳 -> 通知播放器 seek
        tapFeedbackGenerator.selectionChanged()
        isScrollingDownMode = false
        stopInertia()
        let line = lines[hitIndex]
        r.resetLineProgressForTap(at: hitIndex)
        clock.loadExternal(durationSec: currentTrackDuration, initialPositionSec: line.startTime, isPlaying: true)
        pendingTap = (hitIndex, line.startTime, now + 1.0)
        scroll.exitBrowsing(targetLineIdx: hitIndex, isTap: true)
        publishBrowsing()
        wakeInteractive(duration: 2.0)
        onSeek?(line.startTime, currentTrackId)
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture, let pan = gestureRecognizer as? UIPanGestureRecognizer, let view = pan.view {
            let loc = pan.location(in: view)
            // 顶部 168pt 抬头区让给系统原生 Zoom 下拉收起
            if loc.y < 168 { return false }
            let vel = pan.velocity(in: view)
            return abs(vel.y) >= abs(vel.x) * 0.65
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture,
           otherGestureRecognizer !== tapGesture,
           otherGestureRecognizer !== pressHighlightGesture,
           otherGestureRecognizer is UIPanGestureRecognizer {
            return true
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === pressHighlightGesture || otherGestureRecognizer === pressHighlightGesture {
            return true
        }
        if gestureRecognizer === tapGesture && otherGestureRecognizer !== panGesture {
            return true
        }
        return false
    }
}

struct MetalLyricStageView: UIViewRepresentable {
    let controller: MetalLyricStageController

    func makeUIView(context: Context) -> MTKView {
        controller.makeOrReuseMTKView()
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        // 单实例 MTKView 保活，状态由 MetalLyricStageController 增量同步
    }
}

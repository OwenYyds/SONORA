import SwiftUI
import UIKit
import QuartzCore
import CoreImage

/// P0 歌词视图：UIKit + Core Animation。
/// 只用 SwiftUI 承载一个叶子 UIView，播放时间由 CADisplayLink 直接驱动 CALayer，
/// 不触发 SwiftUI body 重绘，也不使用 Metal / MTKView。
struct KaraokeLyricsView: UIViewRepresentable {
    let document: LyricsDocument
    let player: PlayerEngine
    var isActive: Bool
    var isFullscreen: Bool = false
    var isTransitioning: Bool = false
    var isPageTransitioning: Bool = false
    var showsTranslation: Bool = false
    var onSetFullscreen: ((Bool) -> Void)? = nil
    var onSeek: ((Double) -> Void)? = nil

    func makeUIView(context: Context) -> KaraokeLyricsUIView {
        let view = KaraokeLyricsUIView()
        view.onSetFullscreen = onSetFullscreen
        view.onSeek = onSeek
        view.isFullscreen = isFullscreen
        view.isTransitioning = isTransitioning
        view.isPageTransitioning = isPageTransitioning
        view.showsTranslation = showsTranslation
        view.update(document: document, player: player, isActive: isActive, showsTranslation: showsTranslation)
        return view
    }

    func updateUIView(_ uiView: KaraokeLyricsUIView, context: Context) {
        uiView.onSetFullscreen = onSetFullscreen
        uiView.onSeek = onSeek
        uiView.isFullscreen = isFullscreen
        uiView.isTransitioning = isTransitioning
        uiView.isPageTransitioning = isPageTransitioning
        uiView.update(document: document, player: player, isActive: isActive, showsTranslation: showsTranslation)
    }

    static func dismantleUIView(_ uiView: KaraokeLyricsUIView, coordinator: ()) {
        uiView.stopRendering()
    }
}

final class KaraokeLyricsUIView: UIView {
    private let scrollView = UIScrollView()
    private let contentView = UIView()
    var onSetFullscreen: ((Bool) -> Void)?
    var onSeek: ((Double) -> Void)?
    var isFullscreen = false
    var isTransitioning = false
    var isPageTransitioning = false
    var showsTranslation = false
    private var wasTransitioning = false
    private var wasPageTransitioning = false
    private var longPressStart: CGPoint?
    private var longPressTriggered = false
    private let interludeDotsLayer = CALayer()
    private let interludeDotLayers = (0..<3).map { _ in CAShapeLayer() }
    private var lineNodes: [LyricLineNode] = []
    private var document: LyricsDocument?
    private weak var player: PlayerEngine?

    private var displayLink: CADisplayLink?
    private var displayLinkTarget: WeakDisplayLinkTarget?
    private var isActive = false
    private var activeIndex = -1
    private var lastTime: Double = -1
    private var lastPlaying = false
    private var layoutWidth: CGFloat = 0
    private var layoutHeight: CGFloat = 0
    private var blurToken = UUID()
    private var isUserScrolling = false
    private var autoAlignSuspended = false
    private var autoAlignResumeAt: CFTimeInterval = 0
    private var blurLoadingIndices: Set<Int> = []
    private var blurTasks: [Int: Task<Void, Never>] = [:]
    /// 每行模糊任务的代次：旧任务完成时若该行已重新入队，不能误删新任务的记录
    private var blurTaskTokens: [Int: UUID] = [:]
    private var visibleNodeIndices: Set<Int> = []
    /// 全屏转场期间宽度变化被延后，转场结束后需要重建布局
    private var needsRebuildAfterTransition = false

    private let horizontalInset: CGFloat = 20
    private let lineSpacing: CGFloat = 18
    private let leadTime: Double = 0.08

    override init(frame: CGRect) {
        super.init(frame: frame)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: KaraokeLyricsUIView, previous: UITraitCollection) in
            guard view.traitCollection.userInterfaceStyle != previous.userInterfaceStyle,
                  view.document != nil else { return }
            view.rebuild()
        }
        backgroundColor = .clear
        // UIScrollView 自己会裁剪内容；外层不再重复裁剪，避免全屏转场时触发额外离屏合成。
        clipsToBounds = false

        scrollView.backgroundColor = .clear
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceVertical = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.isDirectionalLockEnabled = true
        scrollView.delegate = self
        addSubview(scrollView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        scrollView.addGestureRecognizer(tap)

        let holdDrag = UILongPressGestureRecognizer(target: self, action: #selector(handleHoldDrag(_:)))
        holdDrag.minimumPressDuration = 0.16
        holdDrag.allowableMovement = 24
        holdDrag.cancelsTouchesInView = false
        scrollView.addGestureRecognizer(holdDrag)

        contentView.backgroundColor = .clear
        scrollView.addSubview(contentView)

        interludeDotsLayer.opacity = 0
        interludeDotsLayer.zPosition = 20
        for (index, dot) in interludeDotLayers.enumerated() {
            dot.fillColor = UIColor.label.cgColor
            dot.path = UIBezierPath(ovalIn: CGRect(x: CGFloat(index) * 14, y: 0, width: 7, height: 7)).cgPath
            interludeDotsLayer.addSublayer(dot)
        }
        contentView.layer.addSublayer(interludeDotsLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        displayLink?.invalidate()
        blurTasks.values.forEach { $0.cancel() }
    }

    // MARK: - Public

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let pointInContent = gesture.location(in: contentView)
        // 轻点歌词行：跳到该行。全屏切换由按住并上下滑动负责。
        if let node = lineNodes.first(where: { $0.container.frame.insetBy(dx: -8, dy: -4).contains(pointInContent) }) {
            isUserScrolling = false
            autoAlignSuspended = false
            autoAlignResumeAt = 0
            updateBlurLevels()
            onSeek?(node.line.start)
        }
    }

    @objc private func handleHoldDrag(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            longPressStart = gesture.location(in: self)
            longPressTriggered = false
            // 长按成立后暂停滚动，避免和全屏手势争夺同一个垂直拖动。
            scrollView.isScrollEnabled = false
        case .changed:
            guard !longPressTriggered, let start = longPressStart else { return }
            let point = gesture.location(in: self)
            let dy = point.y - start.y
            if !isFullscreen, dy > 48 {
                longPressTriggered = true
                onSetFullscreen?(true)
            } else if isFullscreen, dy < -48 {
                longPressTriggered = true
                onSetFullscreen?(false)
            }
        case .ended, .cancelled, .failed:
            longPressStart = nil
            longPressTriggered = false
            scrollView.isScrollEnabled = true
        default:
            break
        }
    }

    /// SwiftUI 移除视图时立即停表，避免 CADisplayLink 持有 target 导致离屏视图继续运行。
    func stopRendering() {
        stopDisplayLink()
        cancelBlurTasks()
    }

    private func cancelBlurTasks() {
        blurTasks.values.forEach { $0.cancel() }
        blurTasks.removeAll()
        blurLoadingIndices.removeAll()
        blurTaskTokens.removeAll()
    }

    func update(document: LyricsDocument, player: PlayerEngine, isActive: Bool, showsTranslation: Bool) {
        let documentChanged = self.document != document
        let translationChanged = self.showsTranslation != showsTranslation
        if translationChanged {
            self.showsTranslation = showsTranslation
        }
        if documentChanged {
            self.document = document
        }
        if documentChanged || translationChanged {
            if layoutWidth > 0 {
                rebuild()
            } else {
                setNeedsLayout()
            }
        }
        if self.player !== player {
            self.player = player
        }
        if wasTransitioning, !isTransitioning {
            // 转场结束：按最终高度重新计算 inset，并回到当前行；期间宽度变化则重建布局
            updateInsets()
            if needsRebuildAfterTransition {
                needsRebuildAfterTransition = false
                rebuild()
            } else if activeIndex >= 0 {
                scrollToActive(animated: false)
            }
        }
        wasTransitioning = isTransitioning
        if isPageTransitioning, !wasPageTransitioning {
            // 页面开始展开/收起前先同步一次当前行，让歌词在滑动动画开始前就处于正确样式。
            sync(force: true)
        }
        wasPageTransitioning = isPageTransitioning
        if self.isActive != isActive {
            self.isActive = isActive
            if isActive {
                startDisplayLink()
                sync(force: true)
            } else {
                stopDisplayLink()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        let widthChanged = abs(bounds.width - layoutWidth) > 0.5
        let heightChanged = abs(bounds.height - layoutHeight) > 0.5
        layoutWidth = bounds.width
        layoutHeight = bounds.height

        // 全屏转场时 SwiftUI 会逐帧改变 UIView 高度；这里只更新 scrollView 的 frame，
        // 避免每帧重算 contentInset / 滚动位置造成 ProMotion 掉帧。
        if isTransitioning {
            if widthChanged { needsRebuildAfterTransition = true }
            return
        }

        updateInsets()

        if widthChanged || (document != nil && lineNodes.isEmpty) {
            rebuild()
        } else if heightChanged, activeIndex >= 0 {
            scrollToActive(animated: false)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, isActive {
            startDisplayLink()
            sync(force: true)
        } else {
            stopDisplayLink()
        }
    }

    // MARK: - Layout

    private func updateInsets() {
        // 当前行固定在视口偏上位置，上下留出空间，避免第一行/最后一行贴边。
        // 当前行锚点 / 底部留白随歌词区高度弹性变化，并限制在最小 / 最大值之间：
        // 锚点略低于居中位置，让歌词更靠近下方播放控件，同时下方仍留出后续歌词的展示空间。
        let top = min(max(bounds.height * 0.42, 72), 220)
        let bottom = min(max(bounds.height * 0.46, 96), 240)
        scrollView.contentInset = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
    }

    private func rebuild() {
        guard let document, layoutWidth > 0 else { return }
        isUserScrolling = false
        autoAlignSuspended = false
        autoAlignResumeAt = 0
        blurToken = UUID()
        cancelBlurTasks()
        visibleNodeIndices.removeAll()
        // 外观切换后（trait change 会 rebuild）刷新间奏三点颜色
        let dotColor = UIColor.label.resolvedColor(with: traitCollection).cgColor
        interludeDotLayers.forEach { $0.fillColor = dotColor }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView.layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        lineNodes.removeAll()
        interludeDotsLayer.opacity = 0
        contentView.layer.addSublayer(interludeDotsLayer)
        CATransaction.commit()

        let width = max(120, layoutWidth - horizontalInset * 2)
        let font = UIFont.systemFont(ofSize: 24, weight: .semibold)
        let translationFont = UIFont.systemFont(ofSize: 15, weight: .regular)
        let contentsScale = max(1, traitCollection.displayScale)
        let blurTextColor = UIColor.label.resolvedColor(with: traitCollection)

        var y: CGFloat = 0
        for line in document.lines {
            let node = LyricLineNode(
                line: line,
                width: width,
                font: font,
                translationFont: translationFont,
                contentsScale: contentsScale,
                blurTextColor: blurTextColor,
                showsTranslation: showsTranslation
            )
            node.container.frame = CGRect(x: horizontalInset, y: y, width: width, height: node.height)
            contentView.layer.addSublayer(node.container)
            lineNodes.append(node)
            y += node.height + lineSpacing
        }

        contentView.frame = CGRect(x: 0, y: 0, width: layoutWidth, height: max(1, y))
        scrollView.contentSize = contentView.bounds.size
        activeIndex = -1
        lastTime = -1
        sync(force: true)
        updateBlurLevels()
        updateVisibleNodes()
    }

    /// 只保留视口（含 overscan）内的歌词节点渲染和模糊快照，降低长歌词的内存与图层开销。
    private func updateVisibleNodes() {
        guard !lineNodes.isEmpty, scrollView.bounds.height > 0 else { return }
        let overscan = max(160, scrollView.bounds.height * 0.5)
        let visibleRect = CGRect(
            x: 0,
            y: scrollView.contentOffset.y - overscan,
            width: max(1, scrollView.bounds.width),
            height: scrollView.bounds.height + overscan * 2
        )
        let newVisible = Set(lineNodes.indices.filter { visibleRect.intersects(lineNodes[$0].container.frame) })
        guard newVisible != visibleNodeIndices else { return }
        let previous = visibleNodeIndices
        visibleNodeIndices = newVisible

        for index in previous.subtracting(newVisible) {
            guard index < lineNodes.count else { continue }
            let node = lineNodes[index]
            node.container.isHidden = true
            node.releaseBlurImages()
            // 滚出视口后取消仍在排队的模糊生成
            blurTasks.removeValue(forKey: index)?.cancel()
            blurLoadingIndices.remove(index)
            blurTaskTokens.removeValue(forKey: index)
        }
        for index in newVisible {
            guard index < lineNodes.count else { continue }
            let node = lineNodes[index]
            node.container.isHidden = false
            if node.needsBlurImages, !blurLoadingIndices.contains(index) {
                enqueueBlurGeneration(for: node, index: index)
            }
        }
    }

    private func enqueueBlurGeneration(for node: LyricLineNode, index: Int) {
        blurLoadingIndices.insert(index)
        let token = blurToken
        let taskToken = UUID()
        blurTasks[index]?.cancel()
        blurTaskTokens[index] = taskToken
        let view = self
        let task = Task.detached(priority: .utility) { [weak view, weak node] in
            guard let view, let node, !Task.isCancelled else { return }
            let images = node.makeBlurredImages()
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard view.blurToken == token, view.blurTaskTokens[index] == taskToken else { return }
                view.blurTasks.removeValue(forKey: index)
                view.blurLoadingIndices.remove(index)
                view.blurTaskTokens.removeValue(forKey: index)
                guard !Task.isCancelled else { return }
                if images.isEmpty {
                    node.markBlurGenerationFailed()
                } else if !node.container.isHidden {
                    node.applyBlurImages(images)
                }
            }
        }
        blurTasks[index] = task
    }

    // MARK: - Playback sync

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let target = WeakDisplayLinkTarget(target: self) { [weak self] _ in
            self?.tick()
        }
        let link = CADisplayLink(target: target, selector: #selector(WeakDisplayLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
        displayLinkTarget = target
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkTarget = nil
    }

    @objc private func tick() {
        sync(force: false)
    }

    private func sync(force: Bool) {
        guard let document, let player, !document.isEmpty else { return }
        if !isActive, !force { return }
        if force {
            isUserScrolling = false
            autoAlignSuspended = false
            autoAlignResumeAt = 0
        }
        let playing = player.isPlaying
        if let link = displayLink {
            let fps = playing ? 60 : 15
            if link.preferredFramesPerSecond != fps {
                link.preferredFramesPerSecond = fps
            }
        }
        // 用户手动滚动结束后等待 500ms，再恢复自动对齐；暂停状态也要检查。
        if autoAlignSuspended, !isUserScrolling, CACurrentMediaTime() >= autoAlignResumeAt {
            autoAlignSuspended = false
            updateBlurLevels()
            scrollToActive(animated: true)
        }
        let time = player.preciseTime + leadTime
        let timeJumped = lastTime >= 0 && abs(time - lastTime) > 2.0
        if !force, !playing, lastPlaying == playing, abs(time - lastTime) < 0.0005 {
            return
        }
        lastPlaying = playing
        lastTime = time

        let index = document.lineIndex(at: time)
        if index != activeIndex {
            if activeIndex >= 0, activeIndex < lineNodes.count {
                lineNodes[activeIndex].setActive(false)
            }
            activeIndex = index
            if activeIndex >= 0, activeIndex < lineNodes.count {
                lineNodes[activeIndex].setActive(true)
            }
            updateBlurLevels()
            if !isUserScrolling, !autoAlignSuspended {
                let interludeActive: Bool = {
                    guard index >= 0, index + 1 < document.lines.count else { return false }
                    let current = document.lines[index]
                    let next = document.lines[index + 1]
                    return time > current.end && next.start - time > 2.0
                }()
                scrollToActive(animated: !force, isSeek: timeJumped, isInterlude: interludeActive)
            }
        }
        if activeIndex >= 0, activeIndex < lineNodes.count {
            lineNodes[activeIndex].update(time: time)
        }
        updateInterludeDots(time: time, document: document)
    }

    /// 当前行清晰，越远的非当前行模糊档位越高；手动滚动时全部恢复清晰以便阅读。
    private func updateBlurLevels() {
        guard !lineNodes.isEmpty else { return }
        if isUserScrolling {
            lineNodes.forEach { $0.setBlurLevel(0) }
            return
        }
        for (index, node) in lineNodes.enumerated() {
            let level: Int
            if activeIndex < 0 {
                level = 2
            } else if index == activeIndex {
                level = 0
            } else {
                let distance = index < activeIndex ? (activeIndex - index + 1) : (index - activeIndex)
                level = min(3, max(1, distance))
            }
            node.setBlurLevel(level)
        }
    }

    private func smoothstep(_ value: Double) -> Double {
        let x = min(max(value, 0), 1)
        return x * x * (3 - 2 * x)
    }

    private func updateInterludeDots(time: Double, document: LyricsDocument) {
        guard activeIndex >= 0,
              activeIndex < document.lines.count,
              activeIndex < lineNodes.count,
              activeIndex + 1 < document.lines.count else {
            interludeDotsLayer.opacity = 0
            return
        }
        let current = document.lines[activeIndex]
        let next = document.lines[activeIndex + 1]
        // 保留现有 2 秒阈值，避免短间奏也出现三点；动画形态参考 AMLL 的扩散/呼吸/收束。
        guard time > current.end, next.start - current.end > 2.0 else {
            interludeDotsLayer.opacity = 0
            return
        }

        let interludeDuration = max(0.01, next.start - current.end)
        let currentDuration = max(0, time - current.end)
        let remaining = max(0, next.start - time)
        let breathePeriod = max(0.8, min(2.0, interludeDuration / ceil(interludeDuration / 2.0)))
        let breatheProgress = currentDuration.truncatingRemainder(dividingBy: breathePeriod) / breathePeriod
        let breathe = 0.5 + 0.5 * sin(2 * Double.pi * breatheProgress - Double.pi / 2)

        var scale = 0.90 + 0.15 * breathe
        var spreadEm = -0.03 + 0.11 * breathe
        var globalOpacity = 1.0
        if currentDuration < 0.5 {
            globalOpacity = 0
        } else if currentDuration < 1.0 {
            globalOpacity = (currentDuration - 0.5) / 0.5
        }

        // 退出阶段：先展开并短暂停留，再收束淡出，避免间奏结束时突然消失。
        let exitDuration = 0.82
        if remaining < exitDuration {
            let exitElapsed = exitDuration - remaining
            let expansionDuration = 0.46
            let holdDuration = 0.10
            let collapseDuration = 0.26
            if exitElapsed < expansionDuration {
                let t = smoothstep(exitElapsed / expansionDuration)
                spreadEm = spreadEm + (0.192 - spreadEm) * t
                scale *= 1 + 0.05 * t
            } else if exitElapsed < expansionDuration + holdDuration {
                spreadEm = 0.192
                scale *= 1.05
            } else {
                let t = smoothstep((exitElapsed - expansionDuration - holdDuration) / collapseDuration)
                spreadEm = 0.192 + (-0.09 - 0.192) * t
                scale *= 1 - t
                globalOpacity *= 1 - t
            }
        }

        let dotsDuration = max(0.1, interludeDuration - 0.75)
        func dotOpacity(_ index: Int) -> Double {
            let elapsed = currentDuration - dotsDuration * Double(index) / 3.0
            return min(1, max(0.25, elapsed * 3.0 / dotsDuration * 0.75))
        }

        let node = lineNodes[activeIndex]
        interludeDotsLayer.frame = CGRect(x: horizontalInset, y: node.container.frame.maxY + 4, width: 42, height: 8)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        interludeDotsLayer.transform = CATransform3DMakeScale(CGFloat(scale), CGFloat(scale), 1)
        interludeDotsLayer.opacity = Float(globalOpacity)
        let spread = CGFloat(spreadEm) * 24
        interludeDotLayers[0].transform = CATransform3DMakeTranslation(-spread, 0, 0)
        interludeDotLayers[1].transform = CATransform3DIdentity
        interludeDotLayers[2].transform = CATransform3DMakeTranslation(spread, 0, 0)
        for (index, dot) in interludeDotLayers.enumerated() {
            dot.opacity = Float(dotOpacity(index))
        }
        CATransaction.commit()
    }

    private func springParameters(for index: Int, isSeek: Bool, isInterlude: Bool) -> (duration: TimeInterval, damping: CGFloat) {
        // 参考 AMLL 的 getPosYSpringPolicy：Seek/间奏更稳，普通播放按相邻行间隔动态调整。
        if isSeek || isInterlude { return (0.65, 0.92) }
        if index >= lineNodes.count - 1 { return (0.55, 0.90) }
        guard index > 0 else { return (0.60, 0.90) }
        let interval = lineNodes[index].line.start - lineNodes[index - 1].line.start
        let clamped = min(max(interval, 0.1), 0.8)
        let ratio = pow(max(0, 1 - (clamped - 0.1) / 0.7), 0.2)
        let stiffness = 170 + ratio * 50
        let duration = Double(2 * Double.pi / sqrt(stiffness)) * 1.1
        let damping = CGFloat(0.86 + 0.05 * ratio)
        return (duration, damping)
    }

    private func scrollToActive(animated: Bool, isSeek: Bool = false, isInterlude: Bool = false) {
        guard activeIndex >= 0, activeIndex < lineNodes.count else { return }
        let node = lineNodes[activeIndex]
        let anchor = scrollView.contentInset.top
        let target = node.container.frame.minY - anchor
        let minOffset = -scrollView.contentInset.top
        let maxOffset = max(minOffset, scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
        let y = min(max(target, minOffset), maxOffset)
        let point = CGPoint(x: 0, y: y)

        if animated {
            let params = springParameters(for: activeIndex, isSeek: isSeek, isInterlude: isInterlude)
            UIView.animate(
                withDuration: params.duration,
                delay: 0,
                usingSpringWithDamping: params.damping,
                initialSpringVelocity: 0,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                self.scrollView.contentOffset = point
            }
        } else {
            scrollView.setContentOffset(point, animated: false)
        }
    }

    private func finishUserScroll() {
        isUserScrolling = false
        autoAlignSuspended = true
        autoAlignResumeAt = CACurrentMediaTime() + 0.5
        updateBlurLevels()
    }
}

extension KaraokeLyricsUIView: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateVisibleNodes()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isUserScrolling = true
        autoAlignSuspended = true
        autoAlignResumeAt = 0
        updateBlurLevels()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { finishUserScroll() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        finishUserScroll()
    }
}

// MARK: - Line node

private final class LyricLineNode {
    struct Token {
        let text: String
        let word: LyricWord
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
    }

    struct Row {
        let text: String
        let y: CGFloat
        let height: CGFloat
    }

    struct Highlight {
        let token: Token
        let layer: CATextLayer
        let mask: CAGradientLayer
    }

    struct HighlightRow {
        let container: CALayer
        let mask: CAGradientLayer
        let tokens: [Token]
        let tokenLayers: [(token: Token, layer: CATextLayer)]
    }

    struct BaseToken {
        let token: Token
        let layer: CATextLayer
    }

    let line: LyricLine
    let container = CALayer()
    let width: CGFloat
    let font: UIFont
    let translationFont: UIFont
    let contentsScale: CGFloat
    let height: CGFloat

    private let rows: [Row]
    private let tokens: [Token]
    private let rowHeight: CGFloat
    private let translationHeight: CGFloat
    private let translationText: String?
    private let romanizationHeight: CGFloat
    private let romanizationText: String?
    private let translationY: CGFloat
    private let romanizationY: CGFloat
    private let backgroundFont: UIFont
    private let backgroundHeight: CGFloat
    private let backgroundText: String?
    private let backgroundY: CGFloat
    private let backgroundRowHeight: CGFloat
    private let backgroundTokens: [Token]
    private let rubyFont: UIFont
    private let rubyHeight: CGFloat
    private let crispContainer = CALayer()
    private let blurLayer = CALayer()
    private var blurImages: [CGImage] = []
    private var blurLevel = 0
    private var blurGenerationFailed = false
    private var baseLayers: [BaseToken] = []
    private var translationLayer: CATextLayer?
    private var romanizationLayer: CATextLayer?
    private var backgroundBaseLayers: [BaseToken] = []
    private var backgroundHighlights: [Highlight] = []
    private var rubyLayers: [(layer: CATextLayer, ruby: LyricRuby)] = []
    private var highlights: [Highlight] = []
    private var highlightRows: [HighlightRow] = []
    private var isActive = false

    private let feather: CGFloat = 0.10
    private let continuousFeather: CGFloat = 0.07
    private let usesContinuousHighlight: Bool
    private let blurTextColor: UIColor
    private let rowsHeight: CGFloat
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    init(
        line: LyricLine,
        width: CGFloat,
        font: UIFont,
        translationFont: UIFont,
        contentsScale: CGFloat,
        blurTextColor: UIColor,
        showsTranslation: Bool
    ) {
        self.line = line
        self.width = width
        self.font = font
        self.translationFont = translationFont
        self.contentsScale = contentsScale
        self.blurTextColor = blurTextColor
        self.rowHeight = ceil(font.lineHeight) + 2

        let rubyFont = UIFont.systemFont(ofSize: 10, weight: .regular)
        let rubyHeight = ceil(rubyFont.lineHeight)
        let backgroundFont = UIFont.systemFont(ofSize: 18, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let rubyAttributes: [NSAttributedString.Key: Any] = [.font: rubyFont]
        let measureMainWord: (LyricWord) -> CGFloat = { word in
            let mainWidth = max(1, ceil((word.text as NSString).size(withAttributes: attributes).width))
            let rubyText = word.ruby.map(\.text).joined(separator: " ")
            let rubyWidth = rubyText.isEmpty ? 0 : ceil((rubyText as NSString).size(withAttributes: rubyAttributes).width)
            return max(mainWidth, rubyWidth)
        }
        let layoutWords = Self.splitLongWords(line.words, maxWidth: width, font: font)
        let layoutWidths = layoutWords.map(measureMainWord)
        // 参考 AMLL 的 calcBalancedBreaks：动态规划让各行长度尽量均衡，
        // 并优先在标点/空格/CJK 词界换行，避免最后一行只剩一两个词。
        let breaks = Self.balancedBreaks(
            texts: layoutWords.map(\.text),
            widths: layoutWidths,
            maxWidth: width
        )
        let breakSet = Set(breaks)

        // 先把词分成行，再按行决定 Ruby 顶部留白与对唱右对齐偏移。
        var rowIndices: [[Int]] = []
        var currentRow: [Int] = []
        var currentRowWidth: CGFloat = 0
        for index in layoutWords.indices {
            let tokenWidth = layoutWidths[index]
            if !currentRow.isEmpty, breakSet.contains(index) || currentRowWidth + tokenWidth > width {
                rowIndices.append(currentRow)
                currentRow = []
                currentRowWidth = 0
            }
            currentRow.append(index)
            currentRowWidth += tokenWidth
        }
        if !currentRow.isEmpty { rowIndices.append(currentRow) }

        var rows: [Row] = []
        var tokens: [Token] = []
        var rowTop: CGFloat = 0
        for indices in rowIndices {
            // 行内再拆分长音词，保证换行仍发生在完整词边界，同时让长英文词逐字符强调。
            var displayWords: [LyricWord] = []
            for index in indices {
                displayWords.append(contentsOf: Self.splitEmphasisWords([layoutWords[index]]))
            }
            let displayWidths = displayWords.map(measureMainWord)
            let rowHasRuby = displayWords.contains { !$0.ruby.isEmpty }
            let mainY = rowTop + (rowHasRuby ? rubyHeight : 0)
            let rowContentWidth = displayWidths.reduce(CGFloat(0), +)
            let offset = line.isDuet ? max(0, width - rowContentWidth) : 0
            var x = offset
            for (word, tokenWidth) in zip(displayWords, displayWidths) {
                let token = Token(text: word.text, word: word, x: x, y: mainY, width: tokenWidth)
                tokens.append(token)
                x += tokenWidth
            }
            let rowHeightWithRuby = rowHeight + (rowHasRuby ? rubyHeight : 0)
            rows.append(Row(text: indices.map { layoutWords[$0].text }.joined(), y: rowTop, height: rowHeightWithRuby))
            rowTop += rowHeightWithRuby + 2
        }
        let rowsHeight = rows.isEmpty ? 0 : rowTop - 2

        let translation = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines)
        let translationText: String?
        if showsTranslation,
           let translation,
           !translation.isEmpty,
           !LyricsLanguage.isChinese(line.text) {
            translationText = translation
        } else {
            translationText = nil
        }
        let translationHeight: CGFloat
        if let translationText {
            let rect = (translationText as NSString).boundingRect(
                with: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: translationFont],
                context: nil
            )
            translationHeight = ceil(rect.height) + 2
        } else {
            translationHeight = 0
        }
        let romanization = line.romanization?.trimmingCharacters(in: .whitespacesAndNewlines)
        let romanizationText = (romanization?.isEmpty ?? true) ? nil : romanization
        let romanizationHeight: CGFloat
        if let romanizationText {
            let rect = (romanizationText as NSString).boundingRect(
                with: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: translationFont],
                context: nil
            )
            romanizationHeight = ceil(rect.height) + 2
        } else {
            romanizationHeight = 0
        }

        let background = line.background?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let backgroundText = (background?.isEmpty ?? true) ? nil : background
        let backgroundTextHeight: CGFloat
        if let backgroundText {
            let rect = (backgroundText as NSString).boundingRect(
                with: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: backgroundFont],
                context: nil
            )
            backgroundTextHeight = ceil(rect.height) + 2
        } else {
            backgroundTextHeight = 0
        }
        let backgroundLayout: (tokens: [Token], height: CGFloat)
        if let backgroundText {
            backgroundLayout = Self.layoutBackground(
                words: line.background?.words ?? [],
                text: backgroundText,
                width: width,
                font: backgroundFont,
                lineStart: line.start,
                lineEnd: line.end,
                isDuet: line.isDuet
            )
        } else {
            backgroundLayout = ([], 0)
        }
        let backgroundHeight = max(backgroundTextHeight, backgroundLayout.height)

        var cursorY = rowsHeight
        let backgroundY: CGFloat
        if backgroundText != nil {
            backgroundY = cursorY + 2
            cursorY = backgroundY + backgroundHeight
        } else {
            backgroundY = cursorY
        }
        let translationY: CGFloat
        if translationText != nil {
            translationY = cursorY + (backgroundText == nil ? 4 : 2)
            cursorY = translationY + translationHeight
        } else {
            translationY = cursorY
        }
        let romanizationY: CGFloat
        if romanizationText != nil {
            romanizationY = cursorY + (translationText == nil ? (backgroundText == nil ? 4 : 2) : 2)
            cursorY = romanizationY + romanizationHeight
        } else {
            romanizationY = cursorY
        }
        let backgroundTokens = backgroundLayout.tokens.map { token in
            Token(text: token.text, word: token.word, x: token.x, y: backgroundY + token.y, width: token.width)
        }

        self.rows = rows
        self.tokens = tokens
        self.translationText = translationText
        self.translationHeight = translationHeight
        self.romanizationText = romanizationText
        self.romanizationHeight = romanizationHeight
        self.translationY = translationY
        self.romanizationY = romanizationY
        self.backgroundFont = backgroundFont
        self.backgroundHeight = backgroundHeight
        self.backgroundText = backgroundText
        self.backgroundY = backgroundY
        self.backgroundRowHeight = ceil(backgroundFont.lineHeight) + 2
        self.backgroundTokens = backgroundTokens
        self.rubyFont = rubyFont
        self.rubyHeight = rubyHeight
        self.rowsHeight = rowsHeight
        self.height = cursorY
        self.usesContinuousHighlight = !layoutWords.isEmpty && layoutWords.allSatisfy { $0.isEstimated }
        self.container.masksToBounds = false

        let layerBounds = CGRect(x: 0, y: 0, width: width, height: height)
        blurLayer.frame = layerBounds
        blurLayer.contentsGravity = .resize
        // 模糊快照按 1x 生成，足够承载 1~3pt 的高斯模糊，同时显著降低内存占用。
        blurLayer.contentsScale = 1
        blurLayer.isHidden = true
        container.addSublayer(blurLayer)
        crispContainer.frame = layerBounds
        container.addSublayer(crispContainer)

        buildBaseLayers()
    }

    private static let breakPunctuation: Set<Character> = [
        ",", ";", ":", "!", "?", "，", "。", "；", "：", "！", "？", "、",
        "）", "】", "》", "」", "』", "’", "”", ")", "]", "}", ">", "~", "…",
    ]

    private static func isCJKToken(_ text: String) -> Bool {
        guard let scalar = text.unicodeScalars.first?.value else { return false }
        return (0x4E00...0x9FFF).contains(scalar)
            || (0x3400...0x4DBF).contains(scalar)
            || (0x3040...0x30FF).contains(scalar)
            || (0xAC00...0xD7AF).contains(scalar)
    }

    private static func balancedBreaks(texts: [String], widths: [CGFloat], maxWidth: CGFloat) -> [Int] {
        let n = texts.count
        guard n > 0, maxWidth > 0 else { return [] }
        var prefix = [CGFloat](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + widths[i] }
        guard prefix[n] > maxWidth else { return [] }

        let cjkPenalty = pow(maxWidth * 0.15, 2)
        let normalPenalty = pow(maxWidth * 0.5, 2)
        let punctuationReward = pow(maxWidth * 0.6, 2)
        let spaceReward = pow(maxWidth * 0.4, 2)

        var dp = [CGFloat](repeating: .greatestFiniteMagnitude, count: n + 1)
        var nextBreak = [Int](repeating: -1, count: n + 1)
        dp[n] = 0

        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in (i + 1)...n {
                let w = prefix[j] - prefix[i]
                let lineCost: CGFloat
                if w > maxWidth {
                    guard j == i + 1 else { continue }
                    lineCost = pow(w - maxWidth, 2) * 1000
                } else {
                    lineCost = pow(maxWidth - w, 2)
                }

                var breakPenalty: CGFloat = 0
                if j < n {
                    let prev = texts[j - 1]
                    if let last = prev.last, breakPunctuation.contains(last) {
                        breakPenalty = -punctuationReward
                    } else if let last = prev.last, last.isWhitespace {
                        breakPenalty = -spaceReward
                    } else if isCJKToken(texts[j]) {
                        breakPenalty = cjkPenalty
                    } else {
                        breakPenalty = normalPenalty
                    }
                }

                let total = lineCost + breakPenalty + dp[j]
                if total < dp[i] {
                    dp[i] = total
                    nextBreak[i] = j
                }
            }
        }

        var breaks: [Int] = []
        var current = 0
        while current < n {
            guard nextBreak[current] > current else { break }
            current = nextBreak[current]
            if current > 0, current < n { breaks.append(current) }
        }
        return breaks
    }

    private static func splitLongWords(_ words: [LyricWord], maxWidth: CGFloat, font: UIFont) -> [LyricWord] {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        var result: [LyricWord] = []
        for word in words {
            let measured = ceil((word.text as NSString).size(withAttributes: attributes).width)
            guard measured > maxWidth, word.text.count > 1 else {
                result.append(word)
                continue
            }
            let chars = Array(word.text)
            let total = max(1, chars.count)
            let duration = max(0.02, word.end - word.start)
            var buffer = ""
            var chunkStartIndex = 0
            var rubyAssigned = false
            for (index, char) in chars.enumerated() {
                let candidate = buffer + String(char)
                let candidateWidth = ceil((candidate as NSString).size(withAttributes: attributes).width)
                if !buffer.isEmpty, candidateWidth > maxWidth {
                    let start = word.start + duration * Double(chunkStartIndex) / Double(total)
                    let end = word.start + duration * Double(index) / Double(total)
                    // 注音只挂在第一段上，避免长词拆行后注音跑到最后一段
                    let ruby = rubyAssigned ? [] : word.ruby
                    rubyAssigned = true
                    result.append(LyricWord(text: buffer, start: start, end: max(start + 0.01, end), isEstimated: word.isEstimated, ruby: ruby))
                    buffer = String(char)
                    chunkStartIndex = index
                } else {
                    buffer = candidate
                }
            }
            if !buffer.isEmpty {
                let start = word.start + duration * Double(chunkStartIndex) / Double(total)
                result.append(LyricWord(text: buffer, start: start, end: word.end, isEstimated: word.isEstimated, ruby: rubyAssigned ? [] : word.ruby))
            }
        }
        return result
    }

    private static func splitEmphasisWords(_ words: [LyricWord]) -> [LyricWord] {
        var result: [LyricWord] = []
        for word in words {
            guard word.ruby.isEmpty, word.end - word.start >= 0.8, word.text.count > 1 else {
                result.append(word)
                continue
            }
            let chars = Array(word.text)
            let duration = max(0.02, word.end - word.start)
            let total = max(1, chars.count)
            for (index, char) in chars.enumerated() {
                let start = word.start + duration * Double(index) / Double(total)
                let end = word.start + duration * Double(index + 1) / Double(total)
                result.append(LyricWord(text: String(char), start: start, end: end, isEstimated: word.isEstimated))
            }
        }
        return result
    }

    private static func layoutBackground(
        words: [LyricWord],
        text: String,
        width: CGFloat,
        font: UIFont,
        lineStart: Double,
        lineEnd: Double,
        isDuet: Bool
    ) -> (tokens: [Token], height: CGFloat) {
        var source = words.filter { !$0.text.isEmpty }
        if source.isEmpty {
            source = [LyricWord(text: text, start: lineStart, end: lineEnd, isEstimated: true)]
        }
        let layoutWords = splitLongWords(source, maxWidth: width, font: font)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let rowHeight = ceil(font.lineHeight) + 2
        var rows: [[LyricWord]] = []
        var current: [LyricWord] = []
        var currentWidth: CGFloat = 0
        for word in layoutWords {
            let w = max(1, ceil((word.text as NSString).size(withAttributes: attributes).width))
            if !current.isEmpty, currentWidth + w > width {
                rows.append(current)
                current = []
                currentWidth = 0
            }
            current.append(word)
            currentWidth += w
        }
        if !current.isEmpty { rows.append(current) }

        var tokens: [Token] = []
        var y: CGFloat = 0
        for row in rows {
            let widths = row.map { max(1, ceil(($0.text as NSString).size(withAttributes: attributes).width)) }
            let contentWidth = widths.reduce(CGFloat(0), +)
            let offset = isDuet ? max(0, width - contentWidth) : 0
            var x = offset
            for (word, w) in zip(row, widths) {
                tokens.append(Token(text: word.text, word: word, x: x, y: y, width: w))
                x += w
            }
            y += rowHeight + 2
        }
        let height = rows.isEmpty ? 0 : y - 2
        return (tokens, height)
    }

    private func buildBaseLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let color = UIColor.label.withAlphaComponent(0.34)
        let subLineAlignment: CATextLayerAlignmentMode = line.isDuet ? .right : .left
        // 基础文本也按 token 建层，和高亮层使用完全相同的 x/宽度，避免整行文本与逐字高亮错位。
        for token in tokens where !token.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let layer = CATextLayer()
            layer.string = NSAttributedString(string: token.text, attributes: [
                .font: font,
                .foregroundColor: color,
            ])
            layer.frame = CGRect(x: token.x, y: token.y, width: token.width, height: rowHeight)
            layer.contentsScale = contentsScale
            layer.isWrapped = false
            layer.truncationMode = .none
            layer.alignmentMode = .left
            crispContainer.addSublayer(layer)
            baseLayers.append(BaseToken(token: token, layer: layer))

            let rubies = token.word.ruby
            if !rubies.isEmpty {
                let rubyAttributes: [NSAttributedString.Key: Any] = [.font: rubyFont]
                let rubyWidths = rubies.map { max(1, ceil(($0.text as NSString).size(withAttributes: rubyAttributes).width)) }
                let totalRubyWidth = rubyWidths.reduce(CGFloat(0), +)
                var rubyX = token.x + max(0, (token.width - totalRubyWidth) / 2)
                for (ruby, rubyWidth) in zip(rubies, rubyWidths) {
                    let rubyLayer = CATextLayer()
                    rubyLayer.string = NSAttributedString(string: ruby.text, attributes: [
                        .font: rubyFont,
                        .foregroundColor: UIColor.label.withAlphaComponent(0.55),
                    ])
                    rubyLayer.frame = CGRect(x: rubyX, y: token.y - rubyHeight, width: rubyWidth, height: rubyHeight)
                    rubyLayer.contentsScale = contentsScale
                    rubyLayer.isWrapped = false
                    rubyLayer.truncationMode = .none
                    rubyLayer.alignmentMode = .center
                    crispContainer.addSublayer(rubyLayer)
                    rubyLayers.append((rubyLayer, ruby))
                    rubyX += rubyWidth
                }
            }
        }

        for token in backgroundTokens where !token.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let layer = CATextLayer()
            layer.string = NSAttributedString(string: token.text, attributes: [
                .font: backgroundFont,
                .foregroundColor: UIColor.label.withAlphaComponent(0.50),
            ])
            layer.frame = CGRect(x: token.x, y: token.y, width: token.width, height: backgroundRowHeight)
            layer.contentsScale = contentsScale
            layer.isWrapped = false
            layer.truncationMode = .none
            layer.alignmentMode = .left
            crispContainer.addSublayer(layer)
            backgroundBaseLayers.append(BaseToken(token: token, layer: layer))
        }
        if let translationText {
            let layer = CATextLayer()
            layer.string = NSAttributedString(string: translationText, attributes: [
                .font: translationFont,
                .foregroundColor: UIColor.label.withAlphaComponent(0.45),
            ])
            layer.frame = CGRect(x: 0, y: translationY, width: width, height: translationHeight)
            layer.contentsScale = contentsScale
            layer.isWrapped = true
            layer.alignmentMode = subLineAlignment
            crispContainer.addSublayer(layer)
            translationLayer = layer
        }
        if let romanizationText {
            let layer = CATextLayer()
            layer.string = NSAttributedString(string: romanizationText, attributes: [
                .font: translationFont,
                .foregroundColor: UIColor.label.withAlphaComponent(0.38),
            ])
            layer.frame = CGRect(x: 0, y: romanizationY, width: width, height: romanizationHeight)
            layer.contentsScale = contentsScale
            layer.isWrapped = true
            layer.alignmentMode = subLineAlignment
            crispContainer.addSublayer(layer)
            romanizationLayer = layer
        }
        CATransaction.commit()
    }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        // 当前行略微放大提亮，非当前行缩小并降低不透明度；隐式动画负责平滑过渡。
        container.opacity = active ? 1.0 : 0.62
        container.transform = active
            ? CATransform3DMakeScale(1.035, 1.035, 1)
            : CATransform3DIdentity
        if active {
            blurLayer.isHidden = true
            crispContainer.isHidden = false
        } else {
            applyCurrentVisibility()
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let baseColor = UIColor.label.withAlphaComponent(active ? 0.56 : 0.30)
        for base in baseLayers {
            base.layer.string = NSAttributedString(string: base.token.text, attributes: [
                .font: font,
                .foregroundColor: baseColor,
            ])
        }
        if let translationLayer, let translationText {
            translationLayer.string = NSAttributedString(string: translationText, attributes: [
                .font: translationFont,
                .foregroundColor: UIColor.label.withAlphaComponent(active ? 0.78 : 0.38),
            ])
        }
        if let romanizationLayer, let romanizationText {
            romanizationLayer.string = NSAttributedString(string: romanizationText, attributes: [
                .font: translationFont,
                .foregroundColor: UIColor.label.withAlphaComponent(active ? 0.68 : 0.32),
            ])
        }
        for item in rubyLayers {
            item.layer.string = NSAttributedString(string: item.ruby.text, attributes: [
                .font: rubyFont,
                .foregroundColor: UIColor.label.withAlphaComponent(active ? 0.72 : 0.36),
            ])
            item.layer.opacity = active ? 0.55 : 0.36
            item.layer.transform = CATransform3DIdentity
            item.layer.shadowOpacity = 0
        }
        for base in backgroundBaseLayers {
            base.layer.string = NSAttributedString(string: base.token.text, attributes: [
                .font: backgroundFont,
                .foregroundColor: UIColor.label.withAlphaComponent(active ? 0.70 : 0.34),
            ])
        }
        if active {
            buildHighlights()
            buildBackgroundHighlights()
        } else {
            clearHighlights()
        }
        CATransaction.commit()

        if active {
            // 暗层基础文本与亮层高亮交叉淡入，避免当前行切换时高亮突然出现。
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.22)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            highlightRows.forEach { $0.container.opacity = 1 }
            highlights.forEach { $0.layer.opacity = 1 }
            backgroundHighlights.forEach { $0.layer.opacity = 1 }
            CATransaction.commit()
        }
    }

    private func clearHighlights() {
        let rows = highlightRows
        let layers = highlights
        let backgroundLayers = backgroundHighlights
        highlightRows.removeAll()
        highlights.removeAll()
        backgroundHighlights.removeAll()
        guard !rows.isEmpty || !layers.isEmpty || !backgroundLayers.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeIn))
        CATransaction.setCompletionBlock {
            rows.forEach { $0.container.removeFromSuperlayer() }
            layers.forEach { $0.layer.removeFromSuperlayer() }
            backgroundLayers.forEach { $0.layer.removeFromSuperlayer() }
        }
        rows.forEach { $0.container.opacity = 0 }
        layers.forEach { $0.layer.opacity = 0 }
        backgroundLayers.forEach { $0.layer.opacity = 0 }
        CATransaction.commit()
    }

    private func buildHighlights() {
        let highlightColor = UIColor.label

        if usesContinuousHighlight {
            // 行级 LRC：整行只用一个横向渐变 mask，扫光前沿连续推进，不会在每个字/词边界重新出现暗缝。
            let visibleTokens = tokens.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let grouped = Dictionary(grouping: visibleTokens, by: { $0.y }).sorted { $0.key < $1.key }
            for (rowY, rowTokens) in grouped {
                let rowContainer = CALayer()
                rowContainer.frame = CGRect(x: 0, y: rowY, width: width, height: rowHeight)
                rowContainer.masksToBounds = false
                rowContainer.opacity = 0
                var tokenLayers: [(token: Token, layer: CATextLayer)] = []

                for token in rowTokens {
                    let layer = CATextLayer()
                    layer.string = NSAttributedString(string: token.text, attributes: [
                        .font: font,
                        .foregroundColor: highlightColor,
                    ])
                    layer.frame = CGRect(x: token.x, y: 0, width: token.width, height: rowHeight)
                    layer.contentsScale = contentsScale
                    layer.isWrapped = false
                    layer.truncationMode = .none
                    layer.alignmentMode = .left
                    rowContainer.addSublayer(layer)
                    tokenLayers.append((token: token, layer: layer))
                }

                let mask = CAGradientLayer()
                mask.frame = rowContainer.bounds
                mask.colors = [
                    UIColor.white.cgColor,
                    UIColor.white.cgColor,
                    UIColor.clear.cgColor,
                ]
                mask.locations = [0, 0, NSNumber(value: Double(continuousFeather))]
                mask.startPoint = CGPoint(x: 0, y: 0.5)
                mask.endPoint = CGPoint(x: 1, y: 0.5)
                rowContainer.mask = mask

                crispContainer.addSublayer(rowContainer)
                highlightRows.append(HighlightRow(container: rowContainer, mask: mask, tokens: rowTokens, tokenLayers: tokenLayers))
            }
            return
        }

        // 逐字/逐词歌词：每个 token 独立扫光，保留真实逐字时间。
        for token in tokens where !token.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let layer = CATextLayer()
            layer.string = NSAttributedString(string: token.text, attributes: [
                .font: font,
                .foregroundColor: highlightColor,
            ])
            layer.frame = CGRect(x: token.x, y: token.y, width: token.width, height: rowHeight)
            layer.contentsScale = contentsScale
            layer.isWrapped = false
            layer.truncationMode = .none
            layer.alignmentMode = .left
            layer.opacity = 0

            let mask = CAGradientLayer()
            mask.frame = layer.bounds
            mask.colors = [
                UIColor.white.cgColor,
                UIColor.white.cgColor,
                UIColor.clear.cgColor,
            ]
            mask.locations = [0, 0, NSNumber(value: Double(feather))]
            mask.startPoint = CGPoint(x: 0, y: 0.5)
            mask.endPoint = CGPoint(x: 1, y: 0.5)
            layer.mask = mask

            crispContainer.addSublayer(layer)
            highlights.append(Highlight(token: token, layer: layer, mask: mask))
        }
    }

    private func buildBackgroundHighlights() {
        let highlightColor = UIColor.label
        for token in backgroundTokens where !token.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let layer = CATextLayer()
            layer.string = NSAttributedString(string: token.text, attributes: [
                .font: backgroundFont,
                .foregroundColor: highlightColor,
            ])
            layer.frame = CGRect(x: token.x, y: token.y, width: token.width, height: backgroundRowHeight)
            layer.contentsScale = contentsScale
            layer.isWrapped = false
            layer.truncationMode = .none
            layer.alignmentMode = .left
            layer.opacity = 0

            let mask = CAGradientLayer()
            mask.frame = layer.bounds
            mask.colors = [
                UIColor.white.cgColor,
                UIColor.white.cgColor,
                UIColor.clear.cgColor,
            ]
            mask.locations = [0, 0, NSNumber(value: Double(feather))]
            mask.startPoint = CGPoint(x: 0, y: 0.5)
            mask.endPoint = CGPoint(x: 1, y: 0.5)
            layer.mask = mask

            crispContainer.addSublayer(layer)
            backgroundHighlights.append(Highlight(token: token, layer: layer, mask: mask))
        }
    }

    private func applyCurrentVisibility() {
        let shouldBlur = !isActive && blurLevel > 0 && !blurImages.isEmpty
        crispContainer.isHidden = shouldBlur
        blurLayer.isHidden = !shouldBlur
        if shouldBlur {
            blurLayer.contents = blurImages[min(blurLevel - 1, blurImages.count - 1)]
        }
    }

    /// 距离当前行越远，模糊档位越高（0=清晰，1~3=由近到远）。
    func setBlurLevel(_ level: Int) {
        let clamped = min(3, max(0, level))
        guard clamped != blurLevel else { return }
        blurLevel = clamped
        if !isActive { applyCurrentVisibility() }
    }

    /// 在后台线程生成 3 档真实高斯模糊快照；只使用不可变文本数据，不触碰 CALayer。
    func makeBlurredImages() -> [CGImage] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { _ in
            let baseAttributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: blurTextColor.withAlphaComponent(0.60),
            ]
            for token in tokens where !token.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                NSAttributedString(string: token.text, attributes: baseAttributes)
                    .draw(at: CGPoint(x: token.x, y: token.y))
                let rubyText = token.word.ruby.map(\.text).joined(separator: " ")
                if !rubyText.isEmpty {
                    let rubyAttributes: [NSAttributedString.Key: Any] = [
                        .font: rubyFont,
                        .foregroundColor: blurTextColor.withAlphaComponent(0.46),
                    ]
                    NSAttributedString(string: rubyText, attributes: rubyAttributes)
                        .draw(at: CGPoint(x: token.x, y: token.y - rubyHeight))
                }
            }
            if let backgroundText {
                let backgroundAttributes: [NSAttributedString.Key: Any] = [
                    .font: backgroundFont,
                    .foregroundColor: blurTextColor.withAlphaComponent(0.50),
                ]
                NSAttributedString(string: backgroundText, attributes: backgroundAttributes)
                    .draw(
                        with: CGRect(x: 0, y: backgroundY, width: width, height: backgroundHeight),
                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                        context: nil
                    )
            }
            if let translationText {
                let translationAttributes: [NSAttributedString.Key: Any] = [
                    .font: translationFont,
                    .foregroundColor: blurTextColor.withAlphaComponent(0.50),
                ]
                NSAttributedString(string: translationText, attributes: translationAttributes)
                    .draw(
                        with: CGRect(x: 0, y: translationY, width: width, height: translationHeight),
                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                        context: nil
                    )
            }
            if let romanizationText {
                let romanizationAttributes: [NSAttributedString.Key: Any] = [
                    .font: translationFont,
                    .foregroundColor: blurTextColor.withAlphaComponent(0.42),
                ]
                NSAttributedString(string: romanizationText, attributes: romanizationAttributes)
                    .draw(
                        with: CGRect(x: 0, y: romanizationY, width: width, height: romanizationHeight),
                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                        context: nil
                    )
            }
        }
        guard let cgImage = image.cgImage else { return [] }
        let ciImage = CIImage(cgImage: cgImage)
        let sigmas: [CGFloat] = [1.2, 2.2, 3.4]
        var result: [CGImage] = []
        result.reserveCapacity(sigmas.count)
        for sigma in sigmas {
            let blurred = ciImage.clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .cropped(to: ciImage.extent)
            if let output = Self.ciContext.createCGImage(blurred, from: blurred.extent) {
                result.append(output)
            }
        }
        return result
    }

    var needsBlurImages: Bool {
        blurImages.isEmpty && !blurGenerationFailed
    }

    func markBlurGenerationFailed() {
        blurGenerationFailed = true
    }

    func releaseBlurImages() {
        guard !blurImages.isEmpty else { return }
        blurImages.removeAll(keepingCapacity: false)
        blurLayer.contents = nil
        if !isActive { applyCurrentVisibility() }
    }

    func applyBlurImages(_ images: [CGImage]) {
        blurGenerationFailed = false
        blurImages = images
        if !isActive { applyCurrentVisibility() }
    }

    private func applyEmphasis(to layer: CATextLayer, token: Token, time: Double) {
        let start = token.word.start
        let end = token.word.end
        let duration = max(0.01, end - start)
        let progress = min(max((time - start) / duration, 0), 1)
        let isActive = time >= start && time <= end
        let isLong = duration >= 0.8
        let envelope = isActive ? sin(Double.pi * progress) : 0
        let scale = 1 + CGFloat((isLong ? 0.045 : 0.015) * envelope)
        let lift = CGFloat((isLong ? 2.2 : 0.8) * envelope)
        var transform = CATransform3DMakeScale(scale, scale, 1)
        transform = CATransform3DTranslate(transform, 0, -lift, 0)
        layer.transform = transform
        layer.shadowColor = UIColor.label.cgColor
        layer.shadowOffset = .zero
        layer.shadowOpacity = Float((isLong ? 0.55 : 0.25) * envelope)
        layer.shadowRadius = CGFloat((isLong ? 8 : 3) * envelope)
    }

    private func updateHighlight(_ highlight: Highlight, time: Double) {
        let start = highlight.token.word.start
        let end = highlight.token.word.end
        let duration = max(0.01, end - start)
        let progress = min(max((time - start) / duration, 0), 1)
        let p = NSNumber(value: Double(progress))
        if progress <= 0 {
            highlight.mask.locations = [0, 0, NSNumber(value: Double(feather))]
        } else if progress >= 1 {
            highlight.mask.locations = [0, 1, 1]
        } else {
            let featherEnd = min(1, progress + Double(feather))
            highlight.mask.locations = [0, p, NSNumber(value: featherEnd)]
        }
        applyEmphasis(to: highlight.layer, token: highlight.token, time: time)
    }

    func update(time: Double) {
        guard isActive else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if usesContinuousHighlight {
            for row in highlightRows {
                var front: CGFloat = 0
                for (tokenIndex, token) in row.tokens.enumerated() {
                    if time <= token.word.start {
                        // 对唱行右对齐时首个 token 的 x 是偏移量；首词开始前不应提前点亮
                        front = tokenIndex == 0 ? 0 : token.x
                        break
                    } else if time < token.word.end {
                        let duration = max(0.01, token.word.end - token.word.start)
                        let progress = min(max((time - token.word.start) / duration, 0), 1)
                        front = token.x + token.width * CGFloat(progress)
                        break
                    } else {
                        front = token.x + token.width
                    }
                }
                if let last = row.tokens.last, time >= last.word.end {
                    front = width
                }

                let p = min(max(front / max(1, width), 0), 1)
                if p <= 0 {
                    row.mask.locations = [0, 0, NSNumber(value: Double(continuousFeather))]
                } else if p >= 1 {
                    row.mask.locations = [0, 1, 1]
                } else {
                    row.mask.locations = [
                        0,
                        NSNumber(value: Double(p)),
                        NSNumber(value: Double(min(1, p + continuousFeather))),
                    ]
                }
                row.container.transform = CATransform3DIdentity
                for entry in row.tokenLayers {
                    applyEmphasis(to: entry.layer, token: entry.token, time: time)
                }
            }
        } else {
            for highlight in highlights {
                updateHighlight(highlight, time: time)
            }
        }
        for highlight in backgroundHighlights {
            updateHighlight(highlight, time: time)
        }
        for item in rubyLayers {
            let start = item.ruby.start
            let end = item.ruby.end
            let duration = max(0.01, end - start)
            let progress = min(max((time - start) / duration, 0), 1)
            let isActive = time >= start && time <= end
            let envelope = isActive ? sin(Double.pi * progress) : 0
            let scale = 1 + 0.12 * CGFloat(envelope)
            item.layer.transform = CATransform3DMakeScale(scale, scale, 1)
            item.layer.opacity = Float(0.55 + 0.45 * envelope)
            item.layer.shadowColor = UIColor.label.cgColor
            item.layer.shadowOffset = .zero
            item.layer.shadowOpacity = Float(0.35 * envelope)
            item.layer.shadowRadius = CGFloat(3 * envelope)
        }
        CATransaction.commit()
    }
}

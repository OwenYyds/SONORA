import Foundation

// MARK: - 级联波浪弹簧滚动引擎（1:1 翻译自 src/core/engine/physics.ts，支持 120Hz 原生 ProMotion）

struct MetalLineSpringState {
    var y: Double
    var vy: Double
    var targetY: Double
    var delayedTargetY: Double
    var activateAtSec: Double
    var blur: Double
    var opacity: Double
    var scale: Double
    /// 原版 Apple Music 点按按压态：缩放 (1.0 -> 0.95) 与按压淡变进度 (0.0 -> 1.0)
    var pressScale: Double = 1.0
    var pressScaleVel: Double = 0.0
    var pressFade: Double = 0.0
}

struct MetalInterludeScrollFocus {
    var docY: Double = 0
    var nextLineIndex: Int = 0
    var weight: Double = 0
    var gapPx: Double = 0
}

final class MetalCascadeSpringScrollEngine {
    private struct LyricFocusLevel {
        let blurFraction: Double
        let opacity: Double
    }

    private static let sungLyricFocus: [LyricFocusLevel] = [
        LyricFocusLevel(blurFraction: 0.44, opacity: 0.56),
        LyricFocusLevel(blurFraction: 0.68, opacity: 0.43),
        LyricFocusLevel(blurFraction: 0.84, opacity: 0.34),
        LyricFocusLevel(blurFraction: 0.96, opacity: 0.28),
        LyricFocusLevel(blurFraction: 1.00, opacity: 0.22),
    ]

    private static let upcomingLyricFocus: [LyricFocusLevel] = [
        LyricFocusLevel(blurFraction: 0.24, opacity: 0.68),
        LyricFocusLevel(blurFraction: 0.56, opacity: 0.52),
        LyricFocusLevel(blurFraction: 0.80, opacity: 0.39),
        LyricFocusLevel(blurFraction: 0.94, opacity: 0.30),
        LyricFocusLevel(blurFraction: 1.00, opacity: 0.22),
    ]

    private struct LinePressTrack {
        var isHighlighted: Bool = false
        var pendingReleaseAtSec: Double? = nil
        var scaleTarget: Double = 1.0
        var scaleMass: Double = 1.0
        var scaleStiffness: Double = 322.0
        var scaleDamping: Double = 24.0
        var fadeStartVal: Double = 0.0
        var fadeTargetVal: Double = 0.0
        var fadeStartSec: Double = 0.0
        var fadeDurationSec: Double = 0.2
        var fadeIsPressIn: Bool = true
    }

    private(set) var states: [MetalLineSpringState] = []
    private var pressTracks: [LinePressTrack] = []
    private var pressedLineIndex: Int? = nil
    private var activeLineIndex: Int = 0
    private var lastAnchorLineIndex: Int = -1
    private var lastFocusedScrollY: Double = 0
    private var focusInitialized: Bool = false
    /// 点按歌词跳转专属弹簧模式：对齐 Apple Music `Specs.tapSpringTimingParameters()` (mass=2, stiffness=260, damping=50)
    private var isTapTransition: Bool = false
    private var tapTransitionTargetLine: Int = -1

    private(set) var isBrowsing: Bool = false
    private(set) var isScrubbing: Bool = false
    private var scrubScrollOffsetY: Double = 0
    private var browseOffsetY: Double = 0
    private var browseVelocityY: Double = 0
    private var directBrowseOriginY: Double?
    private var lastInteractionPerfSec: Double = 0
    private var totalContentHeight: Double = 1000
    private var firstLineDocY: Double = 12
    private var actualContentBottom: Double = 600
    private var interludeGapPx: Double = 0
    private var viewportHeight: Double = 800
    private var anchorYRatio: Double = 0.25

    // 原版 Apple Music (iOS 26.1) 精确物理常量
    private static let pressScaleTarget: Double = 0.95
    private static let pressInMass: Double = 1.0
    private static let pressInStiffness: Double = 322.0
    private static let pressInDamping: Double = 24.0
    private static let pressInFadeDuration: Double = 0.20
    private static let pressOutMass: Double = 2.0
    private static let pressOutStiffness: Double = 300.0
    private static let pressOutDamping: Double = 50.0
    private static let pressOutFadeDuration: Double = 0.30
    private static let pressOutDelaySec: Double = 0.10
    private static let tapScrollMass: Double = 1.45
    private static let tapScrollStiffness: Double = 260.0
    private static let tapScrollDamping: Double = 40.5
    private static let browseAutoResumeSec: Double = 3.0

    func setAnchorYRatio(_ ratio: Double) {
        if ratio.isFinite {
            anchorYRatio = max(0.1, min(0.6, ratio))
        }
    }

    func reset(
        lineLayoutYs: [Double],
        viewportHeight: Double,
        totalContentHeight: Double,
        firstLineDocY: Double = 12,
        actualContentBottom: Double? = nil,
        anchorDocY: Double? = nil
    ) {
        self.viewportHeight = viewportHeight
        self.totalContentHeight = totalContentHeight
        self.firstLineDocY = firstLineDocY
        self.actualContentBottom = actualContentBottom ?? max(firstLineDocY, totalContentHeight - viewportHeight * 0.55)
        self.interludeGapPx = 0
        self.activeLineIndex = 0
        self.lastAnchorLineIndex = 0
        self.focusInitialized = false
        self.isTapTransition = false
        self.tapTransitionTargetLine = -1
        self.pressedLineIndex = nil
        self.isBrowsing = false
        self.isScrubbing = false
        self.browseVelocityY = 0
        self.directBrowseOriginY = nil

        let anchorY = viewportHeight * anchorYRatio
        let effectiveAnchor = anchorDocY ?? lineLayoutYs.first
        let baseScroll = effectiveAnchor.map { $0 - anchorY } ?? 0
        self.lastFocusedScrollY = baseScroll
        self.browseOffsetY = baseScroll
        self.scrubScrollOffsetY = baseScroll

        self.states = lineLayoutYs.map { ly in
            let y = ly - baseScroll
            return MetalLineSpringState(
                y: y,
                vy: 0,
                targetY: y,
                delayedTargetY: y,
                activateAtSec: 0,
                blur: 0,
                opacity: 1,
                scale: 1,
                pressScale: 1.0,
                pressScaleVel: 0.0,
                pressFade: 0.0
            )
        }
        self.pressTracks = Array(repeating: LinePressTrack(), count: lineLayoutYs.count)
    }

    func updateLayoutMetrics(
        lineLayoutYs: [Double],
        viewportHeight: Double,
        totalContentHeight: Double,
        firstLineDocY: Double = 12,
        actualContentBottom: Double? = nil
    ) {
        self.viewportHeight = viewportHeight
        self.totalContentHeight = totalContentHeight
        self.firstLineDocY = firstLineDocY
        self.actualContentBottom = actualContentBottom ?? max(firstLineDocY, totalContentHeight - viewportHeight * 0.55)
        if states.count != lineLayoutYs.count {
            reset(
                lineLayoutYs: lineLayoutYs,
                viewportHeight: viewportHeight,
                totalContentHeight: totalContentHeight,
                firstLineDocY: firstLineDocY,
                actualContentBottom: self.actualContentBottom
            )
        }
    }

    /// 精确歌词浏览滚动边界与当前归一化进度（确保末尾歌词始终留在可视区内，且滚动条与歌词位置严格 1:1 对应）
    var scrollableMetrics: (offset: Double, minScroll: Double, maxScroll: Double, contentSpan: Double) {
        let anchorY = viewportHeight * anchorYRatio
        let baseMin = firstLineDocY - anchorY
        let contentBottom = actualContentBottom + interludeGapPx
        let baseMax = max(baseMin, contentBottom - viewportHeight * 0.42)
        let contentSpan = max(1.0, contentBottom - firstLineDocY)
        return (browseOffsetY, baseMin, baseMax, contentSpan)
    }

    private func clampBrowseOffset(_ offsetY: Double) -> Double {
        let m = scrollableMetrics
        let minScroll = min(m.minScroll, directBrowseOriginY ?? Double.infinity)
        let maxScroll = max(minScroll, m.maxScroll, directBrowseOriginY ?? -Double.infinity)
        return max(minScroll, min(maxScroll, offsetY))
    }

    /// 设置当前按压高亮的歌词行（1:1 复刻 Apple Music `SyncedLyricsLineView.setHighlighted:`）
    /// - Parameter immediateRelease: 手指转为拖拽取消时立即释放（无 0.1s 滞留），轻点抬手时保留原版 0.1s 延迟回弹
    func setPressedLine(_ index: Int?, nowPerfSec: Double, immediateRelease: Bool = false) {
        let validIndex: Int? = index.flatMap { ($0 >= 0 && $0 < states.count && $0 < pressTracks.count) ? $0 : nil }
        if validIndex == pressedLineIndex {
            return
        }

        if let prev = pressedLineIndex, prev >= 0, prev < pressTracks.count {
            if immediateRelease {
                beginPressRelease(at: prev, nowPerfSec: nowPerfSec)
            } else {
                // 保持按压动画继续走 0.10s，再启动松手回弹与淡出（等价 UIViewPropertyAnimator.startAnimationAfterDelay(0.1)）
                pressTracks[prev].pendingReleaseAtSec = nowPerfSec + Self.pressOutDelaySec
            }
        }

        pressedLineIndex = validIndex

        if let next = validIndex {
            pressTracks[next].isHighlighted = true
            pressTracks[next].pendingReleaseAtSec = nil
            pressTracks[next].scaleTarget = Self.pressScaleTarget
            pressTracks[next].scaleMass = Self.pressInMass
            pressTracks[next].scaleStiffness = Self.pressInStiffness
            pressTracks[next].scaleDamping = Self.pressInDamping
            pressTracks[next].fadeStartVal = states[next].pressFade
            pressTracks[next].fadeTargetVal = 1.0
            pressTracks[next].fadeStartSec = nowPerfSec
            pressTracks[next].fadeDurationSec = Self.pressInFadeDuration
            pressTracks[next].fadeIsPressIn = true
        }
    }

    private func beginPressRelease(at index: Int, nowPerfSec: Double) {
        guard index >= 0 && index < pressTracks.count && index < states.count else { return }
        pressTracks[index].isHighlighted = false
        pressTracks[index].pendingReleaseAtSec = nil
        pressTracks[index].scaleTarget = 1.0
        pressTracks[index].scaleMass = Self.pressOutMass
        pressTracks[index].scaleStiffness = Self.pressOutStiffness
        pressTracks[index].scaleDamping = Self.pressOutDamping
        pressTracks[index].fadeStartVal = states[index].pressFade
        pressTracks[index].fadeTargetVal = 0.0
        pressTracks[index].fadeStartSec = nowPerfSec
        pressTracks[index].fadeDurationSec = Self.pressOutFadeDuration
        pressTracks[index].fadeIsPressIn = false
    }

    /// 手指持续按住拖拽期间刷新交互时间戳，确保原版 3.0s 自动恢复倒计时严格在松手后开始
    func touchBrowsingInteraction(nowPerfSec: Double) {
        if isBrowsing {
            lastInteractionPerfSec = nowPerfSec
        }
    }

    func applyUserScroll(deltaY: Double, nowPerfSec: Double, direct: Bool = false) {
        if !isBrowsing {
            isBrowsing = true
            isTapTransition = false
            browseVelocityY = 0
        }
        lastInteractionPerfSec = nowPerfSec
        directBrowseOriginY = direct ? (directBrowseOriginY ?? browseOffsetY) : nil
        browseOffsetY = clampBrowseOffset(browseOffsetY + deltaY)
        browseVelocityY = direct ? 0 : deltaY * 5.2
    }

    func exitBrowsing(targetLineIdx: Int? = nil, isTap: Bool = false) {
        isBrowsing = false
        browseVelocityY = 0
        directBrowseOriginY = nil
        if let targetLineIdx {
            lastAnchorLineIndex = -1
            activeLineIndex = targetLineIdx
            isTapTransition = isTap
            tapTransitionTargetLine = isTap ? targetLineIdx : -1
        } else {
            isTapTransition = false
            tapTransitionTargetLine = -1
        }
    }

    /// 进度条拖动模式开关：拖动期间关闭行级联延迟、全行刚性同步平滑滚动，彻底消除跨句叠行乱跳
    func setScrubbing(_ scrubbing: Bool) {
        guard isScrubbing != scrubbing else { return }
        isScrubbing = scrubbing
        if scrubbing {
            isBrowsing = false
            isTapTransition = false
            tapTransitionTargetLine = -1
            pressedLineIndex = nil
            for i in states.indices {
                states[i].pressScale = 1.0
                states[i].pressScaleVel = 0.0
                states[i].pressFade = 0.0
            }
            for i in pressTracks.indices {
                pressTracks[i] = LinePressTrack()
            }
            browseVelocityY = 0
            directBrowseOriginY = nil
            scrubScrollOffsetY = browseOffsetY
        } else {
            lastAnchorLineIndex = activeLineIndex
            for i in states.indices {
                states[i].vy = 0
                states[i].delayedTargetY = states[i].targetY
            }
        }
    }

    func step(
        dtSec: Double,
        nowPerfSec: Double,
        activeLineIndex: Int,
        lineLayoutYs: [Double],
        config: EngineConfigModel,
        interludeFocus: MetalInterludeScrollFocus?,
        visibleTopY: Double? = nil,
        visibleBottomY: Double? = nil
    ) {
        let previousGapPx = interludeGapPx
        interludeGapPx = interludeFocus?.gapPx ?? 0
        if states.isEmpty || lineLayoutYs.isEmpty { return }

        let clampedDt = min(0.05, max(0.0005, dtSec))
        let anchorY = viewportHeight * anchorYRatio

        if isBrowsing && (nowPerfSec - lastInteractionPerfSec) > Self.browseAutoResumeSec {
            isBrowsing = false
            isTapTransition = false
            directBrowseOriginY = nil
            lastAnchorLineIndex = -1
        }
        let directBrowsing = (directBrowseOriginY != nil)

        let safeActive = max(0, min(lineLayoutYs.count - 1, activeLineIndex))
        let anchorChanged = (safeActive != lastAnchorLineIndex)
        self.activeLineIndex = safeActive
        if anchorChanged && isTapTransition && safeActive != tapTransitionTargetLine {
            // 后续正常自动换行到来时切回常规换行弹簧
            isTapTransition = false
            tapTransitionTargetLine = -1
        }

        let focusedScrollY = (interludeFocus?.docY ?? lineLayoutYs[safeActive]) - anchorY
        let count = min(states.count, lineLayoutYs.count)
        if pressTracks.count != states.count {
            pressTracks = Array(repeating: LinePressTrack(), count: states.count)
        }

        if isScrubbing {
            // 拖动进度条时由单一平滑滚动偏移刚性驱动全部歌词行：间距绝对恒定、零行间追尾重叠、120Hz 丝滑追随
            let scrubLerp = 1.0 - exp(-22.0 * clampedDt)
            scrubScrollOffsetY += (focusedScrollY - scrubScrollOffsetY) * scrubLerp
            if abs(focusedScrollY - scrubScrollOffsetY) < 0.05 {
                scrubScrollOffsetY = focusedScrollY
            }
            browseOffsetY = scrubScrollOffsetY
            lastAnchorLineIndex = safeActive

            for i in 0..<count {
                let y = lineLayoutYs[i] - scrubScrollOffsetY
                states[i].y = y
                states[i].vy = 0
                states[i].targetY = y
                states[i].delayedTargetY = y
                states[i].activateAtSec = nowPerfSec

                let lineDist = abs(i - safeActive)
                var targetBlur = 0.0
                var targetOpacity = 1.0
                var targetScale = 1.0
                if lineDist > 0 {
                    let profile = (i < safeActive) ? Self.sungLyricFocus : Self.upcomingLyricFocus
                    let focus = profile[min(lineDist, profile.count) - 1]
                    targetBlur = config.maxDofBlurPx * focus.blurFraction
                    targetOpacity = focus.opacity
                    targetScale = max(0.955, 1.0 - Double(lineDist) * 0.011)
                }
                let blurLerp = 1.0 - exp(-20.0 * clampedDt)
                let opLerp = 1.0 - exp(-18.0 * clampedDt)
                states[i].blur += (targetBlur - states[i].blur) * blurLerp
                states[i].opacity += (targetOpacity - states[i].opacity) * opLerp
                states[i].scale += (targetScale - states[i].scale) * opLerp
            }
            focusInitialized = true
            return
        }

        if !isBrowsing {
            browseOffsetY = focusedScrollY
        } else if abs(browseVelocityY) > 0.25 || previousGapPx != interludeGapPx {
            let inertia = abs(browseVelocityY) > 0.25 ? browseVelocityY * clampedDt : 0
            browseOffsetY = clampBrowseOffset(browseOffsetY + inertia)
            browseVelocityY *= exp(-9.0 * clampedDt)
        }

        let cascadeDelaySec = config.lineCascadeDelayMs * 0.001
        let k = config.springStiffness
        let c = config.springDamping

        // 原版 Apple Music 双向非对称级联波浪与屏幕外瞬跳（0x98e6b0 / 0x9952fc）：
        // - 按目标行在屏幕上的真实位移方向判定上下滚动（即使刚从自由滑词态退出也绝不判反）
        // - 仅在真实可视窗（避开顶部抬头与底部播控遮挡区）内统计首尾可见行，杜绝不可见行抢占前置延迟
        // - 点按歌词跳转（isTapTransition）时，被点行及前方让路行 0ms 立刻起动，尾随行跟进弹性波浪，彻底消除点按停顿感
        var snapFarJump = false
        var scrollDeltaY = 0.0
        var firstVisibleIdx = safeActive
        var lastVisibleIdx = safeActive
        let visTop = max(0.0, (visibleTopY ?? 0.0) - 36.0)
        let visBottom = min(viewportHeight, (visibleBottomY ?? viewportHeight) + 36.0)
        if !isBrowsing && anchorChanged {
            let targetDesiredY = lineLayoutYs[safeActive] - focusedScrollY
            let rawDeltaY = states[safeActive].y - targetDesiredY
            scrollDeltaY = abs(rawDeltaY) < 1.0 ? 0.0 : rawDeltaY
            let targetCurrentY = states[safeActive].y
            let targetIsOffscreen = (targetCurrentY < -140.0 || targetCurrentY > viewportHeight + 140.0)
            if targetIsOffscreen && abs(rawDeltaY) > viewportHeight * 1.6 {
                snapFarJump = true
            } else {
                var foundVisible = false
                for idx in 0..<count {
                    let sy = states[idx].y
                    if sy >= visTop && sy <= visBottom {
                        if !foundVisible {
                            firstVisibleIdx = idx
                            foundVisible = true
                        }
                        lastVisibleIdx = idx
                    }
                }
                if !foundVisible {
                    firstVisibleIdx = safeActive
                    lastVisibleIdx = safeActive
                }
            }
        }

        for i in 0..<count {
            let desiredY = isBrowsing
                ? (lineLayoutYs[i] - browseOffsetY)
                : (lineLayoutYs[i] - focusedScrollY)

            if directBrowsing {
                states[i].y += desiredY - states[i].targetY
            }
            states[i].targetY = desiredY

            if isBrowsing || snapFarJump {
                if snapFarJump {
                    states[i].y = desiredY
                    states[i].vy = 0
                }
                states[i].delayedTargetY = desiredY
                states[i].activateAtSec = nowPerfSec
            } else if anchorChanged {
                if isTapTransition {
                    // 点按跳转：被点行及前方让路行 0ms 立刻起动，无任何停顿与行间追尾碰撞；尾随行跟进紧致级联波浪
                    if scrollDeltaY < 0 {
                        if i >= safeActive {
                            states[i].activateAtSec = nowPerfSec
                        } else {
                            let trail = safeActive - i
                            states[i].activateAtSec = nowPerfSec + Double(min(trail, 8)) * min(cascadeDelaySec * 0.5, 0.014)
                        }
                    } else {
                        if i <= safeActive {
                            states[i].activateAtSec = nowPerfSec
                        } else {
                            let trail = i - safeActive
                            states[i].activateAtSec = nowPerfSec + Double(min(trail, 6)) * min(cascadeDelaySec, 0.022)
                        }
                    }
                } else if scrollDeltaY < 0 {
                    // 正常向上回跳：底部真实可见行率先启动，步长折半
                    let revRank = max(0, lastVisibleIdx - i)
                    let revOrder = max(0, revRank - 1)
                    states[i].activateAtSec = nowPerfSec + Double(min(revOrder, 10)) * (cascadeDelaySec * 0.5)
                } else {
                    // 正常向下换行：以真实可见顶行或当前活跃行为基准，避免顶部被遮挡行拖慢当前句起动
                    let anchorStart = max(firstVisibleIdx, safeActive - 1)
                    let rank = max(0, i - anchorStart)
                    let order = max(0, rank - 1)
                    states[i].activateAtSec = nowPerfSec + Double(min(order, 9)) * cascadeDelaySec
                }
            }

            if nowPerfSec >= states[i].activateAtSec {
                states[i].delayedTargetY = states[i].targetY
            }
        }

        if anchorChanged && !isBrowsing {
            lastAnchorLineIndex = safeActive
            lastFocusedScrollY = focusedScrollY
        } else if !isBrowsing {
            lastFocusedScrollY = focusedScrollY
        }

        let maxStep = 1.0 / 240.0
        let subSteps = max(1, Int(ceil(clampedDt / maxStep)))
        let h = clampedDt / Double(subSteps)

        let browseK = directBrowsing ? max(k * 10.0, 1800.0) : max(k * 1.6, 280.0)
        let browseC = 2.0 * sqrt(browseK) * 1.02

        let useTapSpring = (!isBrowsing && isTapTransition)
        let effMass = useTapSpring ? Self.tapScrollMass : 1.0
        let effK = isBrowsing ? browseK : (useTapSpring ? Self.tapScrollStiffness : k)
        let effC = isBrowsing ? browseC : (useTapSpring ? Self.tapScrollDamping : c)

        var anyTapLineMoving = false
        for i in 0..<count {
            var y = states[i].y
            var vy = states[i].vy
            let target = states[i].delayedTargetY

            for _ in 0..<subSteps {
                let accel = (effK * (target - y) - effC * vy) / effMass
                vy += accel * h
                y += vy * h
            }

            if abs(target - y) < 0.002 && abs(vy) < 0.01 {
                y = target
                vy = 0
            } else if useTapSpring {
                anyTapLineMoving = true
            }
            states[i].y = y
            states[i].vy = vy

            // 推进原版点按按压反馈：0.95× 弹簧 + 0.10s 滞后回弹 + 三次贝塞尔淡变
            stepPressFeedback(at: i, nowPerfSec: nowPerfSec, subSteps: subSteps, h: h)

            let lineDist = abs(i - safeActive)
            var targetBlur = 0.0
            var targetOpacity = 1.0
            var targetScale = 1.0

            if isBrowsing {
                targetOpacity = (i == safeActive) ? 1.0 : 0.78
            } else {
                if lineDist > 0 {
                    let profile = (i < safeActive) ? Self.sungLyricFocus : Self.upcomingLyricFocus
                    let focus = profile[min(lineDist, profile.count) - 1]
                    targetBlur = config.maxDofBlurPx * focus.blurFraction
                    targetOpacity = focus.opacity
                    targetScale = max(0.955, 1.0 - Double(lineDist) * 0.011)
                }
                if let interludeFocus {
                    let relative = i - interludeFocus.nextLineIndex
                    let profile = (relative < 0) ? Self.sungLyricFocus : Self.upcomingLyricFocus
                    let dist = relative < 0 ? -relative : (relative + 1)
                    let focus = profile[min(dist, profile.count) - 1]
                    let weight = interludeFocus.weight
                    targetBlur += (config.maxDofBlurPx * focus.blurFraction - targetBlur) * weight
                    targetOpacity += (focus.opacity - targetOpacity) * weight
                    targetScale += (max(0.955, 1.0 - Double(dist) * 0.011) - targetScale) * weight
                }
            }

            if !focusInitialized {
                states[i].blur = targetBlur
                states[i].opacity = targetOpacity
                states[i].scale = targetScale
                continue
            }

            let blurRate = isBrowsing ? 24.0 : (targetBlur < states[i].blur ? 16.0 : 8.5)
            let blurLerp = 1.0 - exp(-blurRate * clampedDt)
            let opLerp = 1.0 - exp(-(isBrowsing ? 14.0 : 9.0) * clampedDt)
            states[i].blur += (targetBlur - states[i].blur) * blurLerp
            states[i].opacity += (targetOpacity - states[i].opacity) * opLerp
            states[i].scale += (targetScale - states[i].scale) * opLerp
        }
        if useTapSpring && !anyTapLineMoving {
            // 仅在延迟启动也全部完成且所有行落稳后退出点按专属弹簧态
            let allActivated = (0..<count).allSatisfy { nowPerfSec >= states[$0].activateAtSec }
            if allActivated {
                isTapTransition = false
                tapTransitionTargetLine = -1
            }
        }
        focusInitialized = true
    }

    private func stepPressFeedback(at i: Int, nowPerfSec: Double, subSteps: Int, h: Double) {
        if let releaseAt = pressTracks[i].pendingReleaseAtSec, nowPerfSec >= releaseAt {
            beginPressRelease(at: i, nowPerfSec: nowPerfSec)
        }

        let tr = pressTracks[i]
        // 1. 按压缩放弹簧（按下 1/322/24，松手滞后 0.1s 走 2/300/50）
        var ps = states[i].pressScale
        var psv = states[i].pressScaleVel
        let pTarget = tr.scaleTarget
        if abs(pTarget - ps) > 1e-5 || abs(psv) > 1e-4 {
            let m = max(0.1, tr.scaleMass)
            let sk = tr.scaleStiffness
            let sc = tr.scaleDamping
            for _ in 0..<subSteps {
                let acc = (sk * (pTarget - ps) - sc * psv) / m
                psv += acc * h
                ps += psv * h
            }
            if abs(pTarget - ps) < 0.0002 && abs(psv) < 0.002 {
                ps = pTarget
                psv = 0
            }
            states[i].pressScale = ps
            states[i].pressScaleVel = psv
        }

        // 2. 按压底板/文字淡变与临时去模糊（按下 0.2s (0,0,0.55,1)；松手滞后 0.1s 走 0.3s (0.25,0.1,0.25,0.1)）
        if abs(states[i].pressFade - tr.fadeTargetVal) > 1e-4 || tr.pendingReleaseAtSec != nil {
            let elapsed = nowPerfSec - tr.fadeStartSec
            if elapsed >= tr.fadeDurationSec {
                states[i].pressFade = tr.fadeTargetVal
            } else if elapsed > 0 {
                let t = elapsed / max(0.001, tr.fadeDurationSec)
                let eased: Double = tr.fadeIsPressIn
                    ? Self.cubicBezierY(t: t, x1: 0.0, y1: 0.0, x2: 0.55, y2: 1.0)
                    : Self.cubicBezierY(t: t, x1: 0.25, y1: 0.1, x2: 0.25, y2: 0.1)
                states[i].pressFade = tr.fadeStartVal + (tr.fadeTargetVal - tr.fadeStartVal) * eased
            }
        }
    }

    /// 精确 1D 三次贝塞尔曲线求值（等价 UIKit UICubicTimingParameters）
    private static func cubicBezierY(t: Double, x1: Double, y1: Double, x2: Double, y2: Double) -> Double {
        let clampedT = min(1.0, max(0.0, t))
        if clampedT <= 0 { return 0 }
        if clampedT >= 1 { return 1 }
        let ax = 3.0 * x1 - 3.0 * x2 + 1.0
        let bx = 3.0 * x2 - 6.0 * x1
        let cx = 3.0 * x1
        var u = clampedT
        for _ in 0..<5 {
            let x = ((ax * u + bx) * u + cx) * u - clampedT
            let dx = (3.0 * ax * u + 2.0 * bx) * u + cx
            if abs(dx) < 1e-6 { break }
            u = min(1.0, max(0.0, u - x / dx))
        }
        let ay = 3.0 * y1 - 3.0 * y2 + 1.0
        let by = 3.0 * y2 - 6.0 * y1
        let cy = 3.0 * y1
        return min(1.0, max(0.0, ((ay * u + by) * u + cy) * u))
    }

    /// 判断弹簧是否仍有残余运动（用于暂停态智能降帧/休眠）
    var hasActiveMotion: Bool {
        if isBrowsing && abs(browseVelocityY) > 0.25 { return true }
        for i in states.indices {
            let st = states[i]
            if abs(st.targetY - st.y) > 0.08 || abs(st.vy) > 0.08 {
                return true
            }
            if abs(st.pressScale - 1.0) > 0.0005 || abs(st.pressScaleVel) > 0.005 || st.pressFade > 0.002 {
                return true
            }
            if i < pressTracks.count && pressTracks[i].pendingReleaseAtSec != nil {
                return true
            }
        }
        return false
    }
}

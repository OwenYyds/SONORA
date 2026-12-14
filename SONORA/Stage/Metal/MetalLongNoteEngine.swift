import Foundation
import NaturalLanguage

// MARK: - 连续扫光、长音分组与整词弹簧

// MARK: - 1. 连续扫光引擎（对齐 Apple Music 30pt 线性羽化 + 四档动态 featherFactor + 词间桥接）

struct MetalSweepWordMeta: Equatable {
    /// 所属逻辑词总字符数（对齐 Apple `Lyrics.Syllable.wordLength`）
    let wordLength: Int
    /// 是否为逻辑词内最后一个音节段（用于词间空格桥接与 Tier 3 判定）
    let isWordEnd: Bool
}

struct MetalSweepSpan {
    let rowIndex: Int
    let startTime: Double
    let endTime: Double
    let startX: Double
    let endX: Double
    let wordLength: Int
    let syllableTextCount: Int
    let hasNextSyllableInWord: Bool
    let isWordEnd: Bool
    let glyphCount: Int

    init(
        rowIndex: Int = 0,
        startTime: Double,
        endTime: Double,
        startX: Double,
        endX: Double,
        wordLength: Int = 1,
        syllableTextCount: Int = 1,
        hasNextSyllableInWord: Bool = false,
        isWordEnd: Bool = true,
        glyphCount: Int = 1
    ) {
        self.rowIndex = rowIndex
        self.startTime = startTime
        self.endTime = endTime
        self.startX = startX
        self.endX = endX
        self.wordLength = wordLength
        self.syllableTextCount = syllableTextCount
        self.hasNextSyllableInWord = hasNextSyllableInWord
        self.isWordEnd = isWordEnd
        self.glyphCount = max(1, glyphCount)
    }
}

struct MetalSweepAnchor: Equatable {
    let time: Double
    let x: Double
}

final class MetalSweepRun {
    let rowIndex: Int
    let startTime: Double
    var anchors: [MetalSweepAnchor]
    var frontX: Double

    init(rowIndex: Int, startTime: Double, anchors: [MetalSweepAnchor], frontX: Double) {
        self.rowIndex = rowIndex
        self.startTime = startTime
        self.anchors = anchors
        self.frontX = frontX
    }
}

final class MetalLyricSweep {
    let runs: [MetalSweepRun]
    let glyphRuns: [Int]
    let feather: Double
    let startTime: Double

    private static let maxJoinGapSec: Double = 0.12
    private static let maxJoinOverlapSec: Double = 0.04
    /// 超过 15ms 的短停顿在扫光锚点中保持原位，对齐 Apple 静音间隙驻留逻辑
    private static let holdGapEpsilonSec: Double = 0.015
    /// 起始/收尾微裕量（覆盖粗体字形左右 bearing 探出，确保起唱前 0% 亮、收尾后 100% 亮）
    private static let startPadPt: Double = 2.0
    private static let endPadPt: Double = 2.0

    init(runs: [MetalSweepRun], glyphRuns: [Int], feather: Double, startTime: Double) {
        self.runs = runs
        self.glyphRuns = glyphRuns
        self.feather = feather
        self.startTime = startTime
    }

    /// 对齐 Apple Music `Line.updateProgress` (0x958168..0x958498) 四档动态羽化系数：
    /// 1. 视觉行尾 / 长停顿前句段尾：1.0（满 30pt 羽化完全扫透）
    /// 2. 短词（wordLength ∈ 1...2）：0.5（+15pt）
    /// 3. 长词内的短音节（后继同词音节存在且 text.count < 3）：0.25（+7.5pt）
    /// 4. 长音节 / 长词尾音节（≥ 3 字符）：0.12（+3.6pt）
    static func featherFactor(
        isRunOrRowEnd: Bool,
        wordLength: Int,
        hasNextSyllableInWord: Bool,
        syllableTextCount: Int
    ) -> Double {
        if isRunOrRowEnd { return 1.0 }
        if wordLength > 0 && wordLength < 3 { return 0.5 }
        if hasNextSyllableInWord && syllableTextCount < 3 { return 0.25 }
        return 0.12
    }

    static func build(
        spans: [MetalSweepSpan],
        feather: Double = MetalLongNoteConstants.lyricSweepFeatherPt
    ) -> MetalLyricSweep {
        let effectiveFeather = max(1.0, feather)
        guard !spans.isEmpty else {
            return MetalLyricSweep(runs: [], glyphRuns: [], feather: effectiveFeather, startTime: .infinity)
        }

        // 先按视觉行边界、长停顿间隙（> 0.12s）与时间单调性切分独立 sweep run
        var runRanges: [Range<Int>] = []
        var runStart = 0
        for i in 1..<spans.count {
            let prev = spans[i - 1]
            let cur = spans[i]
            let gap = cur.startTime - prev.endTime
            let canJoin = cur.rowIndex == prev.rowIndex
                && gap <= maxJoinGapSec
                && gap >= -maxJoinOverlapSec
                && cur.startTime >= prev.startTime
                && cur.endTime >= prev.endTime
            if !canJoin {
                runRanges.append(runStart..<i)
                runStart = i
            }
        }
        runRanges.append(runStart..<spans.count)

        var runs: [MetalSweepRun] = []
        runs.reserveCapacity(runRanges.count)
        let totalGlyphs = spans.reduce(0) { $0 + $1.glyphCount }
        var glyphRuns: [Int] = []
        glyphRuns.reserveCapacity(totalGlyphs)
        var startTime = Double.infinity

        for range in runRanges {
            let first = spans[range.lowerBound]
            startTime = min(startTime, first.startTime)
            let initialX = first.startX - startPadPt
            var anchors: [MetalSweepAnchor] = [
                MetalSweepAnchor(time: first.startTime, x: initialX),
            ]
            var prevEndTime = first.startTime

            for idx in range {
                let span = spans[idx]
                let isLastInRun = (idx == range.upperBound - 1)
                let nextSpan: MetalSweepSpan? = isLastInRun ? nil : spans[idx + 1]

                if idx > range.lowerBound {
                    let gap = span.startTime - prevEndTime
                    if gap > holdGapEpsilonSec {
                        // 短停顿间隙保持扫光前缘原地驻留，不提前渗入下一个词
                        let holdX = anchors[anchors.count - 1].x
                        anchors.append(MetalSweepAnchor(time: span.startTime, x: holdX))
                    } else if gap < 0 {
                        // 极小时间重叠（-0.04s..0s）取中点平滑过渡，维持锚点时间单调递增
                        let midTime = (prevEndTime + span.startTime) * 0.5
                        let prevPrevTime = anchors.count >= 2 ? anchors[anchors.count - 2].time : -Double.infinity
                        if midTime > prevPrevTime {
                            anchors[anchors.count - 1] = MetalSweepAnchor(
                                time: midTime,
                                x: anchors[anchors.count - 1].x
                            )
                        }
                    }
                }

                let factor = featherFactor(
                    isRunOrRowEnd: isLastInRun,
                    wordLength: span.wordLength,
                    hasNextSyllableInWord: span.hasNextSyllableInWord,
                    syllableTextCount: span.syllableTextCount
                )
                // 对齐 Apple 0x9584d8..0x9586b8 / 0x958874：词尾且同行存在后继词时桥接至下一词 minX
                let targetX: Double
                if let next = nextSpan, span.isWordEnd {
                    targetX = max(span.endX, next.startX)
                } else {
                    targetX = span.endX
                }
                let rawEndX = targetX + effectiveFeather * factor + (isLastInRun ? endPadPt : 0.0)
                let lastAnchor = anchors[anchors.count - 1]
                let safeEndX = max(lastAnchor.x, rawEndX)
                let safeEndTime = span.endTime > lastAnchor.time + 1e-6
                    ? span.endTime
                    : (lastAnchor.time + 1e-4)

                anchors.append(MetalSweepAnchor(time: safeEndTime, x: safeEndX))
                prevEndTime = safeEndTime

                let runIdx = runs.count
                for _ in 0..<span.glyphCount {
                    glyphRuns.append(runIdx)
                }
            }

            runs.append(MetalSweepRun(
                rowIndex: first.rowIndex,
                startTime: first.startTime,
                anchors: anchors,
                frontX: initialX
            ))
        }

        return MetalLyricSweep(runs: runs, glyphRuns: glyphRuns, feather: effectiveFeather, startTime: startTime)
    }

    func update(nowSec: Double) {
        for run in runs {
            let anchors = run.anchors
            guard !anchors.isEmpty else { continue }
            var low = 0
            var high = anchors.count - 1
            if nowSec <= anchors[low].time {
                run.frontX = anchors[low].x
            } else if nowSec >= anchors[high].time {
                run.frontX = anchors[high].x
            } else {
                while high - low > 1 {
                    let mid = (low + high) >> 1
                    if anchors[mid].time <= nowSec { low = mid } else { high = mid }
                }
                let left = anchors[low]
                let right = anchors[high]
                let dt = right.time - left.time
                let progress = abs(dt) > 1e-9 ? (nowSec - left.time) / dt : 0
                run.frontX = left.x + (right.x - left.x) * progress
            }
        }
    }
}

// MARK: - 1.5 Apple 普通逐字/音节抬升与回落物理弹簧 (0x977910 / 0x9579d0 / 0x93a830)

/// 1:1 复现 `UISpringTimingParameters(mass: 1.0, stiffness: 14.0, damping: 7.0, initialVelocity: .zero)` 解析解：
/// - 固有角频率 ωn = √14 ≈ 3.7417 rad/s，阻尼比 ζ = 7 / (2√14) ≈ 0.9354，阻尼频率 ωd = √1.75 ≈ 1.3229 rad/s
/// - 与音节演唱时长完全解耦，且在切行失焦与进度条回退时复用同一物理弹簧平滑回落至 0pt
struct MetalOrdinaryLiftSpring: Equatable {
    private static let gamma: Double = MetalLongNoteConstants.ordinaryLiftDamping
        / (2.0 * MetalLongNoteConstants.ordinaryLiftMass)
    private static let omegaD: Double = sqrt(
        max(
            1e-9,
            MetalLongNoteConstants.ordinaryLiftStiffness / MetalLongNoteConstants.ordinaryLiftMass
                - gamma * gamma
        )
    )
    private static let settleThreshold: Double = 1e-4

    var value: Double = 0.0
    var velocity: Double = 0.0

    /// 静止阶跃解析响应（0 -> 1），便于测试与离线采样
    static func stepResponse(elapsed: Double) -> Double {
        guard elapsed > 0 else { return 0.0 }
        let decay = exp(-gamma * elapsed)
        let phase = omegaD * elapsed
        return 1.0 - decay * (cos(phase) + (gamma / omegaD) * sin(phase))
    }

    /// 精确解析推进 dt 秒至 target（0.0 回落 / 1.0 抬升），返回是否仍在运动
    @discardableResult
    mutating func step(target: Double, dt: Double) -> Bool {
        let e0 = value - target
        if abs(e0) <= Self.settleThreshold && abs(velocity) <= Self.settleThreshold {
            value = target
            velocity = 0.0
            return false
        }
        guard dt > 0 else { return true }
        let decay = exp(-Self.gamma * dt)
        let phase = Self.omegaD * dt
        let cosP = cos(phase)
        let sinP = sin(phase)
        let a = e0
        let b = (velocity + Self.gamma * e0) / Self.omegaD
        let nextError = decay * (a * cosP + b * sinP)
        let nextVelocity = decay * (
            (b * Self.omegaD - a * Self.gamma) * cosP
            - (a * Self.omegaD + b * Self.gamma) * sinP
        )
        if abs(nextError) <= Self.settleThreshold && abs(nextVelocity) <= Self.settleThreshold {
            value = target
            velocity = 0.0
            return false
        }
        value = target + nextError
        velocity = nextVelocity
        return true
    }

    mutating func reset() {
        value = 0.0
        velocity = 0.0
    }
}

// MARK: - 2. Apple 整词弹簧与轮廓外光时序 (SyncedLyricsLineView 1:1 对齐)

enum MetalWordSpring {
    /// Apple `Specs.syllableLift = 2.0 pt` (0x79300c)
    static let settledLiftPx = 2.0
    /// Apple `deglowTask` 退光弹簧参数：mass = 1.0, stiffness = 14.0, damping = 7.0 (0x95e8a8)
    private static let deglowStiffness = 14.0
    private static let deglowDamping = 7.0

    struct Timing {
        let duration: Double
        let stagger: Double
        let returnOffset: Double

        init(duration: Double, glyphCount: Int) {
            self.duration = duration
            // Apple 0x95c834 / 0x95c8e8 针对英文单词 (N >= 3) 设计；
            // 中文单字/双字 (N = 1, 2) 若直接除以 N 会导致 returnOffset = 2D / 1D 严重滞后，
            // 对分母兜底 max(3, N) 并收紧单字起势延迟，使单/双字与原版多字母词保持一致的唱完回落节奏
            let effectiveCount = Double(max(3, glyphCount))
            let average = duration / effectiveCount
            if glyphCount <= 1 {
                stagger = min(0.15, 0.25 * average)
            } else {
                stagger = min(0.4, 0.4 * average)
            }
            returnOffset = 2.0 * average
        }
    }

    struct Tuning {
        let scaleGain: Double
        let shiftGain: Double
        let liftAdjustment: Double
        /// Apple `min(D, 3.0)` 弹簧响应上限（默认 3.0s，直接对应 longNoteRiseSec）
        let maxResponseSec: Double
        /// 回落响应倍率（默认 1.0x = 与起势同弹簧 0x9564f8，直接对应 longNoteRecoverySec）
        let returnResponseScale: Double
        /// 唱后退光余韵倍率（默认 1.0x = 原版 stiffness=14, damping=7，直接对应 unitReleaseSec）
        let glowRecoveryScale: Double
        /// 轮廓高光强度（默认 0.65，Additive 叠亮；支持调参页 0.00...1.20 调节）
        let glowOpacityMax: Double
        /// 外光高斯半径 pt（默认 5.0 pt = Apple `glowRadius` 0x91861c）
        let glowRadiusPt: Double

        init(config: EngineConfigModel) {
            let baseGain = max(0.0, min(1.24, config.longNoteScale) - 1.0)
            scaleGain = baseGain * max(0.0, min(1.5, config.longNoteExpansionStrength))
            shiftGain = baseGain * max(0.0, min(1.5, config.longNoteShiftStrength))
            liftAdjustment = max(0.0, min(1.5, config.longNoteLiftStrength)) - 1.0
            maxResponseSec = max(0.5, min(5.0, config.longNoteRiseSec))
            returnResponseScale = max(0.25, min(3.0, config.longNoteRecoverySec))
            glowRecoveryScale = max(0.25, min(3.0, config.unitReleaseSec))
            glowOpacityMax = max(0.0, min(1.5, config.bloomIntensity))
            glowRadiusPt = max(0.5, min(16.0, config.bloomRadius))
        }
    }

    struct Pose {
        let expansion: Double
        let liftY: Double
    }

    private static func criticalStep(_ x: Double) -> Double {
        1.0 - (1.0 + x) * exp(-x)
    }

    static func sampleGlyph(
        timing: Timing,
        age: Double,
        index: Int,
        tuning: Tuning,
        emphasisFactor: Double = 1.0
    ) -> Pose {
        let elapsed = age - Double(index + 1) * timing.stagger
        guard elapsed > 0 else { return Pose(expansion: 0, liftY: 0) }

        // Apple 0x95c868 + 0x905f60: dampingRatio = 1.0, response = min(D, maxResponseSec)
        let response = max(1e-6, min(timing.duration, tuning.maxResponseSec))
        let riseOmega = 2.0 * .pi / response
        let lifted = criticalStep(elapsed * riseOmega)

        let rawExpansion: Double
        if elapsed <= timing.returnOffset {
            rawExpansion = lifted
        } else {
            // Apple 0x9564f8: 唱完后继续由回落弹簧自然收敛，切换点保持位置与速度连续
            let recoveryOmega = riseOmega / tuning.returnResponseScale
            let turn = timing.returnOffset * riseOmega
            let position = criticalStep(turn)
            let velocity = turn * exp(-turn) * riseOmega / recoveryOmega
            let release = (elapsed - timing.returnOffset) * recoveryOmega
            rawExpansion = (position + (velocity + position) * release) * exp(-release)
        }

        let expansion = rawExpansion * emphasisFactor
        let liftY = -settledLiftPx * (lifted + tuning.liftAdjustment * expansion)
        return Pose(expansion: expansion, liftY: liftY)
    }

    static func sampleGlow(
        timing: Timing,
        age: Double,
        tuning: Tuning,
        emphasisFactor: Double = 1.0
    ) -> Double {
        guard age > 0 else { return 0 }

        // Apple 0x95df6c: 词级外光以 dampingRatio = 1.0, response = min(D, 3.0) 渐亮；
        // B 方案下对光晕取 sqrt(emphasisFactor) (0.50 -> 1.0)，避免刚超阈值词光效过暗
        let response = max(1e-6, min(timing.duration, tuning.maxResponseSec))
        let omega = 2.0 * .pi / response
        let glowFactor = sqrt(max(0.0, emphasisFactor))
        let level = criticalStep(min(age, timing.duration) * omega) * glowFactor
        guard age > timing.duration else { return level }

        // Apple 0x95c7fc -> 0x95e8a8: 词唱完后等待 D 秒触发 deglowTask，以 k=14, c=7 阻尼退光至 0
        let release = (age - timing.duration) / tuning.glowRecoveryScale
        let halfDamping = deglowDamping * 0.5
        let frequency = sqrt(deglowStiffness - halfDamping * halfDamping)
        let recovery = exp(-halfDamping * release) *
            (cos(frequency * release) + halfDamping / frequency * sin(frequency * release))
        return level * max(0.0, recovery)
    }
}

// MARK: - 3. 长音识别与分组

final class MetalLongNoteUnit {
    let unitId: String
    let text: String
    let lang: MetalLangTag
    let startTime: Double
    let endTime: Double
    let duration: Double
    let requiredThreshold: Double
    let blockedByPhraseLength: Bool
    let isLongNote: Bool
    let emphasisFactor: Double
    let lyricCharCount: Int

    init(
        unitId: String,
        text: String,
        lang: MetalLangTag,
        startTime: Double,
        endTime: Double,
        duration: Double,
        requiredThreshold: Double,
        blockedByPhraseLength: Bool,
        isLongNote: Bool,
        emphasisFactor: Double = 1.0,
        lyricCharCount: Int
    ) {
        self.unitId = unitId
        self.text = text
        self.lang = lang
        self.startTime = startTime
        self.endTime = endTime
        self.duration = duration
        self.requiredThreshold = requiredThreshold
        self.blockedByPhraseLength = blockedByPhraseLength
        self.isLongNote = isLongNote
        self.emphasisFactor = isLongNote ? emphasisFactor : 0.0
        self.lyricCharCount = lyricCharCount
    }
}

struct MetalLongNoteGlyphRef {
    let unit: MetalLongNoteUnit
}

enum MetalLongNoteEngine {
    private static let punctuationSplitChars = Set("，。！？、；：,.!?;:·—…()（）[]【】\"\"''「」『』")
    private static let englishJoinerChars = Set("'’-")
    private static let zhTokenizerLock = NSLock()
    private static let zhWordTokenizer = NLTokenizer(unit: .word)

    private struct EffectSyllable {
        let id: String
        let text: String
        let startTime: Double
        let endTime: Double
        let lang: MetalLangTag
        var hasTrailingSpace: Bool
        let firstGlyph: Int
    }

    private static func glyphLanguage(_ glyph: String) -> MetalLangTag? {
        if MetalUnicode.containsHan(glyph) { return .zh }
        if MetalUnicode.containsLatinOrDigit(glyph) { return .en }
        if MetalUnicode.isPunctuationMarkOrFormatOnly(glyph) { return nil }
        return .other
    }

    private static func countLyricCharacters(_ syllables: [EffectSyllable]) -> [MetalLangTag: Int] {
        let text = syllables.map(\.text).joined().precomposedStringWithCanonicalMapping
        var counts: [MetalLangTag: Int] = [.zh: 0, .en: 0, .other: 0]
        for ch in text {
            if let lang = glyphLanguage(String(ch)) {
                counts[lang, default: 0] += 1
            }
        }
        return counts
    }

    private static func splitEffectSyllable(_ syllable: MetalLyricSyllable) -> [EffectSyllable] {
        let glyphs = Array(syllable.text)
        guard !glyphs.isEmpty else { return [] }
        var pieces: [EffectSyllable] = []
        let duration = max(0, syllable.endTime - syllable.startTime)
        var firstGlyph = 0
        var currentLang: MetalLangTag?

        func appendPiece(endGlyph: Int, hasTrailingSpace: Bool) {
            guard endGlyph > firstGlyph else { return }
            let slice = String(glyphs[firstGlyph..<endGlyph])
            let st = syllable.startTime + duration * Double(firstGlyph) / Double(glyphs.count)
            let et = endGlyph == glyphs.count
                ? syllable.endTime
                : (syllable.startTime + duration * Double(endGlyph) / Double(glyphs.count))
            pieces.append(EffectSyllable(
                id: syllable.id,
                text: slice,
                startTime: st,
                endTime: et,
                lang: currentLang ?? syllable.lang,
                hasTrailingSpace: hasTrailingSpace,
                firstGlyph: firstGlyph
            ))
        }

        for index in 0..<glyphs.count {
            let gStr = String(glyphs[index])
            if MetalUnicode.isWhitespaceOnly(gStr) {
                appendPiece(endGlyph: index, hasTrailingSpace: true)
                firstGlyph = index + 1
                currentLang = nil
                continue
            }
            let nextLang = glyphLanguage(gStr)
            if let cl = currentLang, let nl = nextLang, nl != cl {
                appendPiece(endGlyph: index, hasTrailingSpace: false)
                firstGlyph = index
            }
            currentLang = nextLang ?? currentLang
        }
        appendPiece(endGlyph: glyphs.count, hasTrailingSpace: syllable.hasTrailingSpace)
        return pieces
    }

    static func computeUnitThreshold(lang: MetalLangTag, charCount: Int, config: EngineConfigModel) -> Double {
        if lang == .zh {
            let n = max(1, charCount)
            return config.zhBaseDurationSec + Double(n - 1) * config.zhStepDurationSec
        }
        return config.enWordDurationSec
    }

    static func computeEmphasisFactor(
        lang: MetalLangTag,
        duration: Double,
        threshold: Double,
        config: EngineConfigModel
    ) -> Double {
        if lang == .zh {
            let ramp = max(1e-6, MetalLongNoteConstants.zhEmphasisDurationRampSec)
            let progress = max(0.0, min(1.0, (duration - config.zhBaseDurationSec) / ramp))
            let floor = MetalLongNoteConstants.zhEmphasisFloor
            return floor + (1.0 - floor) * progress
        }
        let ramp = max(1e-6, MetalLongNoteConstants.emphasisRampSec)
        let progress = max(0.0, min(1.0, (duration - threshold) / ramp))
        let floor = MetalLongNoteConstants.emphasisFloor
        return floor + (1.0 - floor) * progress
    }

    private static func isEnglishWordBoundaryChar(_ ch: Character) -> Bool {
        if englishJoinerChars.contains(ch) { return true }
        return MetalUnicode.containsLatinOrDigit(String(ch))
    }

    private static func isEnglishWordJoinerOnly(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { englishJoinerChars.contains($0) }
    }

    private static func canJoinEnglishSpans(_ left: EffectSyllable, _ right: EffectSyllable) -> Bool {
        // 对齐 Apple Music 空格分词路径：无空格英文多音节词不受 0.36s 间隔截断
        guard !left.hasTrailingSpace else { return false }
        guard let lastL = left.text.last, let firstR = right.text.first else { return false }
        return isEnglishWordBoundaryChar(lastL) && isEnglishWordBoundaryChar(firstR)
    }

    private static func containsSplitPunctuation(_ text: String) -> Bool {
        text.contains { punctuationSplitChars.contains($0) }
    }

    private static func groupEffectSyllables(_ syls: [EffectSyllable], mode: ZhTriggerMode) -> [[EffectSyllable]] {
        var groups: [[EffectSyllable]] = []
        var i = 0
        while i < syls.count {
            let cur = syls[i]

            if cur.lang == .en {
                let start = i
                i += 1
                while i < syls.count && canJoinEnglishSpans(syls[i - 1], syls[i]) {
                    let next = syls[i]
                    let after: EffectSyllable? = (i + 1 < syls.count) ? syls[i + 1] : nil
                    if isEnglishWordJoinerOnly(next.text) {
                        if after?.lang != .en || !canJoinEnglishSpans(next, after!) { break }
                    } else if next.lang != .en {
                        break
                    }
                    i += 1
                }
                groups.append(Array(syls[start..<i]))
                continue
            }

            if cur.lang != .zh || mode == .char {
                groups.append([cur])
                i += 1
                continue
            }

            let runStart = i
            while i + 1 < syls.count {
                let a = syls[i]
                let b = syls[i + 1]
                if b.lang != .zh { break }
                if containsSplitPunctuation(a.text) || containsSplitPunctuation(b.text) { break }
                if b.startTime - a.endTime > 0.36 { break }
                i += 1
            }
            let cjkRun = Array(syls[runStart...i])
            i += 1

            if mode == .unit {
                groups.append(cjkRun)
            } else {
                // 复用线程安全单例 NLTokenizer 做中文分词（对齐 Apple Music 0x9247a0）
                let joined = cjkRun.map(\.text).joined()

                var sylCharRanges: [(start: Int, end: Int, syl: EffectSyllable)] = []
                var pos = 0
                for s in cjkRun {
                    let len = s.text.count
                    sylCharRanges.append((pos, pos + len, s))
                    pos += len
                }

                var segEndOffsets: [Int] = []
                zhTokenizerLock.lock()
                zhWordTokenizer.string = joined
                zhWordTokenizer.setLanguage(.simplifiedChinese)
                zhWordTokenizer.enumerateTokens(in: joined.startIndex..<joined.endIndex) { range, _ in
                    let endOffset = joined.distance(from: joined.startIndex, to: range.upperBound)
                    segEndOffsets.append(endOffset)
                    return true
                }
                zhWordTokenizer.string = nil
                zhTokenizerLock.unlock()

                if !segEndOffsets.isEmpty {
                    var rangeIdx = 0
                    for segEnd in segEndOffsets {
                        var group: [EffectSyllable] = []
                        while rangeIdx < sylCharRanges.count && sylCharRanges[rangeIdx].start < segEnd {
                            group.append(sylCharRanges[rangeIdx].syl)
                            rangeIdx += 1
                        }
                        if !group.isEmpty { groups.append(group) }
                    }
                    while rangeIdx < sylCharRanges.count {
                        groups.append([sylCharRanges[rangeIdx].syl])
                        rangeIdx += 1
                    }
                } else {
                    groups.append(cjkRun)
                }
            }
        }
        return groups
    }

    /// 解析整行（含主唱与和声）的逻辑词长度与词尾标记，供扫光四档动态羽化与词间桥接使用
    static func resolveSweepWordInfo(line: MetalLyricLine) -> [String: [Int: MetalSweepWordMeta]] {
        var result: [String: [Int: MetalSweepWordMeta]] = [:]
        var syllables: [EffectSyllable] = []

        for span in line.syllables {
            if let lastIdx = syllables.indices.last,
               syllables[lastIdx].lang == .en,
               MetalUnicode.startsWithWhitespace(span.text) {
                syllables[lastIdx].hasTrailingSpace = true
            }
            syllables.append(contentsOf: splitEffectSyllable(span))
        }

        var phraseStart = 0
        for index in 0..<syllables.count {
            if !syllables[index].hasTrailingSpace && index < syllables.count - 1 { continue }
            let phrase = Array(syllables[phraseStart...index])
            for group in groupEffectSyllables(phrase, mode: .phrase) {
                let wordLength = group.reduce(0) { acc, syl in
                    let nonPunct = syl.text.reduce(0) { $0 + (MetalUnicode.isPunctuationMarkOrFormatOnly(String($1)) ? 0 : 1) }
                    return acc + (nonPunct > 0 ? nonPunct : syl.text.count)
                }
                for (gIdx, syl) in group.enumerated() {
                    let meta = MetalSweepWordMeta(
                        wordLength: max(1, wordLength),
                        isWordEnd: gIdx == group.count - 1
                    )
                    var map = result[syl.id] ?? [:]
                    let count = syl.text.count
                    for k in 0..<count {
                        map[syl.firstGlyph + k] = meta
                    }
                    result[syl.id] = map
                }
            }
            phraseStart = index + 1
        }
        return result
    }

    static func resolveLineLongNoteUnits(
        line: MetalLyricLine,
        config: EngineConfigModel
    ) -> (map: [String: [Int: MetalLongNoteGlyphRef]], list: [MetalLongNoteUnit]) {
        // 对齐 Apple Music (0x92f840)：和声行禁止自动触发长音强调，仅响应用户手动标注
        if line.role == .backing {
            return ([:], [])
        }
        var map: [String: [Int: MetalLongNoteGlyphRef]] = [:]
        var list: [MetalLongNoteUnit] = []
        var syllables: [EffectSyllable] = []

        for span in line.syllables {
            if let lastIdx = syllables.indices.last,
               syllables[lastIdx].lang == .en,
               MetalUnicode.startsWithWhitespace(span.text) {
                syllables[lastIdx].hasTrailingSpace = true
            }
            syllables.append(contentsOf: splitEffectSyllable(span))
        }

        var phraseStart = 0
        for index in 0..<syllables.count {
            if !syllables[index].hasTrailingSpace && index < syllables.count - 1 { continue }
            let phrase = Array(syllables[phraseStart...index])
            let phraseChars = countLyricCharacters(phrase)

            for group in groupEffectSyllables(phrase, mode: config.zhTriggerMode) {
                guard let first = group.first, let last = group.last else { continue }
                let lang = first.lang
                let startTime = first.startTime
                let endTime: Double = (lang == .en)
                    ? group.reduce(startTime) { max($0, $1.endTime) }
                    : last.endTime
                let duration = max(0, endTime - startTime)
                let lyricCharCount = countLyricCharacters(group)[lang] ?? 0
                let blocked = (phraseChars[lang] ?? 0) > MetalLongNoteConstants.characterLimit(for: lang)
                let requiredThreshold = computeUnitThreshold(lang: lang, charCount: lyricCharCount, config: config)
                let isLongNote = lyricCharCount > 0 && !blocked && duration >= requiredThreshold - 0.005
                let emphasisFactor = isLongNote
                    ? computeEmphasisFactor(lang: lang, duration: duration, threshold: requiredThreshold, config: config)
                    : 0.0

                let unit = MetalLongNoteUnit(
                    unitId: group.map { "\($0.id):\($0.firstGlyph)" }.joined(separator: "+"),
                    text: group.map(\.text).joined(),
                    lang: lang,
                    startTime: startTime,
                    endTime: endTime,
                    duration: duration,
                    requiredThreshold: requiredThreshold,
                    blockedByPhraseLength: blocked,
                    isLongNote: isLongNote,
                    emphasisFactor: emphasisFactor,
                    lyricCharCount: lyricCharCount
                )
                list.append(unit)
                if !isLongNote { continue }

                for syl in group {
                    var glyphs = map[syl.id] ?? [:]
                    let count = syl.text.count
                    for k in 0..<count {
                        glyphs[syl.firstGlyph + k] = MetalLongNoteGlyphRef(unit: unit)
                    }
                    map[syl.id] = glyphs
                }
            }
            phraseStart = index + 1
        }
        return (map, list)
    }
}

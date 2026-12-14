import Foundation
import Metal
import MetalKit
import QuartzCore
import simd
import UIKit

// MARK: - 原生 Metal 120Hz 歌词渲染引擎（1:1 翻译自 src/renderer/LyricEngineGL.ts + Apple Music 真实封面流体背景）

private struct MetalFluidUniforms {
    var fb0: SIMD4<Float>
    var fb1: SIMD4<Float>
    var fb2: SIMD4<Float>
    var fb3: SIMD4<Float>
    var resolution: SIMD2<Float>
    var time: Float
    var transitionMix: Float
    var scrimStrength: Float
    var bgSaturation: Float
    var bgContrast: Float
    var hasArtwork: Float
    var lyricsMode: Float
    var pad0: Float = 0
    var pad1: Float = 0
    var pad2: Float = 0
}

private struct MetalBackdropKawaseUniforms {
    var halfPixel: SIMD2<Float>
    var offset: Float
    var pad: Float = 0
}

private struct MetalGlyphUniforms {
    var viewport: SIMD2<Float>
    var perspectiveDistance: Float
    var pad: Float = 0
    var edgeMask: SIMD4<Float>
}

private struct MetalGlowBlurUniforms {
    var stepUv: SIMD2<Float>
    var pad: SIMD2<Float> = .zero
}

private struct MetalBloomCompositeUniforms {
    var edgeMask: SIMD4<Float>
    var highlightColor: SIMD4<Float>
    var intensity: Float
    var tintMix: Float
    var pad: SIMD2<Float> = .zero
}

private struct MetalGlyphInstance {
    var rect: SIMD4<Float>
    var uvRect: SIMD4<Float>
    var anim: SIMD4<Float>
    var sweep: SIMD4<Float>
    var perspective: SIMD4<Float>
}

final class MetalLyricRenderer {
    // MARK: - 排版内部结构

    private struct LaidOutNoteGlyph {
        let startTime: Double
        let timing: MetalWordSpring.Timing
        let index: Int
        let stretchOffset: Double
        let emphasisFactor: Double
    }

    private struct OrdinaryLiftUnit {
        let startTime: Double
        var spring = MetalOrdinaryLiftSpring()
    }

    private final class LaidOutChar {
        let char: String
        let han: Bool
        var offsetX: Double
        var advance: Double
        let startTime: Double
        let endTime: Double
        let indexInSyllable: Int
        var ordinaryLiftUnitIndex: Int
        var longNote: LaidOutNoteGlyph?

        init(
            char: String,
            han: Bool,
            offsetX: Double,
            advance: Double,
            startTime: Double,
            endTime: Double,
            indexInSyllable: Int,
            ordinaryLiftUnitIndex: Int = -1
        ) {
            self.char = char
            self.han = han
            self.offsetX = offsetX
            self.advance = advance
            self.startTime = startTime
            self.endTime = endTime
            self.indexInSyllable = indexInSyllable
            self.ordinaryLiftUnitIndex = ordinaryLiftUnitIndex
        }

        func copyWithOffset(_ newOffset: Double) -> LaidOutChar {
            LaidOutChar(
                char: char,
                han: han,
                offsetX: newOffset,
                advance: advance,
                startTime: startTime,
                endTime: endTime,
                indexInSyllable: indexInSyllable,
                ordinaryLiftUnitIndex: ordinaryLiftUnitIndex
            )
        }
    }

    private final class LaidOutSyllable {
        let syl: MetalLyricSyllable
        let x: Double
        let rowY: Double
        let sweepOffsetX: Double
        let sweepGlyphOffset: Int
        let width: Double
        let spaceWidth: Double
        let chars: [LaidOutChar]

        init(
            syl: MetalLyricSyllable,
            x: Double,
            rowY: Double,
            sweepOffsetX: Double,
            sweepGlyphOffset: Int,
            width: Double,
            spaceWidth: Double,
            chars: [LaidOutChar]
        ) {
            self.syl = syl
            self.x = x
            self.rowY = rowY
            self.sweepOffsetX = sweepOffsetX
            self.sweepGlyphOffset = sweepGlyphOffset
            self.width = width
            self.spaceWidth = spaceWidth
            self.chars = chars
        }
    }

    private final class MeasuredLyricSpan {
        let syl: MetalLyricSyllable
        var width: Double
        var trailSpace: Double
        var chars: [LaidOutChar]
        var leadTracking: Double = 0

        init(syl: MetalLyricSyllable, width: Double, trailSpace: Double, chars: [LaidOutChar]) {
            self.syl = syl
            self.width = width
            self.trailSpace = trailSpace
            self.chars = chars
        }
    }

    private struct LyricWrapGroup {
        let englishWord: Bool
        var items: [MeasuredLyricSpan]
    }

    private struct LyricRow {
        var items: [MeasuredLyricSpan]
        var totalWidth: Double
    }

    private struct LaidOutTransChar {
        let char: String
        let x: Double
        let y: Double
    }

    private final class LaidOutLine {
        let line: MetalLyricLine
        let fontSize: Double
        let fontWeight: Int
        let lineHeight: Double
        let isBacking: Bool
        let isRightAligned: Bool
        let docY: Double
        let height: Double
        let vocalStartSec: Double
        let vocalEndSec: Double
        let syllables: [LaidOutSyllable]
        let sweep: MetalLyricSweep
        var ordinaryLiftUnits: [OrdinaryLiftUnit]
        var hasActiveOrdinaryLift: Bool = false
        var longNoteLiftReturnSpring = MetalOrdinaryLiftSpring()
        var wasLineSelectedForLift: Bool = false
        let transFontSize: Double
        let transChars: [LaidOutTransChar]
        var unitList: [MetalLongNoteUnit] = []

        init(
            line: MetalLyricLine,
            fontSize: Double,
            fontWeight: Int,
            lineHeight: Double,
            isBacking: Bool,
            isRightAligned: Bool,
            docY: Double,
            height: Double,
            vocalStartSec: Double,
            vocalEndSec: Double,
            syllables: [LaidOutSyllable],
            sweep: MetalLyricSweep,
            ordinaryLiftUnits: [OrdinaryLiftUnit],
            transFontSize: Double,
            transChars: [LaidOutTransChar],
            unitList: [MetalLongNoteUnit]
        ) {
            self.line = line
            self.fontSize = fontSize
            self.fontWeight = fontWeight
            self.lineHeight = lineHeight
            self.isBacking = isBacking
            self.isRightAligned = isRightAligned
            self.docY = docY
            self.height = height
            self.vocalStartSec = vocalStartSec
            self.vocalEndSec = vocalEndSec
            self.syllables = syllables
            self.sweep = sweep
            self.ordinaryLiftUnits = ordinaryLiftUnits
            self.transFontSize = transFontSize
            self.transChars = transChars
            self.unitList = unitList
        }
    }

    struct Interlude {
        let previousLineIndex: Int
        let nextLineIndex: Int
        let showStart: Double
        let showEnd: Double
    }

    struct PlaybackLyricLayout {
        var lineYs: [Double]
        var interlude: Interlude?
        var focus: MetalInterludeScrollFocus?
    }

    // MARK: - 常量

    private static let maxInstances = 4096
    private static let dofPxPerLevel: Double = 2.4
    private static let edgeBlurMargin: Double = 0.08
    private static let minEdgeFadeSpan: Double = 0.0001
    private static let vocalFocusLeadSec: Double = 0.12
    private static let vocalFocusReleaseSec: Double = 0.22
    private static let interludeOpenSec: Double = 0.46
    private static let interludeCloseSec: Double = 0.48
    private static let interludeExitLeadSec: Double = 0.34
    private static let interludeFocusReleaseSec: Double = 0.55
    private static let mobileFluidInterval: Double = 1.0 / 30.0
    private static let bloomEmissiveScale: Double = 1.0
    private static let mobileEnglishTrackingEm: Double = 0.014
    private static let glyphPerspectiveDistance = 420.0

    private static let closingPunctuationSet = Set(",.;:!?%…，。；：！？、）】》」』”’")
    private static let englishWrapWordRegex = try? NSRegularExpression(
        pattern: "[\\p{Script=Latin}\\p{Decimal_Number}][\\p{Script=Latin}\\p{Decimal_Number}\\p{Mark}]*(?:['’\\u2010\\u2011-][\\p{Script=Latin}\\p{Decimal_Number}][\\p{Script=Latin}\\p{Decimal_Number}\\p{Mark}]*)*",
        options: []
    )

    // MARK: - Metal 管线资源

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let measurer = MetalTextMeasurer()
    private let atlas: MetalGlyphAtlas

    private let fluidPipeline: MTLRenderPipelineState
    private let fluidCompositePipeline: MTLRenderPipelineState
    private let glyphMainPipeline: MTLRenderPipelineState
    private let glyphEmissivePipeline: MTLRenderPipelineState
    private let kawaseDownPipeline: MTLRenderPipelineState
    private let kawaseUpPipeline: MTLRenderPipelineState
    private let glowBlurPipeline: MTLRenderPipelineState
    private let bloomCompositePipeline: MTLRenderPipelineState

    private let linearSampler: MTLSamplerState
    private let sharpAtlasSampler: MTLSamplerState

    // 三缓冲实例 Buffer（彻底避免 120Hz CPU/GPU 写读争用）
    private var mainInstanceBuffers: [MTLBuffer] = []
    private var emissiveInstanceBuffers: [MTLBuffer] = []
    private var bufferRingIndex: Int = 0
    private let inflightSemaphore = DispatchSemaphore(value: 3)

    // 离屏纹理：原版 Apple Music 风格真实封面流光缓存 + 4 级 Dual-Kawase 重度模糊金字塔 + 光学辉光
    /// 是否绘制流体背景（我们的播放页用模糊封面做背景，这里关掉以保持透明）
    var drawsBackdrop: Bool = true
    private var fluidTarget: MTLTexture?
    private var fluidBlurPyr: [MTLTexture] = []
    private var fluidDirty: Bool = true
    private var lastFluidTime: Double = -.infinity
    private var lastFluidMix: Float = -1.0
    private var lastFluidScrim: Double = .nan
    private var lastFluidSaturation: Double = .nan
    private var lastFluidContrast: Double = .nan

    // 真实专辑封面共享纹理与切歌 crossfade 状态（CPU 写入 .shared 零后台 GPU 提交）
    private let fallbackArtTex: MTLTexture
    private var sourceArtworkTex: MTLTexture?
    private var destArtworkTex: MTLTexture?
    private var artworkTransitionMix: Float = 1.0
    private var hasArtworkTexture: Bool = false
    private var lastArtworkImageRef: ObjectIdentifier?

    // 背景时间推进与封面⇄歌词平滑淡入状态
    private var backdropTimeSec: Double = 0.0
    private var lyricsLayerAlpha: Float = 0.0
    private var targetLyricsLayerVisible: Bool = false

    private var emissiveTarget: MTLTexture?
    private var glowBlurTempTarget: MTLTexture?
    private var glowBlurTarget: MTLTexture?

    // 调色板平滑过渡状态
    private var currentColors: [SIMD3<Float>] = MetalExtractedPalette.fallback.colors
    private var targetColors: [SIMD3<Float>] = MetalExtractedPalette.fallback.colors
    private var currentHighlight: SIMD3<Float> = MetalExtractedPalette.fallback.highlightColor
    private var targetHighlight: SIMD3<Float> = MetalExtractedPalette.fallback.highlightColor

    // 视口与排版状态
    private var cssWidth: Double = 402
    private var cssHeight: Double = 874
    private var fbWidth: Int = 804
    private var fbHeight: Int = 1748
    private var stageLayout = MetalStageLayout()
    /// 主歌词是否居中排版（Apple Music 中文歌词居中）
    var centersLines: Bool = true
    private var contentLeftPx: Double = 0
    private var contentWidthPx: Double = 402

    private var paddingX: Double {
        if stageLayout.mobileTypography {
            return min(32.0, contentWidthPx * 0.08)
        }
        return min(max(22.0, contentWidthPx * 0.072), contentWidthPx * 0.25)
    }

    private(set) var lines: [MetalLyricLine] = []
    private var laidOut: [LaidOutLine] = []
    private var interludes: [Interlude] = []
    private(set) var lineDocYs: [Double] = []
    private var interludeLineYs: [Double] = []
    private var layoutTimeSec: Double = .nan
    private var cachedPlaybackLayout = PlaybackLyricLayout(lineYs: [], interlude: nil, focus: nil)
    private(set) var totalContentHeight: Double = 0
    var firstLineDocY: Double { laidOut.first?.docY ?? 12.0 }
    var actualContentBottom: Double { laidOut.last.map { $0.docY + $0.height } ?? 0.0 }

    private var cachedLongNoteSig: String = ""
    private var cachedManualGlowVersion: Int = -1
    private var manualGlowGlyphs: [ObjectIdentifier: MetalManualGlowMarkState] = [:]


    // MARK: - Init

    init(device: MTLDevice, colorPixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else {
            throw NSError(domain: "MetalLyricRenderer", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法创建 MTLCommandQueue"])
        }
        self.commandQueue = queue

        let library = try MetalLyricShaderLibrary.makeLibrary(device: device)

        func makePipeline(
            vertex: String,
            fragment: String,
            pixelFormat: MTLPixelFormat,
            blendMode: Int // 0=none, 1=premultipliedAlpha, 2=additive, 3=max
        ) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: vertex)
            desc.fragmentFunction = library.makeFunction(name: fragment)
            desc.colorAttachments[0].pixelFormat = pixelFormat
            if blendMode == 1 {
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .add
                desc.colorAttachments[0].alphaBlendOperation = .add
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            } else if blendMode == 2 {
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .add
                desc.colorAttachments[0].alphaBlendOperation = .add
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .one
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .one
            } else if blendMode == 3 {
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .max
                desc.colorAttachments[0].alphaBlendOperation = .max
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .one
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .one
            }
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        self.fluidPipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "fluidFragment", pixelFormat: .rgba8Unorm, blendMode: 0)
        self.fluidCompositePipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "fluidCompositeFragment", pixelFormat: colorPixelFormat, blendMode: 0)
        self.kawaseDownPipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "kawaseDownFragment", pixelFormat: .rgba8Unorm, blendMode: 0)
        self.kawaseUpPipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "kawaseUpFragment", pixelFormat: .rgba8Unorm, blendMode: 0)
        self.glowBlurPipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "glowGaussianBlurFragment", pixelFormat: .r8Unorm, blendMode: 0)
        self.bloomCompositePipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "bloomCompositeFragment", pixelFormat: colorPixelFormat, blendMode: 2)
        self.glyphMainPipeline = try makePipeline(vertex: "glyphVertex", fragment: "glyphFragment", pixelFormat: colorPixelFormat, blendMode: 1)
        self.glyphEmissivePipeline = try makePipeline(vertex: "glyphVertex", fragment: "glyphFragment", pixelFormat: .r8Unorm, blendMode: 3)

        let linDesc = MTLSamplerDescriptor()
        linDesc.minFilter = .linear
        linDesc.magFilter = .linear
        linDesc.mipFilter = .notMipmapped
        linDesc.sAddressMode = .clampToEdge
        linDesc.tAddressMode = .clampToEdge
        guard let linSampler = device.makeSamplerState(descriptor: linDesc) else {
            throw NSError(domain: "MetalLyricRenderer", code: -2)
        }
        self.linearSampler = linSampler

        let sharpDesc = MTLSamplerDescriptor()
        sharpDesc.minFilter = .linear
        sharpDesc.magFilter = .linear
        sharpDesc.mipFilter = .linear
        sharpDesc.sAddressMode = .clampToEdge
        sharpDesc.tAddressMode = .clampToEdge
        guard let shSampler = device.makeSamplerState(descriptor: sharpDesc) else {
            throw NSError(domain: "MetalLyricRenderer", code: -3)
        }
        self.sharpAtlasSampler = shSampler

        self.atlas = MetalGlyphAtlas(
            device: device,
            commandQueue: queue,
            downPipeline: kawaseDownPipeline,
            upPipeline: kawaseUpPipeline,
            linearSampler: linSampler,
            measurer: measurer
        )

        let bufBytes = Self.maxInstances * MemoryLayout<MetalGlyphInstance>.stride
        for _ in 0..<3 {
            guard let mBuf = device.makeBuffer(length: bufBytes, options: .storageModeShared),
                  let eBuf = device.makeBuffer(length: bufBytes, options: .storageModeShared) else {
                throw NSError(domain: "MetalLyricRenderer", code: -4)
            }
            mainInstanceBuffers.append(mBuf)
            emissiveInstanceBuffers.append(eBuf)
        }

        let fbArtDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 2,
            height: 2,
            mipmapped: false
        )
        fbArtDesc.usage = [.shaderRead]
        fbArtDesc.storageMode = .shared
        guard let fbArt = device.makeTexture(descriptor: fbArtDesc) else {
            throw NSError(domain: "MetalLyricRenderer", code: -5)
        }
        var fbPixels: [UInt8] = [
            24, 30, 48, 255,  32, 42, 66, 255,
            18, 22, 38, 255,  28, 26, 52, 255,
        ]
        fbArt.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &fbPixels, bytesPerRow: 8)
        self.fallbackArtTex = fbArt
    }

    // MARK: - 公开状态更新接口

    func setPalette(_ palette: MetalExtractedPalette, immediate: Bool = false) {
        fluidDirty = true
        targetColors = palette.colors
        targetHighlight = palette.highlightColor
        if immediate {
            currentColors = palette.colors
            currentHighlight = palette.highlightColor
        }
    }

    /// 更新真实专辑封面纹理（切歌时自动执行原版同款平滑 crossfade；仅 CPU 写入 .shared 内存，退后台 100% 安全）
    func setArtworkImage(_ image: UIImage?, immediate: Bool = false) {
        guard let image else {
            if hasArtworkTexture {
                hasArtworkTexture = false
                sourceArtworkTex = nil
                destArtworkTex = nil
                artworkTransitionMix = 1.0
                lastArtworkImageRef = nil
                fluidDirty = true
            }
            return
        }
        let imgRef = ObjectIdentifier(image)
        if lastArtworkImageRef == imgRef && hasArtworkTexture {
            return
        }
        guard let newTex = makeArtworkTexture(from: image) else { return }
        lastArtworkImageRef = imgRef
        if immediate || !hasArtworkTexture || destArtworkTex == nil {
            sourceArtworkTex = newTex
            destArtworkTex = newTex
            artworkTransitionMix = 1.0
        } else {
            sourceArtworkTex = destArtworkTex
            destArtworkTex = newTex
            artworkTransitionMix = 0.0
        }
        hasArtworkTexture = true
        fluidDirty = true
    }

    private func makeArtworkTexture(from image: UIImage) -> MTLTexture? {
        let side = 128
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        if let cg = image.cgImage {
            // CoreGraphics CGContext 默认左下原点，翻转 Y 以对齐 Metal Top-Left UV 坐标系
            ctx.translateBy(x: 0, y: CGFloat(side))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(cg, in: rect)
        } else {
            UIGraphicsPushContext(ctx)
            image.draw(in: rect)
            UIGraphicsPopContext()
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: side,
            height: side,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(
            region: MTLRegionMake2D(0, 0, side, side),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: side * 4
        )
        return tex
    }

    /// 回到前台时失效所有 GPU 离线预烘焙/缓存目标（3 级景深模糊 + 流光缓存），在首个前台活动渲染帧重新烘焙，杜绝后台花屏
    func handleForegroundResume() {
        atlas.invalidateBlurTextures()
        fluidDirty = true
    }

    var isPaletteTransitioning: Bool {
        if artworkTransitionMix < 0.998 { return true }
        let targetLyricA: Float = targetLyricsLayerVisible ? 1.0 : 0.0
        if abs(lyricsLayerAlpha - targetLyricA) > 0.004 { return true }
        for i in 0..<6 {
            if simd_length_squared(targetColors[i] - currentColors[i]) > 1e-6 { return true }
        }
        return simd_length_squared(targetHighlight - currentHighlight) > 1e-6
    }

    var isShowingLyricsContent: Bool {
        targetLyricsLayerVisible || lyricsLayerAlpha > 0.003
    }

    func setStageLayout(_ layout: MetalStageLayout, config: EngineConfigModel) -> Bool {
        let prevLeft = contentLeftPx
        let prevWidth = contentWidthPx
        let prevWidescreen = stageLayout.widescreen
        let prevMobile = stageLayout.mobileTypography
        let prevTrans = stageLayout.showTranslation

        stageLayout = layout
        updateContentBounds()

        let changed = prevLeft != contentLeftPx
            || prevWidth != contentWidthPx
            || prevWidescreen != layout.widescreen
            || prevMobile != layout.mobileTypography
            || prevTrans != layout.showTranslation
        if changed && !lines.isEmpty {
            relayout(config: config)
        }
        return changed
    }

    /// 零重排更新上下柔化边罩（供 120Hz 播控显隐弹簧动画逐帧平滑延展/收缩底部歌词区域）
    func updateEdgeMask(edgeTopStart: Double?, edgeTopSolid: Double?, edgeBotSolid: Double?, edgeBotEnd: Double?) {
        stageLayout.edgeTopStart = edgeTopStart
        stageLayout.edgeTopSolid = edgeTopSolid
        stageLayout.edgeBotSolid = edgeBotSolid
        stageLayout.edgeBotEnd = edgeBotEnd
    }

    private func updateContentBounds() {
        let left = stageLayout.contentLeftPx
        let width = stageLayout.contentWidthPx
        contentLeftPx = max(0, min(cssWidth, left.isFinite ? left : 0))
        let avail = cssWidth - contentLeftPx
        contentWidthPx = max(0, min(avail, width.isFinite ? width : avail))
    }

    @discardableResult
    func resize(cssWidth: Double, cssHeight: Double, drawableWidth: Int, drawableHeight: Int, config: EngineConfigModel) -> Bool {
        let w = max(240, cssWidth)
        let h = max(320, cssHeight)
        let fbW = max(2, drawableWidth)
        let fbH = max(2, drawableHeight)

        let layoutChanged = abs(w - self.cssWidth) > 0.5 || abs(h - self.cssHeight) > 0.5
        let fbChanged = fbW != self.fbWidth || fbH != self.fbHeight || emissiveTarget == nil
        if !layoutChanged && !fbChanged { return false }

        self.cssWidth = w
        self.cssHeight = h
        self.fbWidth = fbW
        self.fbHeight = fbH
        updateContentBounds()

        if fbChanged {
            resizeFluidTarget()
            rebuildBloomTargets(
                emW: max(4, Int(round(w * Self.bloomEmissiveScale))),
                emH: max(4, Int(round(h * Self.bloomEmissiveScale)))
            )
        }
        if layoutChanged && !lines.isEmpty {
            relayout(config: config)
        }
        return true
    }

    func setLines(_ lines: [MetalLyricLine], config: EngineConfigModel, manualGlowGlyphs: [ObjectIdentifier: MetalManualGlowMarkState], manualGlowVersion: Int) {
        self.lines = lines
        self.manualGlowGlyphs = manualGlowGlyphs
        self.cachedManualGlowVersion = manualGlowVersion
        relayout(config: config)
    }

    func syncLongNoteConfig(_ config: EngineConfigModel, manualGlowGlyphs: [ObjectIdentifier: MetalManualGlowMarkState], manualGlowVersion: Int) {
        let sig = longNoteLayoutSignature(config)
        if sig == cachedLongNoteSig && manualGlowVersion == cachedManualGlowVersion { return }
        cachedLongNoteSig = sig
        cachedManualGlowVersion = manualGlowVersion
        self.manualGlowGlyphs = manualGlowGlyphs
        for item in laidOut {
            let resolved = MetalLongNoteEngine.resolveLineLongNoteUnits(line: item.line, config: config)
            layoutLongNotes(syllables: item.syllables, glyphsBySyllable: resolved.map, manualGlyphs: manualGlowGlyphs)
            item.unitList = resolved.list
        }
    }

    // MARK: - 离屏 RenderTarget 管理

    private func makeRenderTexture(width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(2, width),
            height: max(2, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    private func resizeFluidTarget() {
        let shortEdge = Double(min(fbWidth, fbHeight))
        let longEdge = Double(max(fbWidth, fbHeight))
        let scale = min(1.0, min(168.0 / max(1, shortEdge), 336.0 / max(1, longEdge)))
        let w = max(16, Int(round(Double(fbWidth) * scale)))
        let h = max(16, Int(round(Double(fbHeight) * scale)))
        fluidDirty = true
        if fluidTarget?.width == w && fluidTarget?.height == h && fluidBlurPyr.count == 4 { return }
        fluidTarget = makeRenderTexture(width: w, height: h)
        var pyr: [MTLTexture] = []
        var pw = w
        var ph = h
        for _ in 0..<4 {
            pw = max(4, pw / 2)
            ph = max(4, ph / 2)
            if let tex = makeRenderTexture(width: pw, height: ph) {
                pyr.append(tex)
            }
        }
        fluidBlurPyr = pyr
    }

    private func rebuildBloomTargets(emW: Int, emH: Int) {
        emissiveTarget = makeRenderTexture(width: emW, height: emH, pixelFormat: .r8Unorm)
        glowBlurTempTarget = makeRenderTexture(width: emW, height: emH, pixelFormat: .r8Unorm)
        glowBlurTarget = makeRenderTexture(width: emW, height: emH, pixelFormat: .r8Unorm)
    }

    // MARK: - 排版与换行（1:1 对齐 LyricEngineGL.relayout）

    private func longNoteLayoutSignature(_ config: EngineConfigModel) -> String {
        String(
            format: "%@|%.3f|%.3f|%.3f",
            config.zhTriggerMode.rawValue,
            config.zhBaseDurationSec,
            config.zhStepDurationSec,
            config.enWordDurationSec
        )
    }

    private func sliceMeasuredSpan(_ span: MeasuredLyricSpan, start: Int, end: Int) -> MeasuredLyricSpan {
        if start == 0 && end == span.chars.count { return span }
        let offset = span.chars[start].offsetX
        let nextOffset = end < span.chars.count ? span.chars[end].offsetX : span.width
        let slicedChars = span.chars[start..<end].map { $0.copyWithOffset($0.offsetX - offset) }
        return MeasuredLyricSpan(
            syl: span.syl,
            width: nextOffset - offset,
            trailSpace: end == span.chars.count ? span.trailSpace : 0,
            chars: slicedChars
        )
    }

    private func groupLyricsForWrap(_ spans: [MeasuredLyricSpan]) -> [LyricWrapGroup] {
        let text = spans.map { $0.syl.text + ($0.syl.hasTrailingSpace ? " " : "") }.joined()
        guard let regex = Self.englishWrapWordRegex else {
            return spans.map { LyricWrapGroup(englishWord: false, items: [$0]) }
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty {
            return spans.map { LyricWrapGroup(englishWord: false, items: [$0]) }
        }
        let words: [(start: Int, end: Int)] = matches.map { ($0.range.location, $0.range.location + $0.range.length) }

        var groups: [LyricWrapGroup] = []
        var offset = 0 // UTF-16 offset matching NSRange
        var cursor = 0
        var previousWord = -1

        for span in spans {
            var sliceStart = 0
            var sliceWord = -1

            func appendSlice(end: Int) {
                guard end > sliceStart else { return }
                let item = sliceMeasuredSpan(span, start: sliceStart, end: end)
                if sliceWord != -1 && sliceWord == previousWord && !groups.isEmpty {
                    groups[groups.count - 1].items.append(item)
                } else {
                    groups.append(LyricWrapGroup(englishWord: sliceWord != -1, items: [item]))
                }
                previousWord = sliceWord
            }

            for (idx, ch) in span.chars.enumerated() {
                while cursor < words.count && offset >= words[cursor].end { cursor += 1 }
                let word = (cursor < words.count && offset >= words[cursor].start) ? cursor : -1
                if word != sliceWord {
                    appendSlice(end: idx)
                    sliceStart = idx
                    sliceWord = word
                }
                offset += (ch.char as NSString).length
            }
            appendSlice(end: span.chars.count)
            if span.syl.hasTrailingSpace { offset += 1 }
        }
        return groups
    }

    private func measureMobileEnglishWord(items: [MeasuredLyricSpan], fontSize: Double, fontWeight: Int) {
        let maxTightening = fontSize * 0.036
        let minInkGap = fontSize * 0.026
        let tracking = fontSize * Self.mobileEnglishTrackingEm
        var previous: (glyph: LaidOutChar, metrics: MetalTextMeasurement)?

        for item in items {
            for glyph in item.chars {
                let metrics = measurer.measure(glyph.char, fontSize: fontSize, fontWeight: fontWeight)
                glyph.advance = metrics.width
                if let prev = previous {
                    let pairW = measurer.measure(prev.glyph.char + glyph.char, fontSize: fontSize, fontWeight: fontWeight).width
                    let naturalAdvance = pairW - metrics.width
                    let naturalGap = naturalAdvance - prev.metrics.actualBoundingBoxRight - metrics.actualBoundingBoxLeft
                    let tightening = min(maxTightening, max(0, naturalGap - minInkGap))
                    prev.glyph.advance = max(1.0, naturalAdvance - tightening) + tracking
                }
                previous = (glyph, metrics)
            }
        }

        for item in items {
            var width = 0.0
            for glyph in item.chars {
                glyph.offsetX = width
                width += glyph.advance
            }
            item.width = width
        }
    }

    private func groupMobileWrapItems(groups: [LyricWrapGroup], fontSize: Double, fontWeight: Int) -> [LyricWrapGroup] {
        var result: [LyricWrapGroup] = []
        for group in groups {
            if group.englishWord {
                measureMobileEnglishWord(items: group.items, fontSize: fontSize, fontWeight: fontWeight)
                result.append(group)
                continue
            }
            for span in group.items {
                for index in 0..<span.chars.count {
                    let glyph = sliceMeasuredSpan(span, start: index, end: index + 1)
                    let ch = glyph.chars[0].char
                    if MetalUnicode.isWhitespaceOnly(ch) {
                        if !result.isEmpty, let last = result[result.count - 1].items.last {
                            last.trailSpace += glyph.width + glyph.trailSpace
                        }
                        continue
                    }
                    let isClosing = ch.first.map { Self.closingPunctuationSet.contains($0) } ?? false
                    if !result.isEmpty,
                       let last = result[result.count - 1].items.last,
                       last.trailSpace == 0,
                       isClosing {
                        result[result.count - 1].items.append(glyph)
                    } else {
                        result.append(LyricWrapGroup(englishWord: false, items: [glyph]))
                    }
                }
            }
        }
        return result
    }

    private func rowUnits(_ char: LaidOutChar) -> Double {
        if MetalUnicode.isMarkFormatOrSpace(char.char) { return 0 }
        return MetalUnicode.isLatinOrASCII(char.char) ? 0.5 : 1.0
    }

    private func countRowUnits(_ spans: [MeasuredLyricSpan]) -> Double {
        var units = 0.0
        for span in spans {
            for ch in span.chars { units += rowUnits(ch) }
        }
        return units
    }

    private func wrapLyricRows(
        groups: [LyricWrapGroup],
        maxWidth: Double,
        measureLeadTracking: (MeasuredLyricSpan?, MeasuredLyricSpan) -> Double,
        maxRowUnits: Double
    ) -> [LyricRow] {
        var rows: [LyricRow] = []
        let limitCharacters = maxRowUnits.isFinite
        var row = LyricRow(items: [], totalWidth: 0)
        var usedUnits = 0.0

        for group in groups {
            let items = group.items
            guard !items.isEmpty else { continue }
            var width = items[0].width
            if items.count > 1 {
                for i in 1..<items.count {
                    width += items[i - 1].trailSpace + measureLeadTracking(items[i - 1], items[i]) + items[i].width
                }
            }

            let groupUnits = limitCharacters ? countRowUnits(items) : 0
            var parts: [[MeasuredLyricSpan]] = [items]
            var isOriginalSinglePart = true

            if (group.englishWord || limitCharacters) && (width > maxWidth || groupUnits > maxRowUnits) {
                isOriginalSinglePart = false
                parts = []
                for span in items {
                    var start = 0
                    while start < span.chars.count {
                        var end = start + 1
                        var units = limitCharacters ? rowUnits(span.chars[start]) : 0
                        while end < span.chars.count {
                            let nextEdge = (end + 1 < span.chars.count) ? span.chars[end + 1].offsetX : span.width
                            if nextEdge - span.chars[start].offsetX > maxWidth { break }
                            let nextUnits = limitCharacters ? rowUnits(span.chars[end]) : 0
                            if units + nextUnits > maxRowUnits { break }
                            units += nextUnits
                            end += 1
                        }
                        parts.append([sliceMeasuredSpan(span, start: start, end: end)])
                        start = end
                    }
                }
            }

            for part in parts {
                let partWidth = isOriginalSinglePart ? width : part[0].width
                let previous = row.items.last
                let lead = measureLeadTracking(previous, part[0])
                let partUnits = isOriginalSinglePart ? groupUnits : (limitCharacters ? countRowUnits(part) : 0)
                let prevIsHalf = previous.flatMap { $0.chars.last }.map { rowUnits($0) == 0.5 } ?? false
                let spaceUnits: Double = (limitCharacters && (previous?.trailSpace ?? 0) > 0 && (group.englishWord || prevIsHalf)) ? 0.5 : 0

                if !row.items.isEmpty &&
                    (row.totalWidth + lead + partWidth > maxWidth || usedUnits + spaceUnits + partUnits > maxRowUnits) {
                    rows.append(row)
                    row = LyricRow(items: [], totalWidth: 0)
                    usedUnits = 0
                }
                usedUnits += partUnits + (row.items.isEmpty ? 0 : spaceUnits)
                for item in part {
                    let lt = measureLeadTracking(row.items.last, item)
                    item.leadTracking = lt
                    row.items.append(item)
                    row.totalWidth += lt + item.width + item.trailSpace
                }
            }
        }

        if let last = row.items.last {
            row.totalWidth -= last.trailSpace
            last.trailSpace = 0
            rows.append(row)
        }
        return rows
    }

    private func needsHanTracking(left: LaidOutChar?, rightChar: String, rightHan: Bool) -> Bool {
        guard let left else { return false }
        if left.han {
            return MetalUnicode.isLetterOrNumber(rightChar)
        }
        return rightHan && MetalUnicode.isLetterOrNumber(left.char)
    }

    private func measureEnglishPairTracking(left: String, right: String, advance: Double, limit: Double, fontSize: Double, fontWeight: Int) -> Double {
        let a = measurer.measure(left, fontSize: fontSize, fontWeight: fontWeight)
        let b = measurer.measure(right, fontSize: fontSize, fontWeight: fontWeight)
        let naturalGap = advance - a.actualBoundingBoxRight - b.actualBoundingBoxLeft
        let inkWidth = a.actualBoundingBoxLeft + a.actualBoundingBoxRight + b.actualBoundingBoxLeft + b.actualBoundingBoxRight
        let preferredGap = inkWidth * MetalLongNoteConstants.englishLongNoteGapPerInkWidth
        return min(limit, max(0, preferredGap - naturalGap))
    }

    private func layoutLongNotes(
        syllables: [LaidOutSyllable],
        glyphsBySyllable: [String: [Int: MetalLongNoteGlyphRef]],
        manualGlyphs: [ObjectIdentifier: MetalManualGlowMarkState]
    ) {
        final class Entry {
            let english: Bool
            let emphasisFactor: Double
            var glyphs: [(char: LaidOutChar, x: Double, rowY: Double)] = []

            init(english: Bool, emphasisFactor: Double) {
                self.english = english
                self.emphasisFactor = emphasisFactor
            }
        }

        var automaticUnits: [ObjectIdentifier: Entry] = [:]
        var entries: [Entry] = []
        var manualEntry: Entry?

        func addEntry(english: Bool, emphasisFactor: Double) -> Entry {
            let entry = Entry(english: english, emphasisFactor: emphasisFactor)
            entries.append(entry)
            return entry
        }

        for syllable in syllables {
            let glyphs = glyphsBySyllable[syllable.syl.id]
            let marked = manualGlyphs[ObjectIdentifier(syllable.syl)]

            for ch in syllable.chars {
                ch.longNote = nil
                let entry: Entry

                if let effect = glyphs?[ch.indexInSyllable] {
                    manualEntry = nil
                    let key = ObjectIdentifier(effect.unit)
                    if let existing = automaticUnits[key] {
                        entry = existing
                    } else {
                        entry = addEntry(english: effect.unit.lang == .en, emphasisFactor: effect.unit.emphasisFactor)
                        automaticUnits[key] = entry
                    }
                } else if let marked, marked.contains(ch.indexInSyllable), !MetalUnicode.isWhitespaceOnly(ch.char) {
                    let english = !ch.han && (syllable.syl.lang == .en || MetalUnicode.containsLatinOrDigit(ch.char))
                    if let existing = manualEntry, existing.english == english {
                        entry = existing
                    } else {
                        // 手动标注固定使用满系数 1.0
                        entry = addEntry(english: english, emphasisFactor: 1.0)
                        manualEntry = entry
                    }
                } else {
                    manualEntry = nil
                    continue
                }

                entry.glyphs.append((ch, syllable.x + ch.offsetX, syllable.rowY))
            }
            if syllable.spaceWidth > 0 { manualEntry = nil }
        }

        for entry in entries {
            var start = Double.infinity
            var end = -Double.infinity
            var rowBounds: [Double: (left: Double, right: Double)] = [:]
            for (ch, x, rowY) in entry.glyphs {
                start = min(start, ch.startTime)
                end = max(end, ch.endTime)
                let right = x + ch.advance
                if let bounds = rowBounds[rowY] {
                    rowBounds[rowY] = (min(bounds.left, x), max(bounds.right, right))
                } else {
                    rowBounds[rowY] = (x, right)
                }
            }

            let duration = end - start
            guard duration.isFinite && duration > 0 else { continue }
            let timing = MetalWordSpring.Timing(duration: duration, glyphCount: entry.glyphs.count)
            for (index, glyph) in entry.glyphs.enumerated() {
                guard let bounds = rowBounds[glyph.rowY] else { continue }
                let relativeCenter = glyph.x + glyph.char.advance * 0.5 - (bounds.left + bounds.right) * 0.5
                glyph.char.longNote = LaidOutNoteGlyph(
                    startTime: start,
                    timing: timing,
                    index: index,
                    stretchOffset: relativeCenter * 0.5,
                    emphasisFactor: entry.emphasisFactor
                )
            }
        }
    }

    func relayout(config: EngineConfigModel) {
        let contentWidth = contentWidthPx
        let padX = paddingX
        let leadX = contentLeftPx + padX
        let backingX = contentLeftPx + contentWidth - padX
        let maxLineWidth = contentWidth - padX * 2.0
        let widescreen = stageLayout.widescreen
        let mobileTypography = stageLayout.mobileTypography
        let showTranslation = stageLayout.showTranslation

        let leadFontSize: Double = widescreen
            ? round(min(44.0, max(34.0, contentWidth * 0.058)))
            : (mobileTypography ? (contentWidth < 360 ? 30.0 : 34.0) : (contentWidth < 360 ? 28.0 : 33.0))
        let backingFontSize: Double = widescreen
            ? round(leadFontSize * 0.68)
            : (mobileTypography ? round(leadFontSize * 0.67) : (contentWidth < 360 ? 19.0 : 22.0))
        let transFontWeight = 700
        // 对齐 Apple Music iOS 26.1：主歌词翻译 `Specs.translationLargeFont` = `.title3` Bold (20pt, 0x919064 -> 0x917d1c)，
        // 和声翻译 `Specs.translationFontBackgroundVocals` = 14pt Bold (0x917c9c)
        let leadTransFontSize: Double = widescreen
            ? round(min(26.0, max(20.0, leadFontSize * (20.0 / 34.0))))
            : (contentWidth < 360 ? 18.0 : 20.0)
        let backingTransFontSize: Double = widescreen
            ? round(min(18.0, max(14.0, backingFontSize * (14.0 / 22.0))))
            : 14.0

        cachedLongNoteSig = longNoteLayoutSignature(config)

        var glyphRequests: [MetalGlyphRequest] = []
        var results: [LaidOutLine] = []
        var docYs: [Double] = []
        var newInterludes: [Interlude] = []
        var latestVocalEndSec = 0.0
        var cursorY = 12.0

        for line in lines {
            let isBacking = (line.role == .backing)
            let isRightAligned = line.alignmentRight ?? isBacking
            let fontSize = isBacking ? backingFontSize : leadFontSize
            let fontWeight = 700
            let lineHeight = fontSize * (isBacking ? 1.24 : (mobileTypography ? 1.25 : 1.18))
            let maxWidthForLine = isBacking ? (maxLineWidth * 0.86) : (mobileTypography ? (maxLineWidth - 6.0) : maxLineWidth)

            let resolved = MetalLongNoteEngine.resolveLineLongNoteUnits(line: line, config: config)
            let englishTrackingGlyphs: [String: [Int: MetalLongNoteGlyphRef]]?
            if mobileTypography {
                englishTrackingGlyphs = nil
            } else if config.enWordDurationSec <= MetalLongNoteConstants.minEnglishLongNoteDurationSec {
                englishTrackingGlyphs = resolved.map
            } else {
                var minCfg = config
                minCfg.enWordDurationSec = MetalLongNoteConstants.minEnglishLongNoteDurationSec
                englishTrackingGlyphs = MetalLongNoteEngine.resolveLineLongNoteUnits(line: line, config: minCfg).map
            }

            let spaceWidth = measurer.measure(" ", fontSize: fontSize, fontWeight: fontWeight).width
            let hanTracking = mobileTypography ? 0.0 : fontSize * 0.015
            let mixedHanTracking = fontSize * (mobileTypography ? 0.075 : MetalLongNoteConstants.hanTrackingEm)
            let englishTrackingLimit = fontSize * MetalLongNoteConstants.englishLongNoteTrackingEm

            var spans: [MeasuredLyricSpan] = []
            var ordinaryLiftUnits: [OrdinaryLiftUnit] = []

            for (sIdx, syl) in line.syllables.enumerated() {
                let wordW = measurer.measure(syl.text, fontSize: fontSize, fontWeight: fontWeight).width
                let trail = (syl.hasTrailingSpace && sIdx < line.syllables.count - 1) ? spaceWidth : 0.0

                let graphemes = Array(syl.text)
                var chars: [LaidOutChar] = []
                let sylDur = max(0.04, syl.endTime - syl.startTime)
                let trackingGlyphs = englishTrackingGlyphs?[syl.id]

                var innerTracking = 0.0
                for k in 0..<graphemes.count {
                    let chStr = String(graphemes[k])
                    let han = MetalUnicode.containsHan(chStr)
                    let previousChar = k > 0 ? chars[k - 1] : nil
                    let word = trackingGlyphs?[k]?.unit
                    glyphRequests.append(MetalGlyphRequest(char: chStr, fontSize: fontSize, fontWeight: fontWeight))

                    let prefixW = k == 0 ? 0.0 : measurer.measure(String(graphemes[0..<k]), fontSize: fontSize, fontWeight: fontWeight).width
                    let nextPrefixW = (k == graphemes.count - 1)
                        ? wordW
                        : measurer.measure(String(graphemes[0...k]), fontSize: fontSize, fontWeight: fontWeight).width
                    let advance = max(1.0, nextPrefixW - prefixW)

                    if needsHanTracking(left: previousChar, rightChar: chStr, rightHan: han) {
                        innerTracking += ((previousChar?.han == true) && han) ? hanTracking : mixedHanTracking
                    } else if let prev = previousChar, let word, word.lang == .en, word === trackingGlyphs?[k - 1]?.unit {
                        let naturalAdvance = prefixW - (prev.offsetX - innerTracking)
                        innerTracking += measureEnglishPairTracking(
                            left: prev.char, right: chStr, advance: naturalAdvance,
                            limit: englishTrackingLimit, fontSize: fontSize, fontWeight: fontWeight
                        )
                    }

                    let fracStart = wordW > 0 ? prefixW / wordW : Double(k) / Double(max(1, graphemes.count))
                    let fracEnd = wordW > 0 ? nextPrefixW / wordW : Double(k + 1) / Double(max(1, graphemes.count))

                    chars.append(LaidOutChar(
                        char: chStr,
                        han: han,
                        offsetX: prefixW + innerTracking,
                        advance: advance,
                        startTime: syl.startTime + sylDur * fracStart,
                        endTime: syl.startTime + sylDur * fracEnd,
                        indexInSyllable: k
                    ))
                }
                if !chars.isEmpty {
                    // 对齐 Apple Music `SyllableContainerView` (0x95d054 / 0x95797c)：
                    // 普通英文单词 / 音节内所有字母作为一个刚体整体在 syl.startTime 同时抬升，不再拆成逐字母波浪；
                    // 若单个 span 内意外混含多个汉字或空格，则退化为按汉字 / 空格分词块各自整体抬升。
                    let hasHanOrSpace = chars.contains { $0.han || MetalUnicode.isWhitespaceOnly($0.char) }
                    if !hasHanOrSpace {
                        let unitIdx = ordinaryLiftUnits.count
                        ordinaryLiftUnits.append(OrdinaryLiftUnit(startTime: syl.startTime))
                        for ch in chars {
                            ch.ordinaryLiftUnitIndex = unitIdx
                        }
                    } else {
                        var currentTokenUnit: Int? = nil
                        for k in 0..<chars.count {
                            let ch = chars[k]
                            if MetalUnicode.isWhitespaceOnly(ch.char) {
                                currentTokenUnit = nil
                                ch.ordinaryLiftUnitIndex = -1
                            } else if ch.han {
                                currentTokenUnit = nil
                                let unitIdx = ordinaryLiftUnits.count
                                ordinaryLiftUnits.append(OrdinaryLiftUnit(startTime: ch.startTime))
                                ch.ordinaryLiftUnitIndex = unitIdx
                            } else if MetalUnicode.isPunctuationMarkOrFormatOnly(ch.char) {
                                if let existing = currentTokenUnit {
                                    ch.ordinaryLiftUnitIndex = existing
                                } else if k > 0 && chars[k - 1].ordinaryLiftUnitIndex >= 0 {
                                    ch.ordinaryLiftUnitIndex = chars[k - 1].ordinaryLiftUnitIndex
                                } else {
                                    let unitIdx = ordinaryLiftUnits.count
                                    ordinaryLiftUnits.append(OrdinaryLiftUnit(startTime: ch.startTime))
                                    ch.ordinaryLiftUnitIndex = unitIdx
                                }
                            } else {
                                if let existing = currentTokenUnit {
                                    ch.ordinaryLiftUnitIndex = existing
                                } else {
                                    let unitIdx = ordinaryLiftUnits.count
                                    ordinaryLiftUnits.append(OrdinaryLiftUnit(startTime: ch.startTime))
                                    currentTokenUnit = unitIdx
                                    ch.ordinaryLiftUnitIndex = unitIdx
                                }
                            }
                        }
                    }
                    spans.append(MeasuredLyricSpan(syl: syl, width: wordW + innerTracking, trailSpace: trail, chars: chars))
                }
            }

            let groups = groupLyricsForWrap(spans)
            let wrapGroups = mobileTypography
                ? groupMobileWrapItems(groups: groups, fontSize: fontSize, fontWeight: fontWeight)
                : groups
            let rows = wrapLyricRows(
                groups: wrapGroups,
                maxWidth: maxWidthForLine,
                measureLeadTracking: { last, next in
                    guard let last, last.syl !== next.syl, last.trailSpace == 0 else { return 0 }
                    guard let lastChar = last.chars.last, let firstChar = next.chars.first else { return 0 }
                    if self.needsHanTracking(left: lastChar, rightChar: firstChar.char, rightHan: firstChar.han) {
                        return (lastChar.han && firstChar.han) ? hanTracking : mixedHanTracking
                    }
                    let firstWord = englishTrackingGlyphs?[next.syl.id]?[firstChar.indexInSyllable]?.unit
                    let prevWord = englishTrackingGlyphs?[last.syl.id]?[lastChar.indexInSyllable]?.unit
                    if let fw = firstWord, fw.lang == .en, fw === prevWord {
                        return self.measureEnglishPairTracking(
                            left: lastChar.char,
                            right: firstChar.char,
                            advance: last.width - lastChar.offsetX + firstChar.offsetX,
                            limit: englishTrackingLimit,
                            fontSize: fontSize,
                            fontWeight: fontWeight
                        )
                    }
                    return 0
                },
                maxRowUnits: mobileTypography ? 10.0 : Double.infinity
            )

            let sweepWordMeta = MetalLongNoteEngine.resolveSweepWordInfo(line: line)
            var syllables: [LaidOutSyllable] = []
            var sweepSpans: [MetalSweepSpan] = []
            var sweepGlyphCount = 0

            for (rIdx, row) in rows.enumerated() {
                let baselineY = Double(rIdx) * lineHeight + fontSize * 0.88
                let rowInkWidth = row.totalWidth - (row.items.last?.trailSpace ?? 0)
                let rowStartX = isRightAligned
                    ? (backingX - rowInkWidth)
                    : (centersLines
                        ? contentLeftPx + padX + max(0, (maxLineWidth - rowInkWidth) * 0.5)
                        : leadX)
                var x = rowStartX
                var rowX = 0.0
                // 每个折行视觉行使用独立局部 X 坐标系 [0, rowInkWidth]，对齐 Apple 逐视觉行 LineView，杜绝行尾满羽化渗入下一行
                let sweepOffsetX = -rowStartX

                for (itemIdx, item) in row.items.enumerated() {
                    x += item.leadTracking
                    rowX += item.leadTracking
                    let firstIdx = item.chars.first?.indexInSyllable ?? 0
                    let charCount = item.chars.count
                    syllables.append(LaidOutSyllable(
                        syl: item.syl,
                        x: x,
                        rowY: baselineY,
                        sweepOffsetX: sweepOffsetX,
                        sweepGlyphOffset: sweepGlyphCount - firstIdx,
                        width: item.width,
                        spaceWidth: item.trailSpace,
                        chars: item.chars
                    ))

                    if charCount > 0 {
                        let spanStartTime = item.chars[0].startTime
                        let spanEndTime = item.chars[charCount - 1].endTime
                        let nextItem: MeasuredLyricSpan? = (itemIdx + 1 < row.items.count) ? row.items[itemIdx + 1] : nil
                        let sameSyllableFollows = (nextItem?.syl === item.syl)
                        let nonPunctCount = item.chars.reduce(0) {
                            $0 + (MetalUnicode.isPunctuationMarkOrFormatOnly($1.char) ? 0 : 1)
                        }
                        let sylTextCount = nonPunctCount > 0 ? nonPunctCount : charCount
                        let meta = item.chars.last.flatMap { sweepWordMeta[item.syl.id]?[$0.indexInSyllable] }
                            ?? item.chars.first.flatMap { sweepWordMeta[item.syl.id]?[$0.indexInSyllable] }
                        let wordLength = meta?.wordLength ?? max(1, sylTextCount)
                        let isWordEnd: Bool
                        if sameSyllableFollows {
                            isWordEnd = false
                        } else if item.trailSpace > 0 {
                            isWordEnd = true
                        } else {
                            isWordEnd = meta?.isWordEnd ?? true
                        }
                        let hasNextSyllableInWord = !isWordEnd && nextItem != nil

                        sweepSpans.append(MetalSweepSpan(
                            rowIndex: rIdx,
                            startTime: spanStartTime,
                            endTime: spanEndTime,
                            startX: rowX,
                            endX: rowX + item.width,
                            wordLength: wordLength,
                            syllableTextCount: sylTextCount,
                            hasNextSyllableInWord: hasNextSyllableInWord,
                            isWordEnd: isWordEnd,
                            glyphCount: charCount
                        ))
                        sweepGlyphCount += charCount
                    }

                    let adv = item.width + item.trailSpace
                    x += adv
                    rowX += adv
                }
            }

            var lineTotalHeight = max(lineHeight, Double(rows.count) * lineHeight)

            // 翻译副标题逐字排版（对齐 Apple Music `.title3` Bold 20pt / 和声 14pt Bold，`translationSpacing = 7pt`）
            let lineTransFontSize = isBacking ? backingTransFontSize : leadTransFontSize
            let lineTransLineHeight = ceil(lineTransFontSize * 1.28)
            var transChars: [LaidOutTransChar] = []
            if showTranslation, let trans = line.translation, !trans.isEmpty {
                let wrappedTrans = wrapPlainText(trans, maxWidth: maxWidthForLine, fontSize: lineTransFontSize, fontWeight: transFontWeight)
                let transStartY = lineTotalHeight + 3.0 + lineTransFontSize * 0.86
                for (tIdx, txt) in wrappedTrans.enumerated() {
                    let rowW = measurer.measure(txt, fontSize: lineTransFontSize, fontWeight: transFontWeight).width
                    let rowX = isRightAligned
                        ? (backingX - rowW)
                        : (centersLines
                            ? contentLeftPx + padX + max(0, (maxLineWidth - rowW) * 0.5)
                            : leadX)
                    let rowY = transStartY + Double(tIdx) * lineTransLineHeight
                    let gs = Array(txt)
                    for k in 0..<gs.count {
                        let chStr = String(gs[k])
                        if MetalUnicode.isWhitespaceOnly(chStr) { continue }
                        glyphRequests.append(MetalGlyphRequest(char: chStr, fontSize: lineTransFontSize, fontWeight: transFontWeight))
                        let px = k == 0 ? 0.0 : measurer.measure(String(gs[0..<k]), fontSize: lineTransFontSize, fontWeight: transFontWeight).width
                        transChars.append(LaidOutTransChar(char: chStr, x: rowX + px, y: rowY))
                    }
                }
                lineTotalHeight += 7.0 + Double(wrappedTrans.count) * lineTransLineHeight
            }

            let sweep = MetalLyricSweep.build(
                spans: sweepSpans,
                feather: MetalLongNoteConstants.lyricSweepFeatherPt
            )
            layoutLongNotes(syllables: syllables, glyphsBySyllable: resolved.map, manualGlyphs: manualGlowGlyphs)
            let vocalStartSec = min(line.startTime, sweep.startTime)
            let vocalEndSec = sweepSpans.reduce(line.endTime) { max($0, $1.endTime) }
            let lineIndex = results.count
            let isIntro = (lineIndex == 0)
            if vocalStartSec - latestVocalEndSec >= (isIntro ? 4.0 : 5.0) {
                newInterludes.append(Interlude(
                    previousLineIndex: lineIndex - 1,
                    nextLineIndex: lineIndex,
                    showStart: isIntro ? 0.35 : (latestVocalEndSec + 0.65),
                    showEnd: vocalStartSec - Self.interludeExitLeadSec
                ))
            }
            latestVocalEndSec = max(latestVocalEndSec, vocalEndSec)

            results.append(LaidOutLine(
                line: line,
                fontSize: fontSize,
                fontWeight: fontWeight,
                lineHeight: lineHeight,
                isBacking: isBacking,
                isRightAligned: isRightAligned,
                docY: cursorY,
                height: lineTotalHeight,
                vocalStartSec: vocalStartSec,
                vocalEndSec: vocalEndSec,
                syllables: syllables,
                sweep: sweep,
                ordinaryLiftUnits: ordinaryLiftUnits,
                transFontSize: lineTransFontSize,
                transChars: transChars,
                unitList: resolved.list
            ))
            docYs.append(cursorY)

            let gapAfter: Double = isBacking ? (widescreen ? 26 : 22) : (widescreen ? 42 : (mobileTypography ? 28 : 34))
            cursorY += lineTotalHeight + gapAfter
        }

        laidOut = results
        interludes = newInterludes
        lineDocYs = docYs
        interludeLineYs = Array(repeating: 0, count: docYs.count)
        layoutTimeSec = .nan
        totalContentHeight = cursorY + cssHeight * 0.55

        atlas.build(requests: glyphRequests, mobileTypography: mobileTypography)
    }

    private func wrapPlainText(_ text: String, maxWidth: Double, fontSize: Double, fontWeight: Int) -> [String] {
        if measurer.measure(text, fontSize: fontSize, fontWeight: fontWeight).width <= maxWidth {
            return [text]
        }
        var parts: [String] = []
        var buf = ""
        var inSpace = false
        for ch in text {
            let sp = ch.isWhitespace
            if buf.isEmpty {
                buf.append(ch)
                inSpace = sp
            } else if sp == inSpace {
                buf.append(ch)
            } else {
                parts.append(buf)
                buf = String(ch)
                inSpace = sp
            }
        }
        if !buf.isEmpty { parts.append(buf) }

        var out: [String] = []
        var cur = ""
        for part in parts {
            if measurer.measure(cur + part, fontSize: fontSize, fontWeight: fontWeight).width <= maxWidth {
                cur += part
                continue
            }
            let trimmedCur = cur.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCur.isEmpty { out.append(trimmedCur) }
            cur = ""
            let trimmedPart = String(part.drop(while: { $0.isWhitespace }))
            for ch in trimmedPart {
                let chStr = String(ch)
                if !cur.isEmpty && measurer.measure(cur + chStr, fontSize: fontSize, fontWeight: fontWeight).width > maxWidth {
                    out.append(cur)
                    cur = ""
                }
                cur += chStr
            }
        }
        let finalTrim = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalTrim.isEmpty { out.append(finalTrim) }
        return out
    }

    // MARK: - 活跃句查找、间奏布局与点击命中

    func getPlaybackLayout(nowSec: Double) -> PlaybackLyricLayout {
        if nowSec == layoutTimeSec { return cachedPlaybackLayout }
        layoutTimeSec = nowSec
        cachedPlaybackLayout.lineYs = lineDocYs
        cachedPlaybackLayout.focus = nil

        guard let interlude = interludes.first(where: { nowSec > $0.showStart && nowSec < $0.showEnd }) else {
            cachedPlaybackLayout.interlude = nil
            return cachedPlaybackLayout
        }
        cachedPlaybackLayout.interlude = interlude

        let elapsed = nowSec - interlude.showStart
        let remaining = interlude.showEnd - nowSec
        let widescreen = stageLayout.widescreen
        let hasPrev = interlude.previousLineIndex >= 0
        let gapPx: Double = hasPrev
            ? (widescreen ? 44.0 : 38.0) * smoothstep01(elapsed / Self.interludeOpenSec) * smoothstep01(remaining / Self.interludeCloseSec)
            : 0.0

        if gapPx > 0 {
            if interludeLineYs.count != lineDocYs.count {
                interludeLineYs = Array(repeating: 0, count: lineDocYs.count)
            }
            for i in 0..<lineDocYs.count {
                interludeLineYs[i] = lineDocYs[i] + (i >= interlude.nextLineIndex ? gapPx : 0)
            }
            cachedPlaybackLayout.lineYs = interludeLineYs
        }

        let nextY = cachedPlaybackLayout.lineYs[interlude.nextLineIndex]
        let previous: LaidOutLine? = interlude.previousLineIndex >= 0 ? laidOut[interlude.previousLineIndex] : nil
        let dotY = previous.map { ($0.docY + $0.height + nextY) * 0.5 } ?? (nextY - (widescreen ? 58.0 : 48.0))
        let dotFocusY = dotY - laidOut[interlude.nextLineIndex].fontSize * 0.64
        let focusWeight = smoothstep01((elapsed - 0.14) / 0.50) * smoothstep01(remaining / Self.interludeFocusReleaseSec)
        let baseY = remaining < Self.interludeFocusReleaseSec ? nextY : (previous?.docY ?? nextY)
        cachedPlaybackLayout.focus = MetalInterludeScrollFocus(
            docY: baseY + (dotFocusY - baseY) * focusWeight,
            nextLineIndex: interlude.nextLineIndex,
            weight: focusWeight,
            gapPx: gapPx
        )
        return cachedPlaybackLayout
    }

    func findActiveLineIndex(nowSec: Double) -> Int {
        guard !laidOut.isEmpty else { return 0 }
        var activeBacking = -1
        var nearbyLead = -1
        var nearbyLine = -1

        for i in 0..<laidOut.count {
            let item = laidOut[i]
            if nowSec >= item.vocalStartSec && nowSec < item.vocalEndSec {
                if !item.isBacking { return i }
                if activeBacking == -1 { activeBacking = i }
            }
            if nowSec >= item.vocalStartSec - Self.vocalFocusLeadSec && nowSec <= item.vocalEndSec + 0.18 {
                nearbyLine = i
                if !item.isBacking { nearbyLead = i }
            }
        }
        if activeBacking != -1 { return activeBacking }
        if nearbyLead != -1 { return nearbyLead }
        if nearbyLine != -1 { return nearbyLine }

        for i in 0..<laidOut.count {
            let untilStart = laidOut[i].vocalStartSec - nowSec
            if untilStart > 0 {
                if untilStart < 0.45 { return i }
                return max(0, i - 1)
            }
        }
        return laidOut.count - 1
    }

    func hitTestLine(y: Double, x: Double?, springStates: [MetalLineSpringState]) -> Int {
        if let x, !(x >= contentLeftPx && x <= contentLeftPx + contentWidthPx) { return -1 }
        for i in 0..<min(laidOut.count, springStates.count) {
            let st = springStates[i]
            if y >= st.y - 10 && y <= st.y + laidOut[i].height + 16 {
                return i
            }
        }
        return -1
    }

    /// 原版点按跳转逐字扫光瞬时复位（0x982190..0x982474）：将目标行扫光前沿与普通字抬升弹簧立刻清回行首，杜绝旧进度闪影
    func resetLineProgressForTap(at index: Int) {
        guard index >= 0 && index < laidOut.count else { return }
        let item = laidOut[index]
        item.sweep.update(nowSec: item.line.startTime - 0.001)
        for uIdx in item.ordinaryLiftUnits.indices {
            item.ordinaryLiftUnits[uIdx].spring.reset()
        }
        item.hasActiveOrdinaryLift = false
        item.longNoteLiftReturnSpring.reset()
        item.wasLineSelectedForLift = false
    }

    // MARK: - 逐帧长音膨胀与防撞约束

    @inline(__always)
    private func clamp01(_ v: Double) -> Double { min(1.0, max(0.0, v)) }

    @inline(__always)
    private func smoothstep01(_ v: Double) -> Double {
        let t = clamp01(v)
        return t * t * (3.0 - 2.0 * t)
    }

    private func pushInstance(
        ptr: UnsafeMutablePointer<MetalGlyphInstance>,
        count: Int,
        x: Double, y: Double, w: Double, h: Double,
        u0: Double, v0: Double, u1: Double, v1: Double,
        sweepEnabled: Double, baseAlpha: Double, hiAlpha: Double, dofLevel: Double,
        sweepDistLeft: Double, sweepDistRight: Double, feather: Double, flags: Double,
        projectionX: Double = 0, projectionY: Double = 0, depthPx: Double = 0
    ) -> Int {
        guard count < Self.maxInstances else { return count }
        ptr[count] = MetalGlyphInstance(
            rect: SIMD4<Float>(Float(x), Float(y), Float(w), Float(h)),
            uvRect: SIMD4<Float>(Float(u0), Float(v0), Float(u1), Float(v1)),
            anim: SIMD4<Float>(Float(sweepEnabled), Float(baseAlpha), Float(hiAlpha), Float(dofLevel)),
            sweep: SIMD4<Float>(Float(sweepDistLeft), Float(sweepDistRight), Float(feather), Float(flags)),
            perspective: SIMD4<Float>(Float(projectionX), Float(projectionY), Float(depthPx), 0)
        )
        return count + 1
    }

    private func emitGlyphQuad(
        ptr: UnsafeMutablePointer<MetalGlyphInstance>,
        count: Int,
        g: MetalGlyphMetric,
        penX: Double,
        baselineY: Double,
        scalePivotX: Double,
        scalePivotY: Double,
        glyphScale: Double,
        liftY: Double,
        linePivotX: Double,
        linePivotY: Double,
        lineScale: Double,
        pressPivotX: Double = 0,
        pressPivotY: Double = 0,
        pressScale: Double = 1.0,
        sweepFrontX: Double?,
        baseAlpha: Double,
        hiAlpha: Double,
        dofLevel: Double,
        feather: Double,
        flags: Double,
        sweepOffsetX: Double = 0,
        contourPx: Double = 0,
        glowStrength: Double = 0,
        depthPx: Double = 0,
        shiftX: Double = 0
    ) -> Int {
        let expandCss: Double = dofLevel <= 0.002 ? 1.5 : (dofLevel <= 1.0 ? 10.0 : (dofLevel <= 2.0 ? 18.0 : g.padCss))
        let rawX = penX - g.bearingLeft - expandCss
        let rawY = baselineY - g.ascent - expandCss
        let rawW = g.inkWidth + expandCss * 2.0
        let rawH = g.inkHeight + expandCss * 2.0

        var x0 = scalePivotX + (rawX - scalePivotX) * glyphScale + shiftX
        var y0 = scalePivotY + (rawY - scalePivotY) * glyphScale + liftY
        var w = rawW * glyphScale
        var h = rawH * glyphScale
        var projectionX = scalePivotX + shiftX
        var projectionY = scalePivotY + liftY

        if abs(lineScale - 1.0) > 0.0005 {
            x0 = linePivotX + (x0 - linePivotX) * lineScale
            y0 = linePivotY + (y0 - linePivotY) * lineScale
            w *= lineScale
            h *= lineScale
            projectionX = linePivotX + (projectionX - linePivotX) * lineScale
            projectionY = linePivotY + (projectionY - linePivotY) * lineScale
        }

        if abs(pressScale - 1.0) > 0.0005 {
            x0 = pressPivotX + (x0 - pressPivotX) * pressScale
            y0 = pressPivotY + (y0 - pressPivotY) * pressScale
            w *= pressScale
            h *= pressScale
            projectionX = pressPivotX + (projectionX - pressPivotX) * pressScale
            projectionY = pressPivotY + (projectionY - pressPivotY) * pressScale
        }

        let u0 = max(g.cellU0, g.inkU0 - expandCss * g.uvPerCssX)
        let v0 = max(g.cellV0, g.inkV0 - expandCss * g.uvPerCssY)
        let u1 = min(g.cellU1, g.inkU1 + expandCss * g.uvPerCssX)
        let v1 = min(g.cellV1, g.inkV1 + expandCss * g.uvPerCssY)

        let sweepDistLeft = sweepFrontX.map { rawX + sweepOffsetX - $0 } ?? 0.0

        return pushInstance(
            ptr: ptr, count: count,
            x: x0, y: y0, w: w, h: h,
            u0: u0, v0: v0, u1: u1, v1: v1,
            sweepEnabled: sweepFrontX == nil ? 0.0 : (1.0 + glowStrength),
            baseAlpha: baseAlpha, hiAlpha: hiAlpha, dofLevel: dofLevel,
            sweepDistLeft: sweepDistLeft, sweepDistRight: sweepDistLeft + rawW,
            feather: feather,
            flags: flags + min(0.45, contourPx * lineScale * 0.5),
            projectionX: projectionX, projectionY: projectionY, depthPx: depthPx
        )
    }

    private func appendInterludeDots(
        ptr: UnsafeMutablePointer<MetalGlyphInstance>,
        count: Int,
        nowSec: Double,
        interlude: Interlude,
        states: [MetalLineSpringState],
        layerAlpha: Double = 1.0
    ) -> Int {
        guard let dot = atlas.getSpecial("__DOT__"),
              interlude.nextLineIndex >= 0,
              interlude.nextLineIndex < states.count else { return count }
        let nextLine = states[interlude.nextLineIndex]
        let elapsed = max(0.0, nowSec - interlude.showStart)
        let remaining = max(0.0, interlude.showEnd - nowSec)
        let span = max(0.01, interlude.showEnd - interlude.showStart)
        let progress = clamp01(elapsed / span)

        // 1. 退场编排：前 35% 克制蓄力微膨（1.00 -> 1.08），后 65% 利落收束至 0
        let exitDuration = min(0.52, span * 0.30)
        let exitScale: Double
        let exitAlpha: Double
        if remaining < exitDuration {
            let u = clamp01(1.0 - remaining / max(1e-4, exitDuration))
            if u < 0.35 {
                let swellT = u / 0.35
                exitScale = 1.0 + 0.08 * sin(swellT * .pi * 0.5)
                exitAlpha = 1.0 - 0.12 * smoothstep01((u - 0.25) / 0.10)
            } else {
                let shrinkT = (u - 0.35) / 0.65
                exitScale = 1.08 * (1.0 - smoothstep01(shrinkT))
                exitAlpha = 1.0 - smoothstep01((u - 0.25) / 0.75)
            }
        } else {
            exitScale = 1.0
            exitAlpha = 1.0
        }
        if exitAlpha <= 0.004 || exitScale <= 0.004 { return count }

        // 2. 入场轻弹：克制微过冲弹簧（0 -> 1.02 -> 1.0）
        let enterSpring: Double
        if elapsed <= 0 {
            enterSpring = 0.0
        } else if elapsed >= 0.78 {
            enterSpring = 1.0
        } else {
            let decay = exp(-8.8 * elapsed)
            enterSpring = max(0.0, 1.0 - decay * (cos(6.4 * elapsed) + 0.85 * sin(6.4 * elapsed)))
        }
        let enterAlpha = smoothstep01(elapsed / 0.32)
        if enterAlpha <= 0.004 || enterSpring <= 0.004 { return count }

        // 3. 克制舒缓的呼吸脉冲 + 纯垂直微悬浮（周期 ~4.25s，零左右位移）
        let breathEnvelope = smoothstep01(elapsed / 0.55) * smoothstep01(remaining / 0.32)
        let breathPhase = elapsed * 1.48
        let groupBreathScale = 1.0 + 0.032 * sin(breathPhase) * breathEnvelope
        let groupFloatY = -0.65 * sin(breathPhase - 0.55) * breathEnvelope
        let layoutScale = enterSpring * exitScale
        let visualScale = layoutScale * groupBreathScale

        let widescreen = stageLayout.widescreen
        let anchorY: Double
        if interlude.previousLineIndex >= 0 && interlude.previousLineIndex < states.count {
            anchorY = (states[interlude.previousLineIndex].y + laidOut[interlude.previousLineIndex].height + nextLine.y) * 0.5
        } else {
            anchorY = nextLine.y - (widescreen ? 58.0 : 48.0)
        }

        let baseSize = widescreen ? 14.8 : 13.4
        let dotSpacing = widescreen ? 25.4 : 22.8
        let startX = contentLeftPx + paddingX
        let pivotX = startX + baseSize * 0.5

        var c = count
        for d in 0..<3 {
            let dotEnter = smoothstep01((elapsed - Double(d) * 0.045) / 0.30)
            if dotEnter <= 0.004 { continue }

            // 4. 逐点三分段充能：未亮较小较暗 (0.78x, 0.24) -> 充能中柔和微膨 (1.055x) -> 点亮后饱满稳定 (1.00x, 0.95)
            let localP = clamp01((progress - Double(d) / 3.0) * 3.0)
            let lit = smoothstep01(localP)
            let activeSwell = sin(localP * .pi)
            let waveBreath = sin(breathPhase - Double(d) * 0.55) * breathEnvelope

            let perDotScale = 0.78 + 0.22 * lit + 0.055 * activeSwell + 0.016 * waveBreath
            let size = baseSize * max(0.0, visualScale * perDotScale)
            if size <= 0.2 { continue }

            let baseDotAlpha = min(1.0, 0.24 + 0.71 * lit + 0.03 * activeSwell + 0.018 * waveBreath)
            let alpha = baseDotAlpha * dotEnter * enterAlpha * exitAlpha * layerAlpha
            if alpha <= 0.004 { continue }

            // 呼吸仅缩放尺寸与垂直悬浮，水平间距仅跟入场/退场，杜绝左右晃动
            let centerX = pivotX + Double(d) * dotSpacing * layoutScale
            let centerY = anchorY + groupFloatY + (1.0 - dotEnter) * 3.2
            c = pushInstance(
                ptr: ptr, count: c,
                x: centerX - size * 0.5, y: centerY - size * 0.5,
                w: size, h: size,
                u0: dot.inkU0, v0: dot.inkV0, u1: dot.inkU1, v1: dot.inkV1,
                sweepEnabled: 0, baseAlpha: alpha, hiAlpha: alpha, dofLevel: 0,
                sweepDistLeft: 0, sweepDistRight: 0, feather: 0, flags: 0
            )
        }
        return c
    }

    private func appendBrowseScrollbar(
        ptr: UnsafeMutablePointer<MetalGlyphInstance>,
        count: Int,
        scrollEngine: MetalCascadeSpringScrollEngine,
        edgeTopSolid: Double,
        edgeBotSolid: Double,
        indicatorAlpha: Double
    ) -> Int {
        guard indicatorAlpha > 0.005,
              let pill = atlas.getSpecial("__PILL__"),
              contentWidthPx > 8 else { return count }

        let metrics = scrollEngine.scrollableMetrics
        let range = metrics.maxScroll - metrics.minScroll
        guard range >= 8.0 else { return count }

        let trackTop = max(144.0, edgeTopSolid * cssHeight)
        let trackBottom = max(trackTop + 90.0, min(cssHeight - 36.0, edgeBotSolid * cssHeight + 22.0))
        let trackHeight = trackBottom - trackTop

        let ratio = clamp01((metrics.offset - metrics.minScroll) / range)
        let visibleRatio = min(1.0, trackHeight / max(trackHeight, metrics.contentSpan))
        let thumbHeight = max(36.0, min(116.0, visibleRatio * trackHeight))
        let thumbY = trackTop + ratio * (trackHeight - thumbHeight)
        let alpha = 0.58 * clamp01(indicatorAlpha)

        return pushInstance(
            ptr: ptr, count: count,
            x: contentLeftPx + contentWidthPx - 7.5, y: thumbY,
            w: 3.0, h: thumbHeight,
            u0: pill.inkU0, v0: pill.inkV0, u1: pill.inkU1, v1: pill.inkV1,
            sweepEnabled: 0, baseAlpha: alpha, hiAlpha: alpha, dofLevel: 0,
            sweepDistLeft: 0, sweepDistRight: 1, feather: 0.3, flags: 2.0
        )
    }

    // MARK: - 120Hz 单帧 Metal 渲染管线

    func renderFrame(
        in view: MTKView,
        nowSec: Double,
        elapsedPerfSec: Double,
        dtSec: Double,
        activeLineIndex: Int,
        scrollEngine: MetalCascadeSpringScrollEngine,
        config: EngineConfigModel,
        scrollIndicatorAlpha: Double = 0,
        showLyricsLayer: Bool = true,
        isPlayingBackdrop: Bool = true
    ) {
        guard let drawable = view.currentDrawable,
              let screenPassDesc = view.currentRenderPassDescriptor else { return }

        inflightSemaphore.wait()
        let ringIdx = bufferRingIndex
        bufferRingIndex = (bufferRingIndex + 1) % 3

        guard let cmd = commandQueue.makeCommandBuffer() else {
            inflightSemaphore.signal()
            return
        }

        // 0. 推进封面模式⇄歌词模式平滑透明度、切歌封面 crossfade 与背景呼吸时间
        let safeDt = min(0.05, max(0.001, dtSec))
        targetLyricsLayerVisible = showLyricsLayer
        let targetLyricA: Float = showLyricsLayer ? 1.0 : 0.0
        let lyricFadeRate: Double = showLyricsLayer ? 12.5 : 14.0
        let lyricStep = Float(1.0 - exp(-lyricFadeRate * safeDt))
        lyricsLayerAlpha += (targetLyricA - lyricsLayerAlpha) * lyricStep
        if abs(lyricsLayerAlpha - targetLyricA) < 0.002 {
            lyricsLayerAlpha = targetLyricA
        }

        if artworkTransitionMix < 1.0 {
            // 约 0.72s 平滑 crossfade（对齐原版切歌纹理混合质感）
            artworkTransitionMix = min(1.0, artworkTransitionMix + Float(safeDt / 0.72))
            fluidDirty = true
        }
        // 播放时 1.0× 丝绸流淌；暂停时 0.22× 极轻柔呼吸，不会生硬定格
        backdropTimeSec += safeDt * (isPlayingBackdrop ? 1.0 : 0.22)

        let drawLyrics = lyricsLayerAlpha > 0.002
        // 仅在需要绘制歌词层时才在前台活动帧烘焙字形景深模糊，封面模式零字形 GPU 开销
        let bakedAtlasBlur = drawLyrics ? atlas.encodeBlurBakeIfNeeded(cmd: cmd) : false
        cmd.addCompletedHandler { [weak self] completedBuffer in
            if bakedAtlasBlur && completedBuffer.status != .completed {
                DispatchQueue.main.async {
                    self?.atlas.markBlurBakeFailed()
                }
            }
            self?.inflightSemaphore.signal()
        }

        // 1. 调色板平滑交叉渐变（供无封面回退背景与长音染色高光使用）
        let palAlpha = Float(1.0 - exp(-3.4 * safeDt))
        for i in 0..<6 {
            currentColors[i] += (targetColors[i] - currentColors[i]) * palAlpha
        }
        currentHighlight += (targetHighlight - currentHighlight) * palAlpha

        // 2. 构建当前帧实例数据（封面模式完全跳过，零 CPU/GPU 冗余开销）
        let mainBuf = mainInstanceBuffers[ringIdx]
        let emissiveBuf = emissiveInstanceBuffers[ringIdx]
        let edgeTopStart = min(1.0 - Self.minEdgeFadeSpan, clamp01(stageLayout.edgeTopStart ?? min(0.13, 92.0 / cssHeight)))
        let edgeTopSolid = max(edgeTopStart + Self.minEdgeFadeSpan, clamp01(stageLayout.edgeTopSolid ?? min(0.22, 158.0 / cssHeight)))
        let edgeBotEnd = max(Self.minEdgeFadeSpan, clamp01(stageLayout.edgeBotEnd ?? max(0.93, 1.0 - 50.0 / cssHeight)))
        let edgeBotSolid = min(edgeBotEnd - Self.minEdgeFadeSpan, clamp01(stageLayout.edgeBotSolid ?? max(0.79, 1.0 - 146.0 / cssHeight)))

        var mainCount = 0
        var emissiveCount = 0
        let bloomEnabled = drawLyrics && config.bloomIntensity > 0.005
        let wordSpringTuning = MetalWordSpring.Tuning(config: config)
        let layerAlphaScale = Double(lyricsLayerAlpha)

        if drawLyrics {
            let mainPtr = mainBuf.contents().bindMemory(to: MetalGlyphInstance.self, capacity: Self.maxInstances)
            let emissivePtr = emissiveBuf.contents().bindMemory(to: MetalGlyphInstance.self, capacity: Self.maxInstances)

            let states = scrollEngine.states
            let isBrowsing = scrollEngine.isBrowsing
            let topBlurStart = edgeTopSolid + Self.edgeBlurMargin
            let botBlurStart = edgeBotSolid - Self.edgeBlurMargin
            let maxEdgeBlurPx = max(config.maxDofBlurPx * 1.15, 7.5)

            let lineCount = contentWidthPx > 0 ? min(laidOut.count, states.count) : 0
            let padX = paddingX
            let leadX = contentLeftPx + padX
            let backingX = contentLeftPx + contentWidthPx - padX
            let transOpacity = stageLayout.widescreen ? 0.64 : 0.58

            let playbackLayout = getPlaybackLayout(nowSec: nowSec)
            if let interlude = playbackLayout.interlude {
                mainCount = appendInterludeDots(
                    ptr: mainPtr, count: mainCount, nowSec: nowSec,
                    interlude: interlude, states: states, layerAlpha: layerAlphaScale
                )
            }

            for i in 0..<lineCount {
                let item = laidOut[i]
                let st = states[i]
                let isInterludePastLine = (playbackLayout.interlude?.previousLineIndex == i)
                let isLineSelectedForLift = !isInterludePastLine && (
                    i == activeLineIndex
                    || (nowSec >= item.vocalStartSec && nowSec <= item.vocalEndSec)
                )
                let isOffscreen = (st.y + item.height < -90 || st.y > cssHeight + 100)

                if isLineSelectedForLift {
                    if !item.wasLineSelectedForLift && item.longNoteLiftReturnSpring.value < 1e-4 {
                        // 正常切入新行时瞬时就位（此时长音字尚未起势，pose=(0,0) 无任何跳变，保留完整起势波浪）
                        item.longNoteLiftReturnSpring.value = 1.0
                        item.longNoteLiftReturnSpring.velocity = 0.0
                    } else if item.longNoteLiftReturnSpring.value < 1.0 || abs(item.longNoteLiftReturnSpring.velocity) > 1e-4 {
                        item.longNoteLiftReturnSpring.step(target: 1.0, dt: dtSec)
                    }
                } else if item.longNoteLiftReturnSpring.value > 1e-4 || abs(item.longNoteLiftReturnSpring.velocity) > 1e-4 {
                    // 失焦或进入间奏时，与普通音节共用完全一致的 Apple (mass=1, k=14, c=7) 弹簧同步回落至 0pt
                    item.longNoteLiftReturnSpring.step(target: 0.0, dt: dtSec)
                }
                item.wasLineSelectedForLift = isLineSelectedForLift

                if isLineSelectedForLift || item.hasActiveOrdinaryLift {
                    var anyActive = false
                    for uIdx in item.ordinaryLiftUnits.indices {
                        let target = (isLineSelectedForLift && nowSec >= item.ordinaryLiftUnits[uIdx].startTime) ? 1.0 : 0.0
                        let moving = item.ordinaryLiftUnits[uIdx].spring.step(target: target, dt: dtSec)
                        if moving || item.ordinaryLiftUnits[uIdx].spring.value > 1e-4 {
                            anyActive = true
                        }
                    }
                    item.hasActiveOrdinaryLift = anyActive
                }

                if isOffscreen { continue }

                let linePivotX = centersLines
                    ? (contentLeftPx + contentWidthPx * 0.5)
                    : (item.isRightAligned ? backingX : leadX)
                let lineCenterY = st.y + item.height * 0.5
                let pressScale = st.pressScale
                let pressFade = st.pressFade
                let bgMarginX = min(16.0, max(6.0, padX - 12.0))
                let bgRawLeft = max(contentLeftPx + 8.0, leadX - bgMarginX)
                let bgRawRight = min(contentLeftPx + contentWidthPx - 8.0, backingX + bgMarginX)
                let bgRawW = max(16.0, bgRawRight - bgRawLeft)
                let bgRawH = item.height + 24.0
                let pressPivotX = bgRawLeft + bgRawW * 0.5
                let pressPivotY = lineCenterY

                if pressFade > 0.002 {
                    let scaledW = bgRawW * pressScale
                    let scaledH = bgRawH * pressScale
                    let bgX = pressPivotX - scaledW * 0.5
                    let bgY = pressPivotY - scaledH * 0.5
                    let bgAlpha = 0.08 * pressFade * layerAlphaScale
                    mainCount = pushInstance(
                        ptr: mainPtr, count: mainCount,
                        x: bgX, y: bgY, w: scaledW, h: scaledH,
                        u0: -scaledW * 0.5, v0: -scaledH * 0.5, u1: scaledW * 0.5, v1: scaledH * 0.5,
                        sweepEnabled: 0, baseAlpha: bgAlpha, hiAlpha: bgAlpha, dofLevel: 0,
                        sweepDistLeft: 0, sweepDistRight: 0, feather: 16.0 * pressScale, flags: 3.0
                    )
                }

                let vocalFocus = smoothstep01(1.0 + (nowSec - item.vocalStartSec) / Self.vocalFocusLeadSec)
                    * (1.0 - smoothstep01((nowSec - item.vocalEndSec) / Self.vocalFocusReleaseSec))

                var edgeBlurPx = 0.0
                if !isBrowsing && i != activeLineIndex {
                    let yNorm = lineCenterY / max(1.0, cssHeight)
                    let top = clamp01((topBlurStart - yNorm) / max(1e-5, topBlurStart - edgeTopStart))
                    let bottom = clamp01((yNorm - botBlurStart) / max(1e-5, edgeBotEnd - botBlurStart))
                    let edge = max(top, bottom)
                    edgeBlurPx = edge * edge * (3.0 - 2.0 * edge) * maxEdgeBlurPx
                }
                let effectiveBlur = max(st.blur, edgeBlurPx) * (1.0 - vocalFocus) * (1.0 - pressFade)
                let dofLevel = max(0.0, min(3.0, effectiveBlur / Self.dofPxPerLevel))

                let releaseWindow = max(1.8, config.releaseTailSec * 2.4)
                let isLineNearPlayback = (i == activeLineIndex)
                    || (nowSec >= item.vocalStartSec - 0.3 && nowSec <= item.vocalEndSec + releaseWindow)
                let pressAlphaMult = 1.0 - 0.15 * pressFade
                let lineAlpha = (st.opacity + (1.0 - st.opacity) * vocalFocus) * pressAlphaMult
                let lineScale = st.scale + (1.0 - st.scale) * vocalFocus
                let showGlow = bloomEnabled && (isLineNearPlayback || isBrowsing || st.blur < Self.dofPxPerLevel * 0.25)

                let baseAlpha = min(0.52 * lineAlpha, 0.175 + 0.175 * lineAlpha) * layerAlphaScale
                let releaseFade = smoothstep01((nowSec - item.vocalEndSec) / releaseWindow)
                let focusHold = clamp01((lineAlpha - 0.76) / 0.24)
                let sweepWeight = 1.0 - releaseFade * (1.0 - focusHold)
                let showSweep = nowSec >= item.sweep.startTime && sweepWeight > 0
                if showSweep { item.sweep.update(nowSec: nowSec) }
                let hiAlpha = (baseAlpha + (1.0 * lineAlpha * layerAlphaScale - baseAlpha) * sweepWeight)

                for s in item.syllables {
                    let baseBaselineY = st.y + s.rowY
                    for ch in s.chars {
                        guard let g = atlas.get(char: ch.char, fontSize: item.fontSize, fontWeight: item.fontWeight) else { continue }
                        let charPenX = s.x + ch.offsetX
                        let runIdx = item.sweep.glyphRuns[s.sweepGlyphOffset + ch.indexInSyllable]
                        let sweepRun = item.sweep.runs[runIdx]
                        let runFrontX = sweepRun.frontX
                        let sweepFrontX: Double? = (showSweep && nowSec >= sweepRun.startTime) ? runFrontX : nil

                        var glyphScale = 1.0
                        var shiftX = 0.0
                        var liftY = 0.0
                        var glow = 0.0
                        if let effect = ch.longNote {
                            let age = nowSec - effect.startTime
                            let returnGate = item.longNoteLiftReturnSpring.value
                            if returnGate > 1e-4 {
                                let pose = MetalWordSpring.sampleGlyph(
                                    timing: effect.timing,
                                    age: age,
                                    index: effect.index,
                                    tuning: wordSpringTuning,
                                    emphasisFactor: effect.emphasisFactor
                                )
                                let effectiveExpansion = pose.expansion * returnGate
                                glyphScale += wordSpringTuning.scaleGain * effectiveExpansion
                                shiftX = effect.stretchOffset * wordSpringTuning.shiftGain * effectiveExpansion
                                liftY = pose.liftY * returnGate
                            }
                            if showGlow {
                                glow = MetalWordSpring.sampleGlow(
                                    timing: effect.timing,
                                    age: age,
                                    tuning: wordSpringTuning,
                                    emphasisFactor: effect.emphasisFactor
                                )
                            }
                        } else {
                            let uIdx = ch.ordinaryLiftUnitIndex
                            if uIdx >= 0 && uIdx < item.ordinaryLiftUnits.count {
                                let liftProgress = item.ordinaryLiftUnits[uIdx].spring.value
                                if liftProgress > 1e-4 {
                                    liftY = -MetalWordSpring.settledLiftPx * liftProgress
                                }
                            }
                        }

                        let bounds = g.textBounds
                        let anchorX = charPenX + (bounds.map { ($0.left + $0.right) * 0.5 } ?? (ch.advance * 0.5))
                        let anchorY = baseBaselineY + (bounds?.bottom ?? 0.0)
                        mainCount = emitGlyphQuad(
                            ptr: mainPtr, count: mainCount, g: g,
                            penX: charPenX, baselineY: baseBaselineY,
                            scalePivotX: anchorX, scalePivotY: anchorY,
                            glyphScale: glyphScale, liftY: liftY,
                            linePivotX: linePivotX, linePivotY: lineCenterY, lineScale: lineScale,
                            pressPivotX: pressPivotX, pressPivotY: pressPivotY, pressScale: pressScale,
                            sweepFrontX: sweepFrontX, baseAlpha: baseAlpha, hiAlpha: hiAlpha, dofLevel: dofLevel,
                            feather: item.sweep.feather, flags: 0.0,
                            sweepOffsetX: s.sweepOffsetX, shiftX: shiftX
                        )

                        if glow > 0.002 {
                            emissiveCount = emitGlyphQuad(
                                ptr: emissivePtr, count: emissiveCount, g: g,
                                penX: charPenX, baselineY: baseBaselineY,
                                scalePivotX: anchorX, scalePivotY: anchorY,
                                glyphScale: glyphScale, liftY: liftY,
                                linePivotX: linePivotX, linePivotY: lineCenterY, lineScale: lineScale,
                                pressPivotX: pressPivotX, pressPivotY: pressPivotY, pressScale: pressScale,
                                sweepFrontX: sweepFrontX, baseAlpha: baseAlpha * glow, hiAlpha: hiAlpha * glow, dofLevel: 0.0,
                                feather: item.sweep.feather, flags: 1.0,
                                sweepOffsetX: s.sweepOffsetX, shiftX: shiftX
                            )
                        }
                    }
                }

                if !item.transChars.isEmpty {
                    let transAlpha = transOpacity * lineAlpha * layerAlphaScale
                    for tc in item.transChars {
                        guard let g = atlas.get(char: tc.char, fontSize: item.transFontSize, fontWeight: 700) else { continue }
                        let ty = st.y + tc.y
                        mainCount = emitGlyphQuad(
                            ptr: mainPtr, count: mainCount, g: g,
                            penX: tc.x, baselineY: ty,
                            scalePivotX: tc.x + g.inkWidth * 0.5, scalePivotY: ty - 5.0,
                            glyphScale: 1.0, liftY: 0,
                            linePivotX: linePivotX, linePivotY: lineCenterY, lineScale: lineScale,
                            pressPivotX: pressPivotX, pressPivotY: pressPivotY, pressScale: pressScale,
                            sweepFrontX: nil, baseAlpha: transAlpha, hiAlpha: transAlpha, dofLevel: dofLevel,
                            feather: 0, flags: 0.0
                        )
                    }
                }
            }

            if scrollIndicatorAlpha > 0.005 && lineCount > 0 {
                mainCount = appendBrowseScrollbar(
                    ptr: mainPtr,
                    count: mainCount,
                    scrollEngine: scrollEngine,
                    edgeTopSolid: edgeTopSolid,
                    edgeBotSolid: edgeBotSolid,
                    indicatorAlpha: scrollIndicatorAlpha * layerAlphaScale
                )
            }
        }

        let edgeMaskVec = SIMD4<Float>(Float(edgeTopStart), Float(edgeTopSolid), Float(edgeBotSolid), Float(edgeBotEnd))
        let backdropUniforms = makeFluidUniforms(config: config)

        // =====================================================================
        // PASS 0: 30Hz 原版风格真实封面 4 层旋转 + 4 级 Dual-Kawase 重度模糊缓存
        // =====================================================================
        if fluidTarget == nil || fluidBlurPyr.count < 4 { resizeFluidTarget() }
        if let fTarget = fluidTarget {
            let needsFluidUpdate = fluidDirty
                || elapsedPerfSec < lastFluidTime
                || (elapsedPerfSec - lastFluidTime >= Self.mobileFluidInterval - 0.0001)
                || abs(artworkTransitionMix - lastFluidMix) > 0.0005
                || config.scrimStrength != lastFluidScrim
                || config.bgSaturation != lastFluidSaturation
                || config.bgDepthContrast != lastFluidContrast
            if needsFluidUpdate {
                encodeFluidPass(cmd: cmd, target: fTarget, uniforms: backdropUniforms)
                fluidDirty = false
                lastFluidTime = elapsedPerfSec
                lastFluidMix = artworkTransitionMix
                lastFluidScrim = config.scrimStrength
                lastFluidSaturation = config.bgSaturation
                lastFluidContrast = config.bgDepthContrast
            }
        }

        // =====================================================================
        // PASS 1: Apple 轮廓外光 2-Pass 可分离高斯模糊（封面模式/无长音发光时完全跳过零开销）
        // =====================================================================
        let bloomSkipped = (emissiveCount == 0) || !bloomEnabled
            || emissiveTarget == nil || glowBlurTempTarget == nil || glowBlurTarget == nil
        if !bloomSkipped,
           let emTarget = emissiveTarget,
           let blurTemp = glowBlurTempTarget,
           let blurFinal = glowBlurTarget {
            encodeEmissiveAndGlowBlurPasses(
                cmd: cmd,
                emissiveTarget: emTarget,
                blurTempTarget: blurTemp,
                blurFinalTarget: blurFinal,
                emissiveBuffer: emissiveBuf,
                emissiveCount: emissiveCount,
                edgeMask: edgeMaskVec,
                glowRadiusPt: wordSpringTuning.glowRadiusPt
            )
        }

        // =====================================================================
        // PASS 2: 单次主屏幕合成（Pinch 扭曲 + 3 步色彩控制背景 + Apple 轮廓外光 + 歌词）
        // =====================================================================
        screenPassDesc.colorAttachments[0].loadAction = .clear
        screenPassDesc.colorAttachments[0].storeAction = .store
        if let enc = cmd.makeRenderCommandEncoder(descriptor: screenPassDesc) {
            // 2a. 原版风格 Pinch 流动扭曲 + 色彩分级 + 梯度抖动合成
            if let fTarget = fluidTarget, drawsBackdrop {
                enc.setRenderPipelineState(fluidCompositePipeline)
                var compFluidU = backdropUniforms
                enc.setFragmentBytes(&compFluidU, length: MemoryLayout<MetalFluidUniforms>.stride, index: 0)
                enc.setFragmentTexture(fTarget, index: 0)
                enc.setFragmentSamplerState(linearSampler, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }

            // 2b. Apple 5pt 轮廓高光合成（Additive 光学叠亮，随歌词层平滑淡入淡出）
            if !bloomSkipped, let glowTex = glowBlurTarget {
                enc.setRenderPipelineState(bloomCompositePipeline)
                enc.setFragmentTexture(glowTex, index: 0)
                enc.setFragmentSamplerState(linearSampler, index: 0)
                var compU = MetalBloomCompositeUniforms(
                    edgeMask: edgeMaskVec,
                    highlightColor: SIMD4<Float>(currentHighlight, 1.0),
                    intensity: Float(wordSpringTuning.glowOpacityMax) * lyricsLayerAlpha,
                    tintMix: Float(config.bloomTintMix)
                )
                enc.setFragmentBytes(&compU, length: MemoryLayout<MetalBloomCompositeUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }

            // 2c. 单次 Instanced Draw Call 绘出全部歌词、翻译、景深与间奏点
            if mainCount > 0, let tex0 = atlas.textures[0] {
                enc.setRenderPipelineState(glyphMainPipeline)
                var glyphU = MetalGlyphUniforms(
                    viewport: SIMD2<Float>(Float(cssWidth), Float(cssHeight)),
                    perspectiveDistance: Float(Self.glyphPerspectiveDistance),
                    edgeMask: edgeMaskVec
                )
                enc.setVertexBuffer(mainBuf, offset: 0, index: 0)
                enc.setVertexBytes(&glyphU, length: MemoryLayout<MetalGlyphUniforms>.stride, index: 1)
                enc.setFragmentBytes(&glyphU, length: MemoryLayout<MetalGlyphUniforms>.stride, index: 0)
                enc.setFragmentTexture(tex0, index: 0)
                enc.setFragmentTexture(atlas.textures[1] ?? tex0, index: 1)
                enc.setFragmentTexture(atlas.textures[2] ?? tex0, index: 2)
                enc.setFragmentTexture(atlas.textures[3] ?? tex0, index: 3)
                enc.setFragmentSamplerState(sharpAtlasSampler, index: 0)
                enc.setFragmentSamplerState(linearSampler, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: mainCount)
            }

            enc.endEncoding()
        }

        cmd.present(drawable)
        cmd.commit()
    }

    private func makeFluidUniforms(config: EngineConfigModel) -> MetalFluidUniforms {
        // 平滑 ease-out 切歌混合曲线
        let t = max(0.0, min(1.0, artworkTransitionMix))
        let smoothMix = t * t * (3.0 - 2.0 * t)
        return MetalFluidUniforms(
            fb0: SIMD4<Float>(currentColors[0], 1.0),
            fb1: SIMD4<Float>(currentColors[1], 1.0),
            fb2: SIMD4<Float>(currentColors[2], 1.0),
            fb3: SIMD4<Float>(currentColors[3], 1.0),
            resolution: SIMD2<Float>(Float(fbWidth), Float(fbHeight)),
            time: Float(backdropTimeSec),
            transitionMix: smoothMix,
            scrimStrength: Float(config.scrimStrength),
            bgSaturation: Float(config.bgSaturation),
            bgContrast: Float(config.bgDepthContrast),
            hasArtwork: hasArtworkTexture ? 1.0 : 0.0,
            lyricsMode: lyricsLayerAlpha
        )
    }

    private func encodeFluidPass(cmd: MTLCommandBuffer, target: MTLTexture, uniforms: MetalFluidUniforms) {
        // 0a. 4 层真实封面旋转铺底渲染到 target (~168x336)
        let rotPass = MTLRenderPassDescriptor()
        rotPass.colorAttachments[0].texture = target
        rotPass.colorAttachments[0].loadAction = .dontCare
        rotPass.colorAttachments[0].storeAction = .store
        if let enc = cmd.makeRenderCommandEncoder(descriptor: rotPass) {
            enc.setRenderPipelineState(fluidPipeline)
            var u = uniforms
            enc.setFragmentBytes(&u, length: MemoryLayout<MetalFluidUniforms>.stride, index: 0)
            enc.setFragmentTexture(sourceArtworkTex ?? destArtworkTex ?? fallbackArtTex, index: 0)
            enc.setFragmentTexture(destArtworkTex ?? fallbackArtTex, index: 1)
            enc.setFragmentSamplerState(linearSampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        // 0b. 4 级 Dual-Kawase 重度模糊金字塔（等效全屏 ~300pt 丝绸高斯模糊，彻底融化封面线条与文字）
        guard fluidBlurPyr.count == 4 else { return }
        let downOffsets: [Float] = [1.5, 2.0, 2.5, 3.0]
        var src: MTLTexture = target
        for level in 0..<4 {
            let dst = fluidBlurPyr[level]
            encodeBackdropKawase(cmd: cmd, pipeline: kawaseDownPipeline, src: src, dst: dst, offset: downOffsets[level])
            src = dst
        }
        let upOffsets: [Float] = [2.5, 2.0, 1.5, 1.0]
        for idx in (0..<4).reversed() {
            let dst: MTLTexture = (idx == 0) ? target : fluidBlurPyr[idx - 1]
            encodeBackdropKawase(cmd: cmd, pipeline: kawaseUpPipeline, src: src, dst: dst, offset: upOffsets[3 - idx])
            src = dst
        }
    }

    private func encodeBackdropKawase(
        cmd: MTLCommandBuffer,
        pipeline: MTLRenderPipelineState,
        src: MTLTexture,
        dst: MTLTexture,
        offset: Float
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentSamplerState(linearSampler, index: 0)
        var u = MetalBackdropKawaseUniforms(
            halfPixel: SIMD2<Float>(0.5 / Float(max(1, dst.width)), 0.5 / Float(max(1, dst.height))),
            offset: offset
        )
        enc.setFragmentBytes(&u, length: MemoryLayout<MetalBackdropKawaseUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func encodeEmissiveAndGlowBlurPasses(
        cmd: MTLCommandBuffer,
        emissiveTarget: MTLTexture,
        blurTempTarget: MTLTexture,
        blurFinalTarget: MTLTexture,
        emissiveBuffer: MTLBuffer,
        emissiveCount: Int,
        edgeMask: SIMD4<Float>,
        glowRadiusPt: Double
    ) {
        guard let tex0 = atlas.textures[0] else { return }

        // 1a. Emissive silhouette pass (.max 混合防止相邻字形框交叠处叠加亮条)
        let emPass = MTLRenderPassDescriptor()
        emPass.colorAttachments[0].texture = emissiveTarget
        emPass.colorAttachments[0].loadAction = .clear
        emPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        emPass.colorAttachments[0].storeAction = .store
        if let enc = cmd.makeRenderCommandEncoder(descriptor: emPass) {
            enc.setRenderPipelineState(glyphEmissivePipeline)
            var glyphU = MetalGlyphUniforms(
                viewport: SIMD2<Float>(Float(cssWidth), Float(cssHeight)),
                perspectiveDistance: Float(Self.glyphPerspectiveDistance),
                edgeMask: edgeMask
            )
            enc.setVertexBuffer(emissiveBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&glyphU, length: MemoryLayout<MetalGlyphUniforms>.stride, index: 1)
            enc.setFragmentBytes(&glyphU, length: MemoryLayout<MetalGlyphUniforms>.stride, index: 0)
            enc.setFragmentTexture(tex0, index: 0)
            enc.setFragmentTexture(atlas.textures[1] ?? tex0, index: 1)
            enc.setFragmentTexture(atlas.textures[2] ?? tex0, index: 2)
            enc.setFragmentTexture(atlas.textures[3] ?? tex0, index: 3)
            enc.setFragmentSamplerState(sharpAtlasSampler, index: 0)
            enc.setFragmentSamplerState(linearSampler, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: emissiveCount)
            enc.endEncoding()
        }

        // 1b & 1c. 可分离 1D 高斯模糊：sigma = 0.68 * shadowRadius，覆盖 ±2.4σ (14 步)，贴边核心对齐真机 CALayer.shadowRadius
        let sigmaPt = 0.68 * glowRadiusPt
        let stepPt = (2.4 * sigmaPt) / 14.0
        let stepUvX = Float(stepPt / max(1.0, cssWidth))
        let stepUvY = Float(stepPt / max(1.0, cssHeight))

        encodeGlowBlurPass(
            cmd: cmd,
            src: emissiveTarget,
            dst: blurTempTarget,
            stepUv: SIMD2<Float>(stepUvX, 0)
        )
        encodeGlowBlurPass(
            cmd: cmd,
            src: blurTempTarget,
            dst: blurFinalTarget,
            stepUv: SIMD2<Float>(0, stepUvY)
        )
    }

    private func encodeGlowBlurPass(
        cmd: MTLCommandBuffer,
        src: MTLTexture,
        dst: MTLTexture,
        stepUv: SIMD2<Float>
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(glowBlurPipeline)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentSamplerState(linearSampler, index: 0)
        var u = MetalGlowBlurUniforms(stepUv: stepUv)
        enc.setFragmentBytes(&u, length: MemoryLayout<MetalGlowBlurUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

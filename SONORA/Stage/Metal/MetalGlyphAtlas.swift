import CoreGraphics
import CoreText
import Foundation
import Metal
import MetalPerformanceShaders
import UIKit
import simd

// MARK: - CoreText 排版度量 + Metal 高清字形图集与全分辨率 MPS 精确高斯 3 级景深模糊

struct MetalGlyphTextBounds {
    let left: Double
    let right: Double
    let top: Double
    let bottom: Double
}

struct MetalGlyphMetric {
    let key: String
    let bearingLeft: Double
    let ascent: Double
    let inkWidth: Double
    let inkHeight: Double
    let textBounds: MetalGlyphTextBounds?
    let padCss: Double
    let inkU0: Double
    let inkV0: Double
    let inkU1: Double
    let inkV1: Double
    let cellU0: Double
    let cellV0: Double
    let cellU1: Double
    let cellV1: Double
    let uvPerCssX: Double
    let uvPerCssY: Double
}

struct MetalGlyphRequest {
    let char: String
    let fontSize: Double
    let fontWeight: Int
}

struct MetalTextMeasurement {
    let width: Double
    let actualBoundingBoxLeft: Double
    let actualBoundingBoxRight: Double
    let actualBoundingBoxAscent: Double
    let actualBoundingBoxDescent: Double
}

struct MetalKawaseUniforms {
    var halfPixel: SIMD2<Float>
    var offset: Float
    var pad: Float = 0
}

/// CoreText 精确文字度量辅助器（等价 CanvasRenderingContext2D.measureText，且缓存 UIFont/CTFont 零重复开销）
final class MetalTextMeasurer {
    private var fontCache: [String: UIFont] = [:]

    func font(size: Double, weight: Int) -> UIFont {
        let key = "\(weight):\(Int(round(size * 10)))"
        if let cached = fontCache[key] { return cached }
        let uiWeight: UIFont.Weight = weight >= 700 ? .bold : .semibold
        let f = UIFont.systemFont(ofSize: CGFloat(size), weight: uiWeight)
        fontCache[key] = f
        return f
    }

    func measure(_ text: String, fontSize: Double, fontWeight: Int) -> MetalTextMeasurement {
        let f = font(size: fontSize, weight: fontWeight)
        let attr = NSAttributedString(string: text, attributes: [.font: f])
        let line = CTLineCreateWithAttributedString(attr)
        let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
        let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        if bounds.isNull || bounds.isEmpty {
            return MetalTextMeasurement(
                width: advance,
                actualBoundingBoxLeft: 0,
                actualBoundingBoxRight: advance,
                actualBoundingBoxAscent: fontSize * 0.85,
                actualBoundingBoxDescent: fontSize * 0.22
            )
        }
        return MetalTextMeasurement(
            width: advance,
            actualBoundingBoxLeft: Double(-bounds.minX),
            actualBoundingBoxRight: Double(bounds.maxX),
            actualBoundingBoxAscent: Double(bounds.maxY),
            actualBoundingBoxDescent: Double(-bounds.minY)
        )
    }
}

final class MetalGlyphAtlas {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let downPipeline: MTLRenderPipelineState
    private let upPipeline: MTLRenderPipelineState
    private let linearSampler: MTLSamplerState
    private let measurer: MetalTextMeasurer

    private var glyphs: [String: MetalGlyphMetric] = [:]
    /// [sharpTex, blur1, blur2, blur3]
    private(set) var textures: [MTLTexture?] = [nil, nil, nil, nil]
    private var atlasWidth: Int = 0
    private var atlasHeight: Int = 0
    private var atlasScale: Double = 2.5
    private var mobileTypography: Bool = true
    /// 景深 3 级模糊纹理与 Mipmap 延迟到前台渲染帧的同一 CommandBuffer 内烘焙，
    /// 彻底杜绝后台切歌/退后台瞬间触发 MTLCommandBufferError.notPermitted 导致模糊行变成未初始化显存马赛克
    private(set) var needsBlurBake: Bool = false
    /// 缓存不同 sigma 的 MPSImageGaussianBlur 内核，避免切歌重复编译
    private var gaussianKernelCache: [Int: MPSImageGaussianBlur] = [:]

    init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        downPipeline: MTLRenderPipelineState,
        upPipeline: MTLRenderPipelineState,
        linearSampler: MTLSamplerState,
        measurer: MetalTextMeasurer
    ) {
        self.device = device
        self.commandQueue = commandQueue
        self.downPipeline = downPipeline
        self.upPipeline = upPipeline
        self.linearSampler = linearSampler
        self.measurer = measurer
    }

    static func keyOf(char: String, fontSize: Double, fontWeight: Int) -> String {
        "\(fontWeight):\(Int(round(fontSize * 10))):\(char)"
    }

    func get(char: String, fontSize: Double, fontWeight: Int) -> MetalGlyphMetric? {
        glyphs[Self.keyOf(char: char, fontSize: fontSize, fontWeight: fontWeight)]
    }

    func getSpecial(_ name: String) -> MetalGlyphMetric? {
        glyphs[name]
    }

    /// 每次切歌或视口字号变化时执行一次（绝不在逐帧渲染中调用）：
    /// CoreText 高清 2.5× 光栅化 + 真实像素墨迹包络测量 + GPU Dual-Kawase 3 级景深模糊预烘焙 + Mipmap 生成
    func build(requests: [MetalGlyphRequest], mobileTypography: Bool = true) {
        var uniqueMap: [String: MetalGlyphRequest] = [:]
        var orderedKeys: [String] = []
        for r in requests {
            if r.char.isEmpty || MetalUnicode.isWhitespaceOnly(r.char) { continue }
            let k = Self.keyOf(char: r.char, fontSize: r.fontSize, fontWeight: r.fontWeight)
            if uniqueMap[k] == nil {
                uniqueMap[k] = r
                orderedKeys.append(k)
            }
        }

        if orderedKeys.isEmpty {
            releaseTextures()
            glyphs.removeAll()
            return
        }

        if textures[0] != nil,
           self.mobileTypography == mobileTypography,
           glyphs.count == orderedKeys.count + 2,
           orderedKeys.allSatisfy({ glyphs[$0] != nil }) {
            return
        }

        let maxTexSize = 4096
        let padCss: Double = 24

        struct MeasuredGlyph {
            let key: String
            let special: String?
            let req: MetalGlyphRequest?
            let bearingLeft: Double
            let ascent: Double
            let inkWidth: Double
            let inkHeight: Double
            let textBounds: MetalGlyphTextBounds?
            var cellW: Int = 0
            var cellH: Int = 0
            var x: Int = 0
            var y: Int = 0
        }

        var measured: [MeasuredGlyph] = [
            MeasuredGlyph(
                key: "__DOT__",
                special: "__DOT__",
                req: nil,
                bearingLeft: 14,
                ascent: 14,
                inkWidth: 28,
                inkHeight: 28,
                textBounds: nil
            ),
            MeasuredGlyph(
                key: "__PILL__",
                special: "__PILL__",
                req: nil,
                bearingLeft: 0,
                ascent: 0,
                inkWidth: 16,
                inkHeight: 16,
                textBounds: nil
            ),
        ]
        measured.reserveCapacity(orderedKeys.count + 2)

        for key in orderedKeys {
            guard let req = uniqueMap[key] else { continue }
            let tm = measurer.measure(req.char, fontSize: req.fontSize, fontWeight: req.fontWeight)
            let left = max(0, ceil(tm.actualBoundingBoxLeft)) + 1.5
            let right = max(tm.width, ceil(tm.actualBoundingBoxRight)) + 1.5
            let ascent = max(req.fontSize * 0.85, ceil(tm.actualBoundingBoxAscent)) + 2.0
            let descent = max(req.fontSize * 0.25, ceil(tm.actualBoundingBoxDescent)) + 2.0

            measured.append(MeasuredGlyph(
                key: key,
                special: nil,
                req: req,
                bearingLeft: left,
                ascent: ascent,
                inkWidth: max(2.0, left + right),
                inkHeight: max(2.0, ascent + descent),
                textBounds: MetalGlyphTextBounds(
                    left: -tm.actualBoundingBoxLeft,
                    right: tm.actualBoundingBoxRight,
                    top: -tm.actualBoundingBoxAscent,
                    bottom: tm.actualBoundingBoxDescent
                )
            ))
        }

        measured.sort { $0.inkHeight > $1.inkHeight }

        func tryPack(texW: Int, texH: Int, scale: Double) -> Bool {
            var curX = 2
            var curY = 2
            var shelfH = 0
            for i in measured.indices {
                let cw = Int(ceil((measured[i].inkWidth + padCss * 2.0) * scale))
                let ch = Int(ceil((measured[i].inkHeight + padCss * 2.0) * scale))
                if cw + 4 > texW { return false }
                if curX + cw + 2 > texW {
                    curX = 2
                    curY += shelfH + 2
                    shelfH = 0
                }
                if curY + ch + 2 > texH { return false }
                measured[i].cellW = cw
                measured[i].cellH = ch
                measured[i].x = curX
                measured[i].y = curY
                curX += cw + 2
                if ch > shelfH { shelfH = ch }
            }
            return true
        }

        let candidateSizes: [(Int, Int)] = [(2048, 1024), (2048, 2048), (4096, 2048), (maxTexSize, maxTexSize)]
        let candidateScales: [Double] = [2.5, 2.25, 2.0, 1.75, 1.5, 1.25, 1.0, 0.75]
        var chosenSize: (Int, Int)?
        var atlasScale: Double = 2.5
        for scale in candidateScales {
            if let size = candidateSizes.first(where: { tryPack(texW: $0.0, texH: $0.1, scale: scale) }) {
                chosenSize = size
                atlasScale = scale
                break
            }
        }
        guard let (chosenW, chosenH) = chosenSize else { return }

        releaseTextures()
        glyphs.removeAll(keepingCapacity: true)
        atlasWidth = chosenW
        atlasHeight = chosenH
        self.atlasScale = atlasScale

        // 创建单通道 8-bit 灰度离屏位图上下文（显存较 RGBA8 降低 75%，row 0 即图像顶部，与 Metal 纹理 v=0 完全对齐）
        let bytesPerRow = chosenW
        var pixelBuffer = [UInt8](repeating: 0, count: bytesPerRow * chosenH)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let bitmapInfo = CGImageAlphaInfo.none.rawValue

        pixelBuffer.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: baseAddress,
                    width: chosenW,
                    height: chosenH,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(true)
            ctx.setShouldSmoothFonts(true)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.setFillColor(CGColor(gray: 1.0, alpha: 1.0))

            let padPx = padCss * atlasScale

            for g in measured {
                let inkPxX = Double(g.x) + padPx
                let inkPxY = Double(g.y) + padPx
                let inkPxW = g.inkWidth * atlasScale
                let inkPxH = g.inkHeight * atlasScale

                if g.special == "__DOT__" {
                    let cx = inkPxX + inkPxW * 0.5
                    let cgCy = Double(chosenH) - (inkPxY + inkPxH * 0.5)
                    let r = (g.inkWidth * 0.45) * atlasScale
                    ctx.fillEllipse(in: CGRect(x: cx - r, y: cgCy - r, width: r * 2, height: r * 2))
                } else if g.special == "__PILL__" {
                    let cgY = Double(chosenH) - (inkPxY + inkPxH)
                    let rect = CGRect(x: inkPxX, y: cgY, width: inkPxW, height: inkPxH)
                    let path = CGPath(roundedRect: rect, cornerWidth: 4.0 * atlasScale, cornerHeight: 4.0 * atlasScale, transform: nil)
                    ctx.addPath(path)
                    ctx.fillPath()
                } else if let req = g.req {
                    let scaledFont = measurer.font(size: req.fontSize * atlasScale, weight: req.fontWeight)
                    let attr = NSAttributedString(
                        string: req.char,
                        attributes: [
                            .font: scaledFont,
                            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1.0, alpha: 1.0),
                        ]
                    )
                    let ctLine = CTLineCreateWithAttributedString(attr)
                    let penX = inkPxX + g.bearingLeft * atlasScale
                    let topBaselineY = inkPxY + g.ascent * atlasScale
                    let cgBaselineY = Double(chosenH) - topBaselineY
                    ctx.saveGState()
                    ctx.textMatrix = .identity
                    ctx.textPosition = CGPoint(x: penX, y: cgBaselineY)
                    CTLineDraw(ctLine, ctx)
                    ctx.restoreGState()
                }
            }
        }

        // 扫描真实墨迹像素边界（汉字长音动画依赖精确侧边留白）并写入 GlyphMetric 字典
        let padPx = padCss * atlasScale
        let invW = 1.0 / Double(chosenW)
        let invH = 1.0 / Double(chosenH)

        for g in measured {
            let inkPxX = Double(g.x) + padPx
            let inkPxY = Double(g.y) + padPx
            let inkPxW = g.inkWidth * atlasScale
            let inkPxH = g.inkHeight * atlasScale

            var textBounds = g.textBounds
            if mobileTypography, let req = g.req, req.fontWeight >= 700, MetalUnicode.containsHan(req.char) {
                if let raster = readRasterInkBounds(
                    pixels: pixelBuffer,
                    texW: chosenW,
                    texH: chosenH,
                    x: inkPxX,
                    y: inkPxY,
                    width: inkPxW,
                    height: inkPxH
                ) {
                    let penX = inkPxX + g.bearingLeft * atlasScale
                    let baselineY = inkPxY + g.ascent * atlasScale
                    textBounds = MetalGlyphTextBounds(
                        left: (raster.left - penX) / atlasScale,
                        right: (raster.right - penX) / atlasScale,
                        top: (raster.top - baselineY) / atlasScale,
                        bottom: (raster.bottom - baselineY) / atlasScale
                    )
                }
            }

            glyphs[g.key] = MetalGlyphMetric(
                key: g.key,
                bearingLeft: g.bearingLeft,
                ascent: g.ascent,
                inkWidth: g.inkWidth,
                inkHeight: g.inkHeight,
                textBounds: textBounds,
                padCss: padCss,
                inkU0: inkPxX * invW,
                inkV0: inkPxY * invH,
                inkU1: (inkPxX + inkPxW) * invW,
                inkV1: (inkPxY + inkPxH) * invH,
                cellU0: Double(g.x) * invW,
                cellV0: Double(g.y) * invH,
                cellU1: Double(g.x + g.cellW) * invW,
                cellV1: Double(g.y + g.cellH) * invH,
                uvPerCssX: atlasScale * invW,
                uvPerCssY: atlasScale * invH
            )
        }

        // 创建锐利单通道 R8 主图集纹理（带 Mipmap，显存降低 75%，并供全分辨率 MPS 精确高斯直接采样）
        let mipCount = Int(floor(log2(Double(max(chosenW, chosenH))))) + 1
        let sharpDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: chosenW,
            height: chosenH,
            mipmapped: true
        )
        sharpDesc.mipmapLevelCount = mipCount
        sharpDesc.usage = [.shaderRead]
        sharpDesc.storageMode = .shared
        guard let sharpTex = device.makeTexture(descriptor: sharpDesc) else { return }
        sharpTex.replace(
            region: MTLRegionMake2D(0, 0, chosenW, chosenH),
            mipmapLevel: 0,
            withBytes: pixelBuffer,
            bytesPerRow: bytesPerRow
        )

        // 仅在 CPU 端上传 .shared 清晰主图集纹理（任何前后台状态 100% 安全，不触发后台 GPU 提交）；
        // 3 级全分辨率 MPS 精确高斯模糊与 Mipmap 生成统一延迟至前台活动渲染帧内编码，并校验 CommandBuffer 完成状态
        textures = [sharpTex, sharpTex, sharpTex, sharpTex]
        needsBlurBake = true
        self.mobileTypography = mobileTypography
    }

    /// 回到前台时强制标记重新烘焙景深模糊纹理，防止后台期间系统回收或异常状态污染 .private 模糊切片
    func invalidateBlurTextures() {
        guard let sharpTex = textures[0] else { return }
        textures = [sharpTex, sharpTex, sharpTex, sharpTex]
        needsBlurBake = true
    }

    /// 若后台切换边界导致 CommandBuffer 未正常完成，回退清晰图集并在下一前台活动帧自动重试烘焙
    func markBlurBakeFailed() {
        guard let sharpTex = textures[0] else { return }
        textures = [sharpTex, sharpTex, sharpTex, sharpTex]
        needsBlurBake = true
    }

    private func gaussianKernel(sigmaPx: Float) -> MPSImageGaussianBlur {
        let clamped = max(0.5, sigmaPx)
        let key = Int(round(clamped * 20.0))
        if let cached = gaussianKernelCache[key] {
            return cached
        }
        let kernel = MPSImageGaussianBlur(device: device, sigma: clamped)
        kernel.edgeMode = .zero
        gaussianKernelCache[key] = kernel
        return kernel
    }

    /// 在前台活动渲染帧的同一 MTLCommandBuffer 内，使用 Apple 硬件级 MPSImageGaussianBlur
    /// 全分辨率级联烘焙 3 级精确连续高斯景深图集（1:1 对齐原版 CoreAnimation gaussianBlur，零降采样马赛克/网格重影）
    @discardableResult
    func encodeBlurBakeIfNeeded(cmd: MTLCommandBuffer) -> Bool {
        guard needsBlurBake, let sharpTex = textures[0], atlasWidth > 0, atlasHeight > 0 else {
            return false
        }
        guard let b1 = makeBlurTexture(width: atlasWidth, height: atlasHeight),
              let b2 = makeBlurTexture(width: atlasWidth, height: atlasHeight),
              let b3 = makeBlurTexture(width: atlasWidth, height: atlasHeight) else {
            textures = [sharpTex, sharpTex, sharpTex, sharpTex]
            needsBlurBake = true
            return false
        }

        // 目标逻辑 pt 高斯标准差（3σ_max = 17.4pt < padCss 24pt，100% 零串字）：
        // Level 1: 1.75pt（紧邻行丝滑柔焦）
        // Level 2: 3.60pt（中距行奶油散景，级联增量 sqrt(3.60^2 - 1.75^2) ≈ 3.146pt）
        // Level 3: 5.80pt（远景行柔和云雾，级联增量 sqrt(5.80^2 - 3.60^2) ≈ 4.548pt）
        let scale = Float(atlasScale)
        let k1 = gaussianKernel(sigmaPx: 1.75 * scale)
        let k2 = gaussianKernel(sigmaPx: 3.146 * scale)
        let k3 = gaussianKernel(sigmaPx: 4.548 * scale)

        k1.encode(commandBuffer: cmd, sourceTexture: sharpTex, destinationTexture: b1)
        k2.encode(commandBuffer: cmd, sourceTexture: b1, destinationTexture: b2)
        k3.encode(commandBuffer: cmd, sourceTexture: b2, destinationTexture: b3)

        if let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: sharpTex)
            blit.endEncoding()
        }

        textures = [sharpTex, b1, b2, b3]
        needsBlurBake = false
        return true
    }

    private func readRasterInkBounds(
        pixels: [UInt8],
        texW: Int,
        texH: Int,
        x: Double,
        y: Double,
        width: Double,
        height: Double
    ) -> MetalGlyphTextBounds? {
        let x0 = max(0, Int(floor(x)))
        let y0 = max(0, Int(floor(y)))
        let x1 = min(texW, Int(ceil(x + width)))
        let y1 = min(texH, Int(ceil(y + height)))
        guard x1 > x0, y1 > y0 else { return nil }

        var left = x1
        var right = x0
        var top = y1
        var bottom = y0

        for row in y0..<y1 {
            let rowOffset = row * texW
            for col in x0..<x1 {
                if pixels[rowOffset + col] < 32 { continue }
                if col < left { left = col }
                if col + 1 > right { right = col + 1 }
                if row < top { top = row }
                if row + 1 > bottom { bottom = row + 1 }
            }
        }
        guard right > left else { return nil }
        return MetalGlyphTextBounds(
            left: Double(left),
            right: Double(right),
            top: Double(top),
            bottom: Double(bottom)
        )
    }

    private func makeBlurTexture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: max(2, width),
            height: max(2, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    func releaseTextures() {
        textures = [nil, nil, nil, nil]
        needsBlurBake = false
    }
}

import Foundation
import SwiftUI
import UIKit
import simd

typealias EngineConfigModel = EngineConfig

// MARK: - 原生 Metal 120Hz 歌词舞台数据模型与常量（1:1 翻译自 src/core/lyrics/types.ts 与 src/core/config.ts）

enum MetalLyricRole: String, Equatable {
    case lead
    case backing
}

enum MetalLangTag: String, Equatable, Hashable {
    case zh
    case en
    case other
}

final class MetalLyricSyllable {
    let id: String
    var text: String
    let startTime: Double
    let endTime: Double
    let lang: MetalLangTag
    var hasTrailingSpace: Bool

    init(
        id: String,
        text: String,
        startTime: Double,
        endTime: Double,
        lang: MetalLangTag,
        hasTrailingSpace: Bool
    ) {
        self.id = id
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.lang = lang
        self.hasTrailingSpace = hasTrailingSpace
    }
}

final class MetalLyricLine {
    let id: String
    var index: Int
    let startTime: Double
    let endTime: Double
    let role: MetalLyricRole
    let alignmentRight: Bool?
    var translation: String?
    let syllables: [MetalLyricSyllable]

    init(
        id: String,
        index: Int,
        startTime: Double,
        endTime: Double,
        role: MetalLyricRole,
        alignmentRight: Bool? = nil,
        translation: String? = nil,
        syllables: [MetalLyricSyllable]
    ) {
        self.id = id
        self.index = index
        self.startTime = startTime
        self.endTime = endTime
        self.role = role
        self.alignmentRight = alignmentRight
        self.translation = translation
        self.syllables = syllables
    }
}

struct MetalExtractedPalette: Equatable {
    /// 6 个归一化 sRGB 颜色 [0..1]
    var colors: [SIMD3<Float>]
    /// 高光颜色 [0..1]
    var highlightColor: SIMD3<Float>

    static let fallback = MetalExtractedPalette(
        colors: [
            SIMD3<Float>(0.10, 0.14, 0.24),
            SIMD3<Float>(0.14, 0.19, 0.30),
            SIMD3<Float>(0.08, 0.11, 0.19),
            SIMD3<Float>(0.18, 0.15, 0.28),
            SIMD3<Float>(0.12, 0.16, 0.26),
            SIMD3<Float>(0.06, 0.08, 0.15),
        ],
        highlightColor: SIMD3<Float>(0.76, 0.86, 1.0)
    )

    private static func toSIMD3(_ color: Color) -> SIMD3<Float> {
        var r: CGFloat = 0.08
        var g: CGFloat = 0.10
        var b: CGFloat = 0.16
        var a: CGFloat = 1.0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD3<Float>(Float(max(0, min(1, r))), Float(max(0, min(1, g))), Float(max(0, min(1, b))))
    }

    static func fromAlbumPalette(_ palette: AlbumPalette) -> MetalExtractedPalette {
        var cols: [SIMD3<Float>] = palette.colors.prefix(6).map { toSIMD3($0) }
        while cols.count < 6 {
            cols.append(cols.last ?? SIMD3<Float>(0.08, 0.10, 0.16))
        }
        return MetalExtractedPalette(
            colors: cols,
            highlightColor: toSIMD3(palette.highlight)
        )
    }
}

struct MetalStageLayout: Equatable {
    var contentLeftPx: Double = 0
    var contentWidthPx: Double = 402
    var edgeTopStart: Double?
    var edgeTopSolid: Double?
    var edgeBotSolid: Double?
    var edgeBotEnd: Double?
    var showTranslation: Bool = true
    var mobileTypography: Bool = true
    var widescreen: Bool = false
}

// MARK: - 1:1 对齐 src/core/config.ts 的运动学与长音常量

enum MetalLongNoteConstants {
    static func characterLimit(for lang: MetalLangTag) -> Int {
        switch lang {
        case .zh: return 7
        case .en: return 7
        case .other: return 7
        }
    }

    /// 轻柔起步线性强调系数（B 方案）：英文超出门槛 0s -> 1.0s 线性映射 0.25 -> 1.0
    static let emphasisFloor: Double = 0.25
    static let emphasisRampSec: Double = 1.00
    /// 中文一旦通过字数门槛，按总演唱时长相对单字基准 (zhBase) 0s -> 2.0s 单调爬升 0.35 -> 1.0，避免多字长句反比单字暗矮
    static let zhEmphasisFloor: Double = 0.35
    static let zhEmphasisDurationRampSec: Double = 2.00

    static let minEnglishLongNoteDurationSec: Double = 0.50
    /// 对齐 Apple Music `Specs.lineProgressionGradientFeather = 30.0 pt` (0x917b20 / 0x97b258)
    static let lyricSweepFeatherPt: Double = 30.0

    /// 对齐 Apple Music `Specs.liftSpringTimingParameters()` (0x977910 / 0x9579d0)
    /// `UISpringTimingParameters(mass: 1.0, stiffness: 14.0, damping: 7.0, initialVelocity: .zero)`
    static let ordinaryLiftMass: Double = 1.0
    static let ordinaryLiftStiffness: Double = 14.0
    static let ordinaryLiftDamping: Double = 7.0

    static let hanTrackingEm: Double = 0.105
    static let englishLongNoteTrackingEm: Double = 0.048
    static let englishLongNoteGapPerInkWidth: Double = 0.055
}

// MARK: - 通用 Unicode 字符分类工具（等价 JS 正则 \p{Script=Han} 等）

enum MetalUnicode {
    @inline(__always)
    static func isHanScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x3400...0x4DBF).contains(v)
            || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0x20000...0x2EBEF).contains(v)
            || (0x30000...0x323AF).contains(v)
    }

    @inline(__always)
    static func containsHan(_ s: String) -> Bool {
        s.unicodeScalars.contains(where: isHanScalar)
    }

    @inline(__always)
    static func isLatinOrDigitScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if (0x0030...0x0039).contains(v) || (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
            return true
        }
        if (0x00C0...0x024F).contains(v) || (0x1E00...0x1EFF).contains(v) {
            return true
        }
        return scalar.properties.generalCategory == .decimalNumber
    }

    @inline(__always)
    static func containsLatinOrDigit(_ s: String) -> Bool {
        s.unicodeScalars.contains(where: isLatinOrDigitScalar)
    }

    @inline(__always)
    static func isWhitespaceOnly(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    @inline(__always)
    static func startsWithWhitespace(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(first)
    }

    @inline(__always)
    static func endsWithWhitespace(_ s: String) -> Bool {
        guard let last = s.unicodeScalars.last else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(last)
    }

    @inline(__always)
    static func isPunctuationMarkOrFormatOnly(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        return s.unicodeScalars.allSatisfy { scalar in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return true }
            switch scalar.properties.generalCategory {
            case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
                 .initialPunctuation, .finalPunctuation, .otherPunctuation,
                 .nonspacingMark, .spacingMark, .enclosingMark, .format:
                return true
            default:
                return false
            }
        }
    }

    @inline(__always)
    static func isLetterOrNumber(_ s: String) -> Bool {
        s.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        }
    }

    @inline(__always)
    static func isMarkFormatOrSpace(_ s: String) -> Bool {
        s.unicodeScalars.contains { scalar in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return true }
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark, .format:
                return true
            default:
                return false
            }
        }
    }

    @inline(__always)
    static func isLatinOrASCII(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.isASCII || isLatinOrDigitScalar($0) }
    }

    static func detectLang(_ text: String) -> MetalLangTag {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .other }
        if containsHan(trimmed) { return .zh }
        if containsLatinOrDigit(trimmed) { return .en }
        return .other
    }
}

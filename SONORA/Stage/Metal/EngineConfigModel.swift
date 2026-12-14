import Foundation

enum ZhTriggerMode: String, Codable, CaseIterable, Identifiable {
    case unit
    case phrase
    case char

    var id: String { rawValue }

    var label: String {
        switch self {
        case .unit: return "整段连续"
        case .phrase: return "语义词块"
        case .char: return "单字独立"
        }
    }
}

/// 1:1 对齐 Apple Music (iOS 26.1) 歌词动效参数，同时保留 WebGL2 桥接兼容键名
struct EngineConfig: Codable, Equatable {
    // 触发门槛：英文对齐 Apple (D > 1.0s, <= 7字)，中文保留实测最佳 (1.20 + (n-1)*0.60, <= 7字)
    var zhBaseDurationSec: Double = 1.20
    var zhStepDurationSec: Double = 0.60
    var enWordDurationSec: Double = 1.00

    var zhTriggerMode: ZhTriggerMode = .unit
    // 对齐 Apple Specs.emphasizingScaleRange = 1.00...1.14 (0x917c48)
    var longNoteScale: Double = 1.14
    // 对齐 Apple 整词弹簧响应上限 min(D, 3.0) (0x95c868)
    var longNoteRiseSec: Double = 3.00
    // 回落余韵倍率：1.00× = 与起势同弹簧响应 (0x9564f8)，唱完后自然余韵落回
    var longNoteRecoverySec: Double = 1.00
    var longNoteExpansionStrength: Double = 1.00
    var longNoteLiftStrength: Double = 1.05
    var longNoteShiftStrength: Double = 1.00
    // WebGL2 兼容字段（Metal 轮廓外光不再使用聚光宽度）
    var lensSigma: Double = 1.00
    var releaseTailSec: Double = 2.00
    // 唱后退光余韵倍率：1.00× = Apple deglowTask (mass=1, stiffness=14, damping=7, 0x95e8a8)
    var unitReleaseSec: Double = 1.00

    // Apple 5pt 紧致轮廓高光（glowRadius = 5.0 pt 对齐 0x91861c，默认强度 0.50 兼顾亮/暗背景通透感）
    var bloomIntensity: Double = 0.50
    var bloomRadius: Double = 5.00
    var bloomTintMix: Double = 0.00

    var springStiffness: Double = 175.0
    var springDamping: Double = 26.2
    var lineCascadeDelayMs: Double = 22.0

    var maxDofBlurPx: Double = 5.5
    var scrimStrength: Double = 0.22
    var bgSaturation: Double = 1.00
    var bgDepthContrast: Double = 1.04

    var synthAudioEnabled: Bool = false

    static let `default` = EngineConfig()

    init() {}

    /// 旧版持久化预设缺少新增字段时使用默认值，保留已有调参。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EngineConfig()
        zhBaseDurationSec = try c.decodeIfPresent(Double.self, forKey: .zhBaseDurationSec) ?? d.zhBaseDurationSec
        zhStepDurationSec = try c.decodeIfPresent(Double.self, forKey: .zhStepDurationSec) ?? d.zhStepDurationSec
        enWordDurationSec = try c.decodeIfPresent(Double.self, forKey: .enWordDurationSec) ?? d.enWordDurationSec
        zhTriggerMode = try c.decodeIfPresent(ZhTriggerMode.self, forKey: .zhTriggerMode) ?? d.zhTriggerMode
        longNoteScale = try c.decodeIfPresent(Double.self, forKey: .longNoteScale) ?? d.longNoteScale
        longNoteRiseSec = try c.decodeIfPresent(Double.self, forKey: .longNoteRiseSec) ?? d.longNoteRiseSec
        longNoteRecoverySec = try c.decodeIfPresent(Double.self, forKey: .longNoteRecoverySec) ?? d.longNoteRecoverySec
        longNoteExpansionStrength = try c.decodeIfPresent(Double.self, forKey: .longNoteExpansionStrength) ?? d.longNoteExpansionStrength
        longNoteLiftStrength = try c.decodeIfPresent(Double.self, forKey: .longNoteLiftStrength) ?? d.longNoteLiftStrength
        longNoteShiftStrength = try c.decodeIfPresent(Double.self, forKey: .longNoteShiftStrength) ?? d.longNoteShiftStrength
        lensSigma = try c.decodeIfPresent(Double.self, forKey: .lensSigma) ?? d.lensSigma
        releaseTailSec = try c.decodeIfPresent(Double.self, forKey: .releaseTailSec) ?? d.releaseTailSec
        unitReleaseSec = try c.decodeIfPresent(Double.self, forKey: .unitReleaseSec) ?? d.unitReleaseSec
        bloomIntensity = try c.decodeIfPresent(Double.self, forKey: .bloomIntensity) ?? d.bloomIntensity
        bloomRadius = try c.decodeIfPresent(Double.self, forKey: .bloomRadius) ?? d.bloomRadius
        bloomTintMix = try c.decodeIfPresent(Double.self, forKey: .bloomTintMix) ?? d.bloomTintMix
        springStiffness = try c.decodeIfPresent(Double.self, forKey: .springStiffness) ?? d.springStiffness
        springDamping = try c.decodeIfPresent(Double.self, forKey: .springDamping) ?? d.springDamping
        lineCascadeDelayMs = try c.decodeIfPresent(Double.self, forKey: .lineCascadeDelayMs) ?? d.lineCascadeDelayMs
        maxDofBlurPx = try c.decodeIfPresent(Double.self, forKey: .maxDofBlurPx) ?? d.maxDofBlurPx
        scrimStrength = try c.decodeIfPresent(Double.self, forKey: .scrimStrength) ?? d.scrimStrength
        bgSaturation = try c.decodeIfPresent(Double.self, forKey: .bgSaturation) ?? d.bgSaturation
        bgDepthContrast = try c.decodeIfPresent(Double.self, forKey: .bgDepthContrast) ?? d.bgDepthContrast
        synthAudioEnabled = try c.decodeIfPresent(Bool.self, forKey: .synthAudioEnabled) ?? d.synthAudioEnabled
    }

    var dampingRatioZeta: Double {
        springDamping / (2.0 * sqrt(max(1.0, springStiffness)))
    }

    func toBridgeDictionary() -> [String: Any] {
        [
            "zhBaseDurationSec": zhBaseDurationSec,
            "zhStepDurationSec": zhStepDurationSec,
            "enWordDurationSec": enWordDurationSec,
            "zhTriggerMode": zhTriggerMode.rawValue,
            "longNoteScale": longNoteScale,
            "longNoteRiseSec": longNoteRiseSec,
            "longNoteRecoverySec": longNoteRecoverySec,
            "longNoteExpansionStrength": longNoteExpansionStrength,
            "longNoteLiftStrength": longNoteLiftStrength,
            "longNoteShiftStrength": longNoteShiftStrength,
            "lensSigma": lensSigma,
            "releaseTailSec": releaseTailSec,
            "unitReleaseSec": unitReleaseSec,
            "bloomIntensity": bloomIntensity,
            "bloomRadius": bloomRadius,
            "bloomTintMix": bloomTintMix,
            "springStiffness": springStiffness,
            "springDamping": springDamping,
            "lineCascadeDelayMs": lineCascadeDelayMs,
            "maxDofBlurPx": maxDofBlurPx,
            "scrimStrength": scrimStrength,
            "bgSaturation": bgSaturation,
            "bgDepthContrast": bgDepthContrast,
            "synthAudioEnabled": synthAudioEnabled,
        ]
    }
}

struct FluidVelvetPreset: Identifiable {
    let id: String
    let label: String
    let scrimStrength: Double
    let bgSaturation: Double
    let bgDepthContrast: Double

    static let all: [FluidVelvetPreset] = [
        FluidVelvetPreset(id: "velvet", label: "原版流光", scrimStrength: 0.22, bgSaturation: 1.00, bgDepthContrast: 1.04),
        FluidVelvetPreset(id: "vivid", label: "鲜活绚丽", scrimStrength: 0.06, bgSaturation: 1.22, bgDepthContrast: 0.94),
        FluidVelvetPreset(id: "midnight", label: "极夜暗丝绒", scrimStrength: 0.52, bgSaturation: 0.80, bgDepthContrast: 1.14),
    ]
}

/// 单条手动长音特效规则，与 Windows `localStorage['lyric-lab.manual-glow']` 完全兼容
struct ManualGlowMark: Codable, Identifiable, Hashable {
    var lineKey: String
    var phrase: String

    var id: String { "\(lineKey)||\(phrase)" }

    var displayLineText: String {
        if lineKey.hasPrefix("text:") {
            return String(lineKey.dropFirst(5))
        }
        return lineKey
    }
}


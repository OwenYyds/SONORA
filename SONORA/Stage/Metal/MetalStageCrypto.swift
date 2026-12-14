import Foundation

/// 歌词引擎需要的最小文本工具（繁简转换、假名检测），从 GlowMusic 的 NativeLyricsCrypto 精简而来
enum NativeLyricsCrypto {
    static func containsJapaneseKana(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            (0x3040...0x309F).contains(scalar.value) || (0x30A0...0x30FF).contains(scalar.value)
        }
    }

    static func toSimplifiedChinese(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        return value.applyingTransform(StringTransform(rawValue: "Traditional-Simplified"), reverse: false) ?? value
    }

    static func toTraditionalChinese(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        return value.applyingTransform(StringTransform(rawValue: "Simplified-Traditional"), reverse: false) ?? value
    }

    static func convertChineseScript(
        _ value: String,
        mode: ChineseScriptMode,
        protectJapanese: Bool = true
    ) -> String {
        guard mode != .original, !value.isEmpty else { return value }
        if protectJapanese, containsJapaneseKana(value) { return value }
        switch mode {
        case .original: return value
        case .simplified: return toSimplifiedChinese(value)
        case .traditional: return toTraditionalChinese(value)
        }
    }

    static func decodeEntities(_ value: String) -> String {
        guard value.contains("&") else { return value }
        var text = value
        let map = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
            "&apos;": "'", "&#39;": "'", "&nbsp;": " ",
        ]
        for (key, replacement) in map {
            text = text.replacingOccurrences(of: key, with: replacement)
        }
        return text
    }
}

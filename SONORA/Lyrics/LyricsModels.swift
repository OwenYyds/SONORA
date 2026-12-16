import Foundation

/// 一个带时间的 Ruby 注音。
struct LyricRuby: Equatable {
    let text: String
    let start: Double
    let end: Double
}

/// 一个可独立计时的歌词词/字。没有逐字时间时由解析器按字数估算。
struct LyricWord: Equatable {
    let text: String
    let start: Double
    let end: Double
    /// true 表示没有逐字时间，由解析器按文本长度估算；渲染层可据此改用整行连续扫光。
    var isEstimated: Bool = false
    /// Ruby 注音（通常显示在主文字上方）。
    var ruby: [LyricRuby] = []
}

/// 背景人声：与主歌词同组显示，不参与主时间线索引。
struct LyricBackground: Equatable {
    let text: String
    let words: [LyricWord]
    var translation: String? = nil
    var romanization: String? = nil
}

/// 一行歌词。`words` 始终非空，保证渲染层可以用同一套逻辑处理逐字和逐行歌词。
struct LyricLine: Identifiable, Equatable {
    let id: Int
    let start: Double
    let end: Double
    let text: String
    let words: [LyricWord]
    var translation: String?
    var romanization: String? = nil
    /// 背景人声（TTML x-bg）。
    var background: LyricBackground? = nil
    /// 对唱行（TTML 多 agent），渲染时右对齐。
    var isDuet: Bool = false
}

/// 解析后的歌词文档。值类型，便于跨任务传递与缓存。
struct LyricsDocument: Equatable {
    let lines: [LyricLine]
    let source: String

    var isEmpty: Bool { lines.isEmpty }

    /// 返回最后一个 `start <= time` 的行索引；没有时返回 -1。
    func lineIndex(at time: Double) -> Int {
        guard !lines.isEmpty else { return -1 }
        var low = 0
        var high = lines.count - 1
        var found = -1
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].start <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }
}

/// 歌词语言判断：翻译开关只影响非中文歌词，中文原文保持原样。
enum LyricsLanguage {
    static func isChinese(_ text: String) -> Bool {
        var han = 0
        var otherLetters = 0
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if (0x3040...0x30FF).contains(value) || (0xAC00...0xD7AF).contains(value) {
                return false
            }
            if (0x4E00...0x9FFF).contains(value) || (0x3400...0x4DBF).contains(value) {
                han += 1
            } else if CharacterSet.letters.contains(scalar) {
                otherLetters += 1
            }
        }
        guard han > 0 else { return false }
        return Double(han) / Double(han + otherLetters) >= 0.6
    }
}

enum LyricsStatus: Equatable {
    case idle
    case loading
    case loaded
    case unavailable(String)
}

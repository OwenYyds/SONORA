import Foundation

/// 一个可独立计时的歌词词/字。没有逐字时间时由解析器按字数估算。
struct LyricWord: Equatable {
    let text: String
    let start: Double
    let end: Double
    /// true 表示没有逐字时间，由解析器按文本长度估算；渲染层可据此改用整行连续扫光。
    var isEstimated: Bool = false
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

enum LyricsStatus: Equatable {
    case idle
    case loading
    case loaded
    case unavailable(String)
}

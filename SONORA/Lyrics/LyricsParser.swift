import Foundation

/// 歌词解析器：统一输出行级 / 逐字时间轴。
/// 支持标准 LRC、增强 LRC（`[mm:ss.xxx]<mm:ss.xxx>词`）、YRC 和基础 TTML。
enum LyricsParser {
    private struct RawBackground {
        var start: Double
        var end: Double
        var text: String
        var words: [LyricWord]
        var translation: String? = nil
        var romanization: String? = nil
    }

    private struct RawLine {
        var start: Double
        var end: Double?
        var text: String
        var words: [LyricWord]
        var translation: String?
        var romanization: String? = nil
        var background: RawBackground? = nil
        var isDuet: Bool = false
    }

    private struct TimedText {
        let time: Double
        let text: String
    }

    static func parse(
        lyric: String,
        translation: String? = nil,
        wordLyric: String? = nil,
        romanization: String? = nil,
        duration: Double? = nil
    ) -> LyricsDocument? {
        let lyric = lyric.trimmingCharacters(in: .whitespacesAndNewlines)
        let wordLyric = (wordLyric ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = (translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let romanization = (romanization ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let validDuration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }

        // 先过滤无效时间，避免某个来源解析出一堆坏行后把后面有效的来源也挡住
        func validLines(_ input: [RawLine]) -> [RawLine] {
            input.compactMap { raw in
                guard raw.start.isFinite, raw.start >= 0 else { return nil }
                var copy = raw
                if let end = copy.end, !end.isFinite || end <= copy.start {
                    copy.end = nil
                }
                return copy
            }
        }

        var rawLines: [RawLine] = []
        var source = "lrc"

        if !wordLyric.isEmpty {
            if isYRC(wordLyric) {
                rawLines = validLines(parseYRC(wordLyric))
                source = "yrc"
            } else if containsWordTimeTags(wordLyric) {
                rawLines = validLines(parseEnhancedLRC(wordLyric))
                source = "word-lrc"
            } else {
                rawLines = validLines(parseLRC(wordLyric))
                source = "word-lrc"
            }
        }

        if rawLines.isEmpty, !lyric.isEmpty {
            if lyric.contains("<tt") || lyric.contains("<p") && lyric.contains("begin=") {
                rawLines = validLines(parseTTML(lyric))
                source = "ttml"
            } else if containsWordTimeTags(lyric) {
                rawLines = validLines(parseEnhancedLRC(lyric))
                source = "word-lrc"
            } else {
                rawLines = validLines(parseLRC(lyric))
                source = "lrc"
            }
        }

        guard !rawLines.isEmpty else { return nil }

        rawLines.sort { $0.start < $1.start }
        rawLines = rawLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        let translations = parseTimedText(translation)
        let romanizations = parseTimedText(romanization)
        var lines: [LyricLine] = []
        lines.reserveCapacity(rawLines.count)

        for index in rawLines.indices {
            let raw = rawLines[index]
            let nextStart = index + 1 < rawLines.count ? rawLines[index + 1].start : nil
            let textForDuration = raw.text.isEmpty ? raw.words.map(\.text).joined() : raw.text
            // 没有显式 end 的 LRC/增强 LRC 用文本长度估算句尾，给间奏留出真实空隙。
            let estimatedDuration = max(1.8, min(8.0, Double(textForDuration.count) * 0.32 + 0.8))
            let estimatedEnd = raw.start + estimatedDuration
            var lineEnd: Double
            if let explicitEnd = raw.end {
                lineEnd = explicitEnd
            } else if let nextStart, nextStart > raw.start {
                // 普通句子默认唱到下一句开始，保证整行扫光连续；
                // 明显长间奏（>4.5s）提前收句，并至少留 2.1s 给间奏三点。
                let gap = nextStart - raw.start
                if gap > 4.5 {
                    let reserve = min(2.6, max(2.1, gap * 0.35))
                    lineEnd = max(raw.start + 1.0, min(estimatedEnd, nextStart - reserve))
                } else {
                    lineEnd = nextStart
                }
            } else {
                // 最后一句不要无限拉到歌曲结束。
                lineEnd = min(validDuration ?? estimatedEnd, estimatedEnd)
            }
            if let nextStart, nextStart > raw.start {
                lineEnd = min(lineEnd, nextStart)
            }
            if !lineEnd.isFinite || lineEnd <= raw.start {
                lineEnd = max(raw.start + 0.5, nextStart ?? estimatedEnd)
            }

            var words = raw.words.filter { !$0.text.isEmpty }
            if words.isEmpty {
                words = estimateWords(text: raw.text, start: raw.start, end: lineEnd)
            } else {
                // 补全词尾时间：优先使用下一个词的开始时间。
                for i in words.indices {
                    let word = words[i]
                    let nextWordStart = i + 1 < words.count ? words[i + 1].start : lineEnd
                    let end = word.end > word.start + 0.001 ? word.end : nextWordStart
                    words[i] = LyricWord(
                        text: word.text,
                        start: min(max(word.start, raw.start), max(raw.start, lineEnd)),
                        end: min(max(end, word.start + 0.02), max(raw.start, lineEnd)),
                        isEstimated: word.isEstimated,
                        ruby: word.ruby
                    )
                }
            }
            words = sanitizeWords(words, lineStart: raw.start, lineEnd: lineEnd)

            let text = raw.text.isEmpty ? words.map(\.text).joined() : raw.text
            let translationText = raw.translation ?? nearestTimedText(for: raw.start, in: translations)
            let romanizationText = raw.romanization ?? nearestTimedText(for: raw.start, in: romanizations)
            var background: LyricBackground?
            if let rawBackground = raw.background {
                let backgroundWords = sanitizeWords(rawBackground.words, lineStart: rawBackground.start, lineEnd: rawBackground.end)
                let backgroundText = rawBackground.text.isEmpty
                    ? backgroundWords.map(\.text).joined()
                    : rawBackground.text
                if !backgroundText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    background = LyricBackground(
                        text: backgroundText,
                        words: backgroundWords,
                        translation: rawBackground.translation,
                        romanization: rawBackground.romanization
                    )
                }
            }
            lines.append(
                LyricLine(
                    id: index,
                    start: raw.start,
                    end: lineEnd,
                    text: text,
                    words: words,
                    translation: translationText,
                    romanization: romanizationText,
                    background: background,
                    isDuet: raw.isDuet
                )
            )
        }

        guard !lines.isEmpty else { return nil }
        return LyricsDocument(lines: lines, source: source)
    }

    // MARK: - LRC

    // 逐行解析高频使用，正则只编译一次
    private static let offsetRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\[offset\s*:\s*([+-]?\d+)\]"#, options: [.caseInsensitive])
    private static let wordTimeTagRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>"#)
    private static let wordTagRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"<(\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?)>([^<]*)"#)
    private static let yrcHeaderRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?m)^\s*\[\d+,\d+\]"#)
    private static let yrcWordRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"<(\d+),(\d+)(?:,[^>]*)?>([^<]*)"#)
    private static let htmlTagRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"<[^>]*>"#)

    /// LRC 的 `[offset:±ms]`：正值表示歌词整体延后，单位毫秒；限制在 ±10 分钟内避免异常数据。
    private static func parseOffsetSeconds(_ text: String) -> Double {
        guard let regex = offsetRegex else { return 0 }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              let ms = Double(ns.substring(with: match.range(at: 1))) else { return 0 }
        return min(max(ms / 1000, -600), 600)
    }

    private static func parseLRC(_ text: String) -> [RawLine] {
        let normalized = normalizeNewlines(text)
        let offset = parseOffsetSeconds(normalized)
        var result: [RawLine] = []

        for raw in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            var rest = line[...]
            var times: [Double] = []

            while rest.first == "[" {
                guard let close = rest.firstIndex(of: "]") else { break }
                let tag = String(rest[rest.index(after: rest.startIndex)..<close])
                guard let time = parseTimeTag(tag) else {
                    times.removeAll()
                    break
                }
                times.append(time)
                rest = rest[rest.index(after: close)...]
            }

            guard !times.isEmpty else { continue }
            let content = stripTags(String(rest)).trimmingCharacters(in: .whitespaces)
            guard !content.isEmpty else { continue }
            for time in times {
                result.append(RawLine(start: max(0, time + offset), end: nil, text: content, words: [], translation: nil))
            }
        }
        return result
    }

    // MARK: - Enhanced LRC / word LRC

    private static func parseEnhancedLRC(_ text: String) -> [RawLine] {
        let normalized = normalizeNewlines(text)
        let offset = parseOffsetSeconds(normalized)
        var result: [RawLine] = []

        for raw in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            var rest = line[...]
            var lineTimes: [Double] = []
            while rest.first == "[" {
                guard let close = rest.firstIndex(of: "]") else { break }
                let tag = String(rest[rest.index(after: rest.startIndex)..<close])
                guard let time = parseTimeTag(tag) else { break }
                lineTimes.append(time)
                rest = rest[rest.index(after: close)...]
            }
            guard let lineStart = lineTimes.first else { continue }

            let body = String(rest)
            let rawWords = parseWordTags(body, lineStart: lineStart)
            let words = offset == 0 ? rawWords : rawWords.map { word in
                LyricWord(
                    text: word.text,
                    start: max(0, word.start + offset),
                    end: max(0, word.end + offset),
                    isEstimated: word.isEstimated,
                    ruby: word.ruby
                )
            }
            let content = words.isEmpty ? stripTags(body).trimmingCharacters(in: .whitespaces) : words.map(\.text).joined()
            guard !content.isEmpty else { continue }

            for time in lineTimes {
                var lineWords = words
                if !lineWords.isEmpty, time != lineStart {
                    // 一行多个时间标签时，把逐字时间整体平移到该行起点。
                    let delta = time - lineStart
                    lineWords = lineWords.map { LyricWord(text: $0.text, start: max(0, $0.start + delta), end: max(0, $0.end + delta)) }
                }
                result.append(RawLine(start: max(0, time + offset), end: nil, text: content, words: lineWords, translation: nil))
            }
        }
        return result
    }

    /// 只有真正的时间标签（`<mm:ss.xx>`）才按增强 LRC 解析，普通文本里的 `<...>` 不能当词标签
    private static func containsWordTimeTags(_ text: String) -> Bool {
        guard let regex = wordTimeTagRegex else { return false }
        let ns = text as NSString
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func parseWordTags(_ body: String, lineStart: Double) -> [LyricWord] {
        guard let regex = wordTagRegex else { return [] }
        let ns = body as NSString
        let matches = regex.matches(in: body, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }

        var words: [LyricWord] = []
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                let prefix = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                if !prefix.isEmpty, words.isEmpty {
                    words.append(LyricWord(text: prefix, start: lineStart, end: lineStart))
                }
            }
            let tag = ns.substring(with: match.range(at: 1))
            let text = ns.substring(with: match.range(at: 2))
            cursor = match.range.location + match.range.length
            guard let time = parseTimeTag(tag) else { continue }
            if !text.isEmpty {
                words.append(LyricWord(text: text, start: time, end: time))
            }
        }
        return words
    }

    // MARK: - YRC

    private static func isYRC(_ text: String) -> Bool {
        guard let regex = yrcHeaderRegex else { return false }
        let ns = text as NSString
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func parseYRC(_ text: String) -> [RawLine] {
        let normalized = normalizeNewlines(text)
        var result: [RawLine] = []

        for raw in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard let headerEnd = line.firstIndex(of: "]"), line.first == "[" else { continue }
            let header = String(line[line.index(after: line.startIndex)..<headerEnd])
            let parts = header.split(separator: ",").compactMap { Double($0) }
            guard parts.count >= 2 else { continue }

            let lineStart = parts[0] / 1000.0
            let lineDuration = parts[1] / 1000.0
            let body = String(line[line.index(after: headerEnd)...])
            let words = parseYRCWords(body)
            let content = words.isEmpty ? stripTags(body).trimmingCharacters(in: .whitespaces) : words.map(\.text).joined()
            guard !content.isEmpty else { continue }
            result.append(
                RawLine(
                    start: lineStart,
                    end: lineDuration > 0 ? lineStart + lineDuration : nil,
                    text: content,
                    words: words,
                    translation: nil
                )
            )
        }
        return result
    }

    private static func parseYRCWords(_ body: String) -> [LyricWord] {
        guard let regex = yrcWordRegex else { return [] }
        let ns = body as NSString
        let matches = regex.matches(in: body, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }

        var words: [LyricWord] = []
        for match in matches {
            guard let start = Double(ns.substring(with: match.range(at: 1))),
                  let duration = Double(ns.substring(with: match.range(at: 2))) else { continue }
            let text = ns.substring(with: match.range(at: 3))
            guard !text.isEmpty else { continue }
            words.append(
                LyricWord(
                    text: text,
                    start: start / 1000.0,
                    end: (start + max(0, duration)) / 1000.0
                )
            )
        }
        return words
    }

    // MARK: - TTML

    private static func parseTTML(_ text: String) -> [RawLine] {
        guard let data = text.data(using: .utf8) else { return [] }
        let delegate = TTMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.lines
    }

    private final class TTMLParserDelegate: NSObject, XMLParserDelegate {
        struct Span {
            let start: Double?
            let end: Double?
            let role: String
            let language: String?
            let isBackground: Bool
            let rubyKind: String?
            var text: String = ""
        }

        struct RubyContainer {
            let isBackground: Bool
            let start: Double?
            let end: Double?
            var base: String = ""
            var tags: [LyricRuby] = []
        }

        struct Paragraph {
            let start: Double?
            let end: Double?
            let isDuet: Bool
            var directText: String = ""
            /// 按文档顺序记录直接文本与各 span 文本，避免丢掉 span 之间的空格/标点
            var contentParts: [String] = []
            var words: [LyricWord] = []
            var translations: [(language: String, text: String)] = []
            var romanizations: [(language: String, text: String)] = []
            var backgroundText: String = ""
            var backgroundParts: [String] = []
            var backgroundStart: Double? = nil
            var backgroundEnd: Double? = nil
            var backgroundWords: [LyricWord] = []
            var backgroundTranslations: [(language: String, text: String)] = []
            var backgroundRomanizations: [(language: String, text: String)] = []
        }

        var lines: [RawLine] = []
        private var paragraph: Paragraph?
        private var spanStack: [Span] = []
        private var rubyContainer: RubyContainer?
        private var agentTypes: [String: String] = [:]
        private var lastPersonAgentID: String?
        private var lastPersonIsDuet = false

        private func localName(_ name: String) -> String {
            (name.split(separator: ":").last.map(String.init) ?? name).lowercased()
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            // 兼容带命名空间前缀的 TTML（`tt:p` / `tt:span` / `tt:br`）
            let name = localName(elementName)
            if name == "agent" {
                let id = attributeDict["xml:id"] ?? attributeDict["id"] ?? ""
                let type = (attributeDict["type"] ?? "").lowercased()
                if !id.isEmpty { agentTypes[id] = type }
                return
            }
            if name == "p" {
                let start = timeValue(attributeDict["begin"]) ?? timeValue(attributeDict["start"])
                let end = timeValue(attributeDict["end"]) ?? timeValue(attributeDict["dur"]).flatMap { dur in
                    start.map { $0 + dur }
                }
                let agent = attributeDict["ttm:agent"] ?? attributeDict["agent"] ?? "v1"
                paragraph = Paragraph(start: start, end: end, isDuet: resolveDuet(agent: agent))
                spanStack.removeAll()
                rubyContainer = nil
            } else if name == "span", paragraph != nil {
                let start = timeValue(attributeDict["begin"]) ?? timeValue(attributeDict["start"])
                let end = timeValue(attributeDict["end"]) ?? timeValue(attributeDict["dur"]).flatMap { dur in
                    start.map { $0 + dur }
                }
                let role = attributeDict["ttm:role"] ?? attributeDict["role"] ?? ""
                let rubyAttr = attributeDict["tts:ruby"] ?? attributeDict["ruby"]
                let language = attributeDict["xml:lang"] ?? attributeDict["lang"]

                if rubyAttr == "container" {
                    rubyContainer = RubyContainer(
                        isBackground: spanStack.contains(where: { $0.isBackground }),
                        start: start,
                        end: end
                    )
                    spanStack.append(Span(
                        start: start,
                        end: end,
                        role: "ruby-container",
                        language: language,
                        isBackground: false,
                        rubyKind: rubyAttr
                    ))
                    return
                }
                if rubyContainer != nil {
                    spanStack.append(Span(
                        start: start,
                        end: end,
                        role: "ruby",
                        language: language,
                        isBackground: false,
                        rubyKind: rubyAttr
                    ))
                    return
                }
                let lowerRole = role.lowercased()
                let isBackground = lowerRole.contains("x-bg") || lowerRole == "bg"
                if isBackground {
                    // 记录 x-bg 自身的起止时间，背景高亮按背景片段而不是整行计时
                    if paragraph?.backgroundStart == nil { paragraph?.backgroundStart = start }
                    if let end {
                        let currentEnd = paragraph?.backgroundEnd ?? end
                        paragraph?.backgroundEnd = max(currentEnd, end)
                    }
                }
                spanStack.append(Span(
                    start: start,
                    end: end,
                    role: role,
                    language: language,
                    isBackground: isBackground,
                    rubyKind: nil
                ))
            } else if name == "br", paragraph != nil {
                if spanStack.isEmpty {
                    paragraph?.directText += " "
                    paragraph?.contentParts.append(" ")
                } else {
                    spanStack[spanStack.count - 1].text += " "
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard paragraph != nil else { return }
            if spanStack.isEmpty {
                paragraph?.directText += string
                paragraph?.contentParts.append(string)
            } else {
                spanStack[spanStack.count - 1].text += string
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = localName(elementName)
            if name == "span", !spanStack.isEmpty, paragraph != nil {
                let span = spanStack.removeLast()
                if rubyContainer != nil {
                    if span.role == "ruby-container" {
                        let container = rubyContainer
                        rubyContainer = nil
                        let rawBase = container?.base ?? ""
                        let base = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
                        let tags = container?.tags ?? []
                        guard !base.isEmpty else { return }
                        let start = container?.start ?? tags.map(\.start).min() ?? paragraph?.start ?? 0
                        let end = container?.end ?? tags.map(\.end).max() ?? paragraph?.end ?? start
                        let word = LyricWord(text: base, start: start, end: max(start, end), ruby: tags)
                        appendWord(word, rawText: rawBase, toBackground: container?.isBackground ?? false)
                    } else if span.rubyKind == "base" {
                        rubyContainer?.base += span.text
                    } else if span.rubyKind == "text" {
                        let text = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            // Ruby 文本缺省时间时继承容器/段落时间，避免整段注音被丢弃
                            let start = span.start ?? rubyContainer?.start ?? paragraph?.start ?? 0
                            let end = span.end ?? rubyContainer?.end ?? paragraph?.end ?? (start + 0.5)
                            rubyContainer?.tags.append(LyricRuby(text: text, start: start, end: max(start, end)))
                        }
                    }
                    return
                }

                let content = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !content.isEmpty else { return }
                let lowerRole = span.role.lowercased()
                let inBackground = spanStack.contains(where: { $0.isBackground })
                if lowerRole.contains("translation") || lowerRole.contains("x-translation") {
                    if inBackground {
                        paragraph?.backgroundTranslations.append((span.language ?? "", content))
                    } else {
                        paragraph?.translations.append((span.language ?? "", content))
                    }
                } else if lowerRole.contains("roman") || lowerRole.contains("x-roman") {
                    if inBackground {
                        paragraph?.backgroundRomanizations.append((span.language ?? "", content))
                    } else {
                        paragraph?.romanizations.append((span.language ?? "", content))
                    }
                } else if span.isBackground {
                    paragraph?.backgroundText += span.text
                    paragraph?.backgroundParts.append(span.text)
                } else {
                    let start = span.start ?? paragraph?.start ?? 0
                    let end = span.end ?? start
                    let word = LyricWord(text: content, start: start, end: end)
                    appendWord(word, rawText: span.text, toBackground: inBackground)
                }
                return
            }

            if name == "p", let p = paragraph {
                let joinedContent = p.contentParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                let content = joinedContent.isEmpty
                    ? p.directText.trimmingCharacters(in: .whitespacesAndNewlines)
                    : joinedContent
                guard !content.isEmpty else {
                    paragraph = nil
                    spanStack.removeAll()
                    rubyContainer = nil
                    return
                }
                let start = p.start ?? p.words.first?.start ?? 0
                let end = p.end ?? p.words.last?.end
                let translation = bestTranslation(p.translations)
                let romanization = bestRomanization(p.romanizations)

                var background: RawBackground?
                let joinedBackground = p.backgroundParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                let backgroundContent = joinedBackground.isEmpty
                    ? p.backgroundText.trimmingCharacters(in: .whitespacesAndNewlines)
                    : joinedBackground
                if !backgroundContent.isEmpty {
                    background = RawBackground(
                        start: p.backgroundStart ?? p.start ?? p.backgroundWords.first?.start ?? start,
                        end: p.backgroundEnd ?? p.end ?? p.backgroundWords.last?.end ?? (end ?? start),
                        text: backgroundContent,
                        words: p.backgroundWords,
                        translation: bestTranslation(p.backgroundTranslations),
                        romanization: bestRomanization(p.backgroundRomanizations)
                    )
                }

                lines.append(
                    RawLine(
                        start: start,
                        end: end,
                        text: content,
                        words: p.words,
                        translation: translation,
                        romanization: romanization,
                        background: background,
                        isDuet: p.isDuet
                    )
                )
                paragraph = nil
                spanStack.removeAll()
                rubyContainer = nil
            }
        }

        private func resolveDuet(agent: String) -> Bool {
            let agentID = agent.isEmpty ? "v1" : agent
            let type = agentTypes[agentID] ?? "person"
            // 合唱组行始终非对唱，也不参与“上一位演唱者”的交替判断。
            if type == "group" { return false }
            if let last = lastPersonAgentID {
                if last == agentID { return lastPersonIsDuet }
                lastPersonAgentID = agentID
                lastPersonIsDuet.toggle()
                return lastPersonIsDuet
            }
            lastPersonAgentID = agentID
            lastPersonIsDuet = (type == "other")
            return lastPersonIsDuet
        }

        private func appendWord(_ word: LyricWord, rawText: String, toBackground: Bool) {
            if toBackground {
                paragraph?.backgroundWords.append(word)
                paragraph?.backgroundParts.append(rawText)
            } else {
                paragraph?.words.append(word)
                paragraph?.contentParts.append(rawText)
            }
        }

        private func bestTranslation(_ candidates: [(language: String, text: String)]) -> String? {
            let nonEmpty = candidates.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !nonEmpty.isEmpty else { return nil }
            let zh = nonEmpty.filter { $0.language.lowercased().hasPrefix("zh") }
            let preferred = zh.first(where: { candidate in
                let lang = candidate.language.lowercased()
                return lang.contains("hans") || lang.contains("cn") || lang == "zh"
            }) ?? zh.first ?? nonEmpty[0]
            return preferred.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private func bestRomanization(_ candidates: [(language: String, text: String)]) -> String? {
            let nonEmpty = candidates.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !nonEmpty.isEmpty else { return nil }
            let preferred = nonEmpty.first(where: { candidate in
                let lang = candidate.language.lowercased()
                return lang.hasPrefix("ja") || lang.hasPrefix("ko") || lang.hasPrefix("zh")
            }) ?? nonEmpty[0]
            return preferred.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // MARK: - Translation / fallback

    private static func parseTimedText(_ text: String) -> [TimedText] {
        guard !text.isEmpty else { return [] }
        let normalized = normalizeNewlines(text)
        let offset = parseOffsetSeconds(normalized)
        var result: [TimedText] = []
        for raw in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            var rest = line[...]
            var times: [Double] = []
            while rest.first == "[" {
                guard let close = rest.firstIndex(of: "]") else { break }
                let tag = String(rest[rest.index(after: rest.startIndex)..<close])
                guard let time = parseTimeTag(tag) else {
                    times.removeAll()
                    break
                }
                times.append(time)
                rest = rest[rest.index(after: close)...]
            }
            let content = stripTags(String(rest)).trimmingCharacters(in: .whitespaces)
            guard !times.isEmpty, !content.isEmpty else { continue }
            for time in times {
                result.append(TimedText(time: max(0, time + offset), text: content))
            }
        }
        return result
    }

    private static func nearestTimedText(for time: Double, in items: [TimedText]) -> String? {
        var best: (distance: Double, text: String)?
        for item in items {
            let distance = abs(item.time - time)
            guard distance <= 0.4 else { continue }
            if distance < (best?.distance ?? .infinity) {
                best = (distance, item.text)
            }
        }
        return best?.text
    }

    /// 保证逐词时间非负、有限、单调，并落在所属行区间内；异常数据回退到前一个词起点。
    private static func sanitizeWords(_ words: [LyricWord], lineStart: Double, lineEnd: Double) -> [LyricWord] {
        let safeEnd = max(lineEnd, lineStart + 0.02)
        var result: [LyricWord] = []
        result.reserveCapacity(words.count)
        var cursor = lineStart
        for word in words {
            guard !word.text.isEmpty else { continue }
            let rawStart = word.start.isFinite ? word.start : cursor
            let start = min(max(rawStart, cursor), safeEnd)
            let rawEnd = word.end.isFinite ? word.end : start + 0.02
            let end = min(max(rawEnd, start + 0.02), safeEnd)
            result.append(LyricWord(text: word.text, start: start, end: end, isEstimated: word.isEstimated, ruby: word.ruby))
            cursor = start
        }
        return result
    }

    private static func estimateWords(text: String, start: Double, end: Double) -> [LyricWord] {
        let tokens = tokenize(text)
        guard !tokens.isEmpty else { return [] }
        let duration = max(0.2, end - start)
        let weights = tokens.map { max(1, $0.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count) }
        let total = max(1, weights.reduce(0, +))
        var cursor = start
        var words: [LyricWord] = []
        for (index, token) in tokens.enumerated() {
            let wordEnd = index == tokens.count - 1
                ? end
                : cursor + duration * Double(weights[index]) / Double(total)
            words.append(LyricWord(text: token, start: cursor, end: max(cursor + 0.02, wordEnd), isEstimated: true))
            cursor = wordEnd
        }
        return words
    }

    /// 把文本切成适合扫光的 token：CJK 按字，拉丁按词，空格跟随前一个词。
    static func tokenize(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text {
            let scalar = character.unicodeScalars.first?.value ?? 0
            if isCJK(scalar) {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
                result.append(String(character))
            } else if character.isWhitespace {
                if !current.isEmpty {
                    current.append(character)
                    result.append(current)
                    current = ""
                }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func isCJK(_ scalar: UInt32) -> Bool {
        (0x3400...0x4DBF).contains(scalar)
            || (0x4E00...0x9FFF).contains(scalar)
            || (0xF900...0xFAFF).contains(scalar)
            || (0x3040...0x30FF).contains(scalar)
            || (0xAC00...0xD7AF).contains(scalar)
    }

    // MARK: - Time helpers

    private static func normalizeNewlines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func stripTags(_ text: String) -> String {
        guard let regex = htmlTagRegex else { return text }
        let ns = text as NSString
        return regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
    }

    private static func parseTimeTag(_ raw: String) -> Double? {
        let tag = raw.trimmingCharacters(in: .whitespaces)
        guard !tag.isEmpty else { return nil }
        // 没有冒号时按秒处理（TTML 的 `12.5` / LRC 的 `[12.5]`）。
        if !tag.contains(":") { return Double(tag) }
        let parts = tag.split(whereSeparator: { $0 == ":" || $0 == "." }).map(String.init)
        let numbers = parts.compactMap(Double.init)
        guard numbers.count == parts.count, !numbers.isEmpty else { return nil }

        switch numbers.count {
        case 1:
            return numbers[0]
        case 2:
            return numbers[0] * 60 + numbers[1]
        case 3:
            if tag.contains(".") {
                return numbers[0] * 60 + numbers[1] + numbers[2] / pow(10, Double(parts[2].count))
            }
            return numbers[0] * 3600 + numbers[1] * 60 + numbers[2]
        case 4:
            return numbers[0] * 3600 + numbers[1] * 60 + numbers[2] + numbers[3] / pow(10, Double(parts[3].count))
        default:
            return nil
        }
    }

    private static func timeValue(_ raw: String?) -> Double? {
        guard var value = raw?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.hasSuffix("ms") {
            value.removeLast(2)
            return Double(value).map { $0 / 1000.0 }
        }
        if value.hasSuffix("s") {
            value.removeLast()
            return Double(value)
        }
        return parseTimeTag(value)
    }
}

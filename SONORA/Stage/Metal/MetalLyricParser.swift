import Foundation

// MARK: - 歌词解析器与手动高光匹配（1:1 翻译自 src/core/lyrics/parser.ts 与 manualGlow.ts）

enum MetalLyricParser {

    private static let leadingCreditRegex = try? NSRegularExpression(
        pattern: "^(作词|作曲|编曲|制作人|混音|母带|和声|吉他|贝斯|鼓|录音|出品|统筹|监制|词|曲)\\s*[:：]",
        options: []
    )

    private static let splitTokenRegex = try? NSRegularExpression(
        pattern: "([\\u3400-\\u9FFF\\uF900-\\uFAFF])|([A-Za-z0-9'’-]+)|([^\\s\\u3400-\\u9FFF\\uF900-\\uFAFFA-Za-z0-9'’-]+)|(\\s+)",
        options: []
    )

    private static let yrcLineRegex = try? NSRegularExpression(pattern: "^\\[(\\d+),(\\d+)\\](.*)$", options: [])
    private static let yrcTokenRegex = try? NSRegularExpression(pattern: "\\((\\d+),(\\d+),\\d+\\)([^(]*)", options: [])
    private static let lrcTagRegex = try? NSRegularExpression(pattern: "\\[(\\d{1,2}):(\\d{2})(?:\\.(\\d{1,3}))?\\]", options: [])
    private static let enhLrcRegex = try? NSRegularExpression(pattern: "<(\\d{1,2}):(\\d{2})(?:\\.(\\d{1,3}))?>([^<]*)", options: [])
    private static let yrcDetectRegex = try? NSRegularExpression(pattern: "^\\[\\d+,\\d+\\]\\(\\d+,\\d+,\\d+\\)", options: [.anchorsMatchLines])

    private static func preserveLeadingEnglishSpace(_ syllables: [MetalLyricSyllable], text: String) {
        if let previous = syllables.last, previous.lang == .en, MetalUnicode.startsWithWhitespace(text) {
            previous.hasTrailingSpace = true
        }
    }

    static func parseClockTime(_ raw: String?) -> Double {
        guard let raw else { return 0 }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return 0 }
        let lower = s.lowercased()
        if lower.hasSuffix("ms"), let v = Double(lower.dropLast(2)) {
            return v * 0.001
        }
        if lower.hasSuffix("s"), let v = Double(lower.dropLast(1)) {
            return v
        }
        let parts = s.split(separator: ":").compactMap { Double($0) }
        if parts.isEmpty { return 0 }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        return parts[0]
    }

    static func splitLineEvenly(
        text: String,
        lineStart: Double,
        lineEnd: Double,
        lineId: String
    ) -> [MetalLyricSyllable] {
        let dur = max(0.25, lineEnd - lineStart)
        guard let regex = splitTokenRegex else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))

        struct Tok {
            var text: String
            var hasTrailingSpace: Bool
            var lang: MetalLangTag
        }
        var tokens: [Tok] = []
        for m in matches {
            if m.range(at: 4).location != NSNotFound {
                if !tokens.isEmpty {
                    tokens[tokens.count - 1].hasTrailingSpace = true
                }
            } else {
                let tok = ns.substring(with: m.range)
                tokens.append(Tok(text: tok, hasTrailingSpace: false, lang: MetalUnicode.detectLang(tok)))
            }
        }
        if tokens.isEmpty { return [] }

        let totalWeight = tokens.reduce(0.0) { acc, t in
            acc + (t.lang == .zh ? 1.0 : max(0.9, Double(t.text.count) * 0.35))
        }
        var cursor = lineStart
        var out: [MetalLyricSyllable] = []
        out.reserveCapacity(tokens.count)
        for (idx, t) in tokens.enumerated() {
            let w = t.lang == .zh ? 1.0 : max(0.9, Double(t.text.count) * 0.35)
            let slice = (dur * w) / max(0.0001, totalWeight)
            let startTime = cursor
            let endTime = (idx == tokens.count - 1) ? lineEnd : (cursor + slice)
            cursor = endTime
            out.append(MetalLyricSyllable(
                id: "\(lineId)-s\(idx)",
                text: t.text,
                startTime: startTime,
                endTime: endTime,
                lang: t.lang,
                hasTrailingSpace: t.hasTrailingSpace
            ))
        }
        return out
    }

    // MARK: - TTML Parser (DOM-equivalent tree built via XMLParser)

    private final class XMLNode {
        let localName: String
        let attributes: [String: String]
        var children: [XMLChild] = []

        enum XMLChild {
            case element(XMLNode)
            case text(String)
        }

        init(localName: String, attributes: [String: String]) {
            self.localName = localName
            self.attributes = attributes
        }

        func attr(_ localName: String) -> String? {
            if let direct = attributes[localName] { return direct }
            let suffix = ":\(localName)"
            for (k, v) in attributes where k.hasSuffix(suffix) {
                return v
            }
            return nil
        }

        var textContent: String {
            var out = ""
            for child in children {
                switch child {
                case .text(let t): out += t
                case .element(let el): out += el.textContent
                }
            }
            return out
        }

        func collectElements(named target: String, into result: inout [XMLNode]) {
            if localName == target {
                result.append(self)
            }
            for child in children {
                if case .element(let el) = child {
                    el.collectElements(named: target, into: &result)
                }
            }
        }
    }

    private final class SimpleDOMBuilder: NSObject, XMLParserDelegate {
        let root = XMLNode(localName: "#root", attributes: [:])
        private var stack: [XMLNode] = []

        override init() {
            super.init()
            stack = [root]
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
            let node = XMLNode(localName: local, attributes: attributeDict)
            stack.last?.children.append(.element(node))
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard let parent = stack.last else { return }
            if case .text(let prev) = parent.children.last {
                parent.children[parent.children.count - 1] = .text(prev + string)
            } else {
                parent.children.append(.text(string))
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if stack.count > 1 {
                stack.removeLast()
            }
        }
    }

    static func parseTTML(_ xmlText: String) -> [MetalLyricLine] {
        guard let data = xmlText.data(using: .utf8) else { return [] }
        let builder = SimpleDOMBuilder()
        let parser = XMLParser(data: data)
        parser.delegate = builder
        parser.shouldProcessNamespaces = false
        parser.parse()

        // 1. 解析 iTunesMetadata <translations><translation><text for="L1">...
        var translationBlocks: [XMLNode] = []
        builder.root.collectElements(named: "translation", into: &translationBlocks)
        var itunesTranslations: [String: String] = [:]
        if !translationBlocks.isEmpty {
            let preferred = translationBlocks.first(where: { ($0.attr("lang") ?? "").lowercased().hasPrefix("zh") })
                ?? translationBlocks[0]
            var textNodes: [XMLNode] = []
            preferred.collectElements(named: "text", into: &textNodes)
            for tn in textNodes {
                if let forKey = tn.attr("for"), !forKey.isEmpty {
                    let txt = tn.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !txt.isEmpty {
                        itunesTranslations[forKey] = txt
                    }
                }
            }
        }

        // 2. 遍历所有 <p> 节点
        var pNodes: [XMLNode] = []
        builder.root.collectElements(named: "p", into: &pNodes)
        var lines: [MetalLyricLine] = []

        func hasFollowingWhitespace(in children: [XMLNode.XMLChild], afterIndex childIndex: Int) -> Bool {
            let nextIdx = childIndex + 1
            guard nextIdx < children.count else { return false }
            if case .text(let t) = children[nextIdx] {
                return MetalUnicode.startsWithWhitespace(t)
            }
            return false
        }

        for (idx, p) in pNodes.enumerated() {
            let begin = parseClockTime(p.attr("begin"))
            let end = parseClockTime(p.attr("end"))
            let itunesKey = p.attr("key") ?? ""
            let agent = (p.attr("agent") ?? "").lowercased()
            let roleAttr = (p.attr("role") ?? "").lowercased()
            let role: MetalLyricRole = (roleAttr.contains("x-bg") || agent.contains("bg")) ? .backing : .lead

            var translation: String? = itunesKey.isEmpty ? nil : itunesTranslations[itunesKey]
            var syllables: [MetalLyricSyllable] = []

            var spanChildren: [(Int, XMLNode)] = []
            for (cIdx, child) in p.children.enumerated() {
                if case .element(let el) = child, el.localName == "span" {
                    spanChildren.append((cIdx, el))
                }
            }

            if !spanChildren.isEmpty {
                for (sIdx, (cIdx, span)) in spanChildren.enumerated() {
                    let sRole = (span.attr("role") ?? "").lowercased()
                    if sRole == "x-translation" {
                        let t = span.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { translation = t }
                        continue
                    }
                    if sRole == "x-roman" { continue }

                    if sRole == "x-bg" {
                        let bgBegin = { let t = parseClockTime(span.attr("begin")); return t > 0 ? t : begin }()
                        let bgEnd = { let t = parseClockTime(span.attr("end")); return t > 0 ? t : end }()
                        var bgSpans: [(Int, XMLNode)] = []
                        for (bcIdx, bChild) in span.children.enumerated() {
                            if case .element(let bel) = bChild, bel.localName == "span" {
                                bgSpans.append((bcIdx, bel))
                            }
                        }
                        var bgSyllables: [MetalLyricSyllable] = []
                        var bgTrans: String?

                        if !bgSpans.isEmpty {
                            for (bIdx, (bcIdx, bs)) in bgSpans.enumerated() {
                                let bsRole = (bs.attr("role") ?? "").lowercased()
                                if bsRole == "x-translation" {
                                    bgTrans = bs.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
                                    continue
                                }
                                let rawText = bs.textContent
                                preserveLeadingEnglishSpace(bgSyllables, text: rawText)
                                let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty { continue }
                                let trailingSpace = MetalUnicode.endsWithWhitespace(rawText)
                                    || hasFollowingWhitespace(in: span.children, afterIndex: bcIdx)
                                let sb = parseClockTime(bs.attr("begin"))
                                let se = parseClockTime(bs.attr("end"))
                                bgSyllables.append(MetalLyricSyllable(
                                    id: "ttml-bg-\(idx)-\(bIdx)",
                                    text: trimmed,
                                    startTime: sb,
                                    endTime: max(sb + 0.05, se),
                                    lang: MetalUnicode.detectLang(trimmed),
                                    hasTrailingSpace: trailingSpace
                                ))
                            }
                        } else {
                            let raw = span.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !raw.isEmpty {
                                bgSyllables.append(contentsOf: splitLineEvenly(
                                    text: raw,
                                    lineStart: bgBegin,
                                    lineEnd: max(bgBegin + 0.4, bgEnd),
                                    lineId: "ttml-bg-\(idx)"
                                ))
                            }
                        }

                        if !bgSyllables.isEmpty {
                            lines.append(MetalLyricLine(
                                id: "ttml-line-bg-\(idx)",
                                index: lines.count,
                                startTime: bgSyllables[0].startTime,
                                endTime: bgSyllables[bgSyllables.count - 1].endTime,
                                role: .backing,
                                translation: bgTrans,
                                syllables: bgSyllables
                            ))
                        }
                        continue
                    }

                    let rawText = span.textContent
                    preserveLeadingEnglishSpace(syllables, text: rawText)
                    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    let trailingSpace = MetalUnicode.endsWithWhitespace(rawText)
                        || hasFollowingWhitespace(in: p.children, afterIndex: cIdx)
                    let sb = parseClockTime(span.attr("begin"))
                    let se = parseClockTime(span.attr("end"))
                    syllables.append(MetalLyricSyllable(
                        id: "ttml-\(idx)-\(sIdx)",
                        text: trimmed,
                        startTime: sb,
                        endTime: max(sb + 0.05, se),
                        lang: MetalUnicode.detectLang(trimmed),
                        hasTrailingSpace: trailingSpace
                    ))
                }
            } else {
                let raw = p.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    syllables.append(contentsOf: splitLineEvenly(
                        text: raw,
                        lineStart: begin,
                        lineEnd: max(begin + 0.5, end),
                        lineId: "ttml-\(idx)"
                    ))
                }
            }

            if !syllables.isEmpty {
                lines.append(MetalLyricLine(
                    id: "ttml-line-\(idx)",
                    index: lines.count,
                    startTime: begin > 0 ? begin : syllables[0].startTime,
                    endTime: end > 0 ? end : syllables[syllables.count - 1].endTime,
                    role: role,
                    alignmentRight: agent == "v2" ? true : nil,
                    translation: translation,
                    syllables: syllables
                ))
            }
        }

        lines.sort { $0.startTime < $1.startTime }
        for i in lines.indices { lines[i].index = i }
        return lines
    }

    // MARK: - YRC Parser

    static func parseYRC(_ text: String) -> [MetalLyricLine] {
        guard let lineRegex = yrcLineRegex, let tokRegex = yrcTokenRegex else { return [] }
        var lines: [MetalLyricLine] = []
        let rawLines = text.components(separatedBy: .newlines)

        for raw in rawLines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("{") { continue }
            let nsLine = trimmed as NSString
            guard let lm = lineRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)) else {
                continue
            }

            let lineStart = (Double(nsLine.substring(with: lm.range(at: 1))) ?? 0) * 0.001
            let lineDur = (Double(nsLine.substring(with: lm.range(at: 2))) ?? 0) * 0.001
            let body = nsLine.substring(with: lm.range(at: 3))
            let nsBody = body as NSString

            let tokenMatches = tokRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
            var syllables: [MetalLyricSyllable] = []
            var sIdx = 0

            for m in tokenMatches {
                let startTime = (Double(nsBody.substring(with: m.range(at: 1))) ?? 0) * 0.001
                let dur = (Double(nsBody.substring(with: m.range(at: 2))) ?? 0) * 0.001
                let chunk = nsBody.substring(with: m.range(at: 3))
                if chunk.isEmpty { continue }

                preserveLeadingEnglishSpace(syllables, text: chunk)
                let hasTrailingSpace = MetalUnicode.endsWithWhitespace(chunk)
                let clean = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.isEmpty {
                    if let last = syllables.last { last.hasTrailingSpace = true }
                    continue
                }

                syllables.append(MetalLyricSyllable(
                    id: "yrc-\(lines.count)-\(sIdx)",
                    text: clean,
                    startTime: startTime,
                    endTime: startTime + max(0.05, dur),
                    lang: MetalUnicode.detectLang(clean),
                    hasTrailingSpace: hasTrailingSpace
                ))
                sIdx += 1
            }

            if !syllables.isEmpty {
                let plainLine = syllables.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if lineStart < 12,
                   let creditRe = leadingCreditRegex,
                   creditRe.firstMatch(in: plainLine, range: NSRange(location: 0, length: (plainLine as NSString).length)) != nil {
                    continue
                }
                lines.append(MetalLyricLine(
                    id: "yrc-line-\(lines.count)",
                    index: lines.count,
                    startTime: lineStart,
                    endTime: max(lineStart + lineDur, syllables[syllables.count - 1].endTime),
                    role: .lead,
                    syllables: syllables
                ))
            }
        }

        lines.sort { $0.startTime < $1.startTime }
        for i in lines.indices { lines[i].index = i }
        return lines
    }

    // MARK: - LRC / Enhanced LRC Parser

    static func parseLRC(_ text: String) -> [MetalLyricLine] {
        guard let tagRegex = lrcTagRegex else { return [] }
        let rawLines = text.components(separatedBy: .newlines)
        struct RawEntry {
            let time: Double
            let content: String
        }
        var entries: [RawEntry] = []

        func parseFractionMs(_ fracStr: String) -> Double {
            var padded = fracStr
            while padded.count < 3 { padded += "0" }
            let prefix3 = String(padded.prefix(3))
            return (Double(prefix3) ?? 0) * 0.001
        }

        for raw in rawLines {
            let ns = raw as NSString
            let matches = tagRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            if matches.isEmpty { continue }
            var times: [Double] = []
            var lastEnd = 0
            for m in matches {
                let minVal = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let secVal = Double(ns.substring(with: m.range(at: 2))) ?? 0
                let fracStr = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) : "0"
                times.append(minVal * 60 + secVal + parseFractionMs(fracStr))
                lastEnd = m.range.location + m.range.length
            }
            let content = ns.substring(from: lastEnd).trimmingCharacters(in: .whitespacesAndNewlines)
            if content.isEmpty { continue }
            for t in times {
                entries.append(RawEntry(time: t, content: content))
            }
        }

        entries.sort { $0.time < $1.time }

        struct MergedEntry {
            let time: Double
            let primary: String
            var translation: String?
        }
        var merged: [MergedEntry] = []
        for e in entries {
            if let last = merged.last, abs(last.time - e.time) < 0.02, last.translation == nil {
                merged[merged.count - 1].translation = e.content
            } else {
                merged.append(MergedEntry(time: e.time, primary: e.content, translation: nil))
            }
        }

        var lines: [MetalLyricLine] = []
        for i in merged.indices {
            let item = merged[i]
            let nextTime = i < merged.count - 1 ? merged[i + 1].time : item.time + 4.0
            let lineEnd = max(item.time + 0.5, min(nextTime, item.time + 9.0))

            var syllables: [MetalLyricSyllable] = []
            if let enhRe = enhLrcRegex {
                let nsPrimary = item.primary as NSString
                let enhMatches = enhRe.matches(in: item.primary, range: NSRange(location: 0, length: nsPrimary.length))
                if !enhMatches.isEmpty {
                    for (idx, em) in enhMatches.enumerated() {
                        let m1 = Double(nsPrimary.substring(with: em.range(at: 1))) ?? 0
                        let s1 = Double(nsPrimary.substring(with: em.range(at: 2))) ?? 0
                        let f1 = em.range(at: 3).location != NSNotFound ? nsPrimary.substring(with: em.range(at: 3)) : "0"
                        let st = m1 * 60 + s1 + parseFractionMs(f1)

                        let et: Double
                        let nextRawTxt: String
                        if idx + 1 < enhMatches.count {
                            let nem = enhMatches[idx + 1]
                            let m2 = Double(nsPrimary.substring(with: nem.range(at: 1))) ?? 0
                            let s2 = Double(nsPrimary.substring(with: nem.range(at: 2))) ?? 0
                            let f2 = nem.range(at: 3).location != NSNotFound ? nsPrimary.substring(with: nem.range(at: 3)) : "0"
                            et = m2 * 60 + s2 + parseFractionMs(f2)
                            nextRawTxt = nsPrimary.substring(with: nem.range(at: 4))
                        } else {
                            et = lineEnd
                            nextRawTxt = ""
                        }

                        let rawTxt = nsPrimary.substring(with: em.range(at: 4))
                        let clean = rawTxt.trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.isEmpty { continue }
                        let lang = MetalUnicode.detectLang(clean)
                        let trail = MetalUnicode.endsWithWhitespace(rawTxt)
                            || (lang == .en && MetalUnicode.startsWithWhitespace(nextRawTxt))
                        syllables.append(MetalLyricSyllable(
                            id: "elrc-\(i)-\(idx)",
                            text: clean,
                            startTime: st,
                            endTime: max(st + 0.06, et),
                            lang: lang,
                            hasTrailingSpace: trail
                        ))
                    }
                } else {
                    syllables = splitLineEvenly(text: item.primary, lineStart: item.time, lineEnd: lineEnd, lineId: "lrc-\(i)")
                }
            } else {
                syllables = splitLineEvenly(text: item.primary, lineStart: item.time, lineEnd: lineEnd, lineId: "lrc-\(i)")
            }

            if !syllables.isEmpty {
                lines.append(MetalLyricLine(
                    id: "lrc-line-\(i)",
                    index: lines.count,
                    startTime: item.time,
                    endTime: max(lineEnd, syllables[syllables.count - 1].endTime),
                    role: .lead,
                    translation: item.translation,
                    syllables: syllables
                ))
            }
        }
        return lines
    }

    static func parseAuto(content: String, format: LyricFormat) -> [MetalLyricLine] {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if format == .ttml || trimmed.hasPrefix("<?xml") || trimmed.contains("<tt ") {
            let parsed = parseTTML(trimmed)
            if !parsed.isEmpty { return parsed }
        }

        if format == .yrc || (yrcDetectRegex?.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) != nil) {
            let parsed = parseYRC(trimmed)
            if !parsed.isEmpty { return parsed }
        }

        return parseLRC(trimmed)
    }

    static func attachTranslationLrc(_ lines: [MetalLyricLine], translationLrc: String?) -> [MetalLyricLine] {
        guard let translationLrc, !translationLrc.isEmpty, !lines.isEmpty else { return lines }
        let transLines = parseLRC(translationLrc)
        guard !transLines.isEmpty else { return lines }

        for line in lines {
            if line.translation != nil && !(line.translation?.isEmpty ?? true) { continue }
            var best: MetalLyricLine?
            var bestDiff = 0.42
            for tl in transLines {
                let diff = abs(tl.startTime - line.startTime)
                if diff < bestDiff {
                    bestDiff = diff
                    best = tl
                }
            }
            if let best {
                let text = best.syllables
                    .map { $0.text + ($0.hasTrailingSpace ? " " : "") }
                    .joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    line.translation = text
                }
            }
        }
        return lines
    }

    /// 整行上下文繁简转换并按字位 1:1 回填逐字音节（保留 TTML/QRC/KRC 全部时间戳与 ObjectIdentifier，自动避开日文原文汉字）
    static func applyChineseScript(to lines: [MetalLyricLine], mode: ChineseScriptMode) {
        guard mode != .original, !lines.isEmpty else { return }

        // 若整首原词含日文假名，视为日文歌曲：保护全部日文原文汉字，仅转换中文翻译行
        let songHasKana = lines.contains { line in
            line.syllables.contains { NativeLyricsCrypto.containsJapaneseKana($0.text) }
        }

        for line in lines {
            if !songHasKana {
                let lineHasKana = line.syllables.contains { NativeLyricsCrypto.containsJapaneseKana($0.text) }
                if !lineHasKana && !line.syllables.isEmpty {
                    // 整行拼接后按上下文语义一次转换（准确处理「头发/出发」「后面/皇后」等一简多繁），再精确切回各逐字音节
                    let joined = line.syllables.map(\.text).joined()
                    let converted = NativeLyricsCrypto.convertChineseScript(joined, mode: mode, protectJapanese: false)
                    let srcChars = Array(joined)
                    let dstChars = Array(converted)
                    if dstChars.count == srcChars.count {
                        var cursor = 0
                        for syl in line.syllables {
                            let len = syl.text.count
                            if cursor + len <= dstChars.count {
                                syl.text = String(dstChars[cursor..<(cursor + len)])
                            }
                            cursor += len
                        }
                    } else {
                        for syl in line.syllables {
                            syl.text = NativeLyricsCrypto.convertChineseScript(syl.text, mode: mode, protectJapanese: false)
                        }
                    }
                }
            }

            if let trans = line.translation, !trans.isEmpty {
                line.translation = NativeLyricsCrypto.convertChineseScript(trans, mode: mode, protectJapanese: true)
            }
        }
    }
}

// MARK: - 手动高光匹配（1:1 翻译自 src/core/lyrics/manualGlow.ts）

enum MetalManualGlowMarkState: Equatable {
    case all
    case indices(Set<Int>)

    func contains(_ index: Int) -> Bool {
        switch self {
        case .all: return true
        case .indices(let set): return set.contains(index)
        }
    }
}

final class MetalManualGlowResolver {
    struct Occurrence {
        let line: MetalLyricLine
        let text: String
        let index: Int
    }

    struct LineChoice {
        let text: String
        var occurrences: [Occurrence]
    }

    private static let textKeyPrefix = "text:"

    private static func syllableText(_ s: MetalLyricSyllable) -> String {
        s.text + (s.hasTrailingSpace ? " " : "")
    }

    /// 等价 JS `normalizeManualGlowText`，按 UTF-16/Character 序列保留源偏移映射
    static func normalize(_ text: String, sourceOffsets: inout [Int]?) -> String {
        let chars = Array(text)
        var out = ""
        var i = 0
        while i < chars.count {
            if chars[i].unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }) {
                let start = i
                while i < chars.count && chars[i].unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }) {
                    i += 1
                }
                let prevHan = start > 0 && MetalUnicode.containsHan(String(chars[start - 1]))
                let nextHan = i < chars.count && MetalUnicode.containsHan(String(chars[i]))
                if start == 0 || i == chars.count || (prevHan && nextHan) {
                    continue
                }
                out.append(" ")
                sourceOffsets?.append(start)
            } else {
                out.append(chars[i])
                sourceOffsets?.append(i)
                i += 1
            }
        }
        return out
    }

    static func normalize(_ text: String) -> String {
        var ignored: [Int]? = nil
        return normalize(text, sourceOffsets: &ignored)
    }

    static func buildLineChoices(from lines: [MetalLyricLine]) -> [String: LineChoice] {
        var choices: [String: LineChoice] = [:]
        for (idx, line) in lines.enumerated() {
            if line.id.hasPrefix("placeholder-") { continue }
            let text = line.syllables.map(syllableText).joined()
            let normalized = normalize(text)
            if normalized.isEmpty { continue }
            let key = textKeyPrefix + normalized
            if var existing = choices[key] {
                existing.occurrences.append(Occurrence(line: line, text: text, index: idx))
                choices[key] = existing
            } else {
                choices[key] = LineChoice(
                    text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                    occurrences: [Occurrence(line: line, text: text, index: idx)]
                )
            }
        }
        return choices
    }

    static func resolveGlyphs(
        choices: [String: LineChoice],
        marks: [ManualGlowMark]
    ) -> [ObjectIdentifier: MetalManualGlowMarkState] {
        var glyphs: [ObjectIdentifier: MetalManualGlowMarkState] = [:]
        for mark in marks {
            let lineKey = mark.lineKey.hasPrefix(textKeyPrefix) ? mark.lineKey : (textKeyPrefix + normalize(mark.lineKey))
            guard let choice = choices[lineKey] else { continue }
            let normalizedPhrase = normalize(mark.phrase)
            for occ in choice.occurrences {
                markOccurrence(&glyphs, occurrence: occ, phrase: normalizedPhrase)
            }
        }
        return glyphs
    }

    private static func markOccurrence(
        _ glyphs: inout [ObjectIdentifier: MetalManualGlowMarkState],
        occurrence: Occurrence,
        phrase: String
    ) {
        if phrase.isEmpty {
            for syl in occurrence.line.syllables {
                glyphs[ObjectIdentifier(syl)] = .all
            }
            return
        }

        var offsetsOpt: [Int]? = []
        let normalized = normalize(occurrence.text, sourceOffsets: &offsetsOpt)
        guard let sourceOffsets = offsetsOpt else { return }

        let normChars = Array(normalized)
        let phraseChars = Array(phrase)
        guard !phraseChars.isEmpty, normChars.count >= phraseChars.count else { return }

        var charOffsets = Set<Int>()
        for start in 0...(normChars.count - phraseChars.count) {
            var matched = true
            for k in 0..<phraseChars.count {
                if normChars[start + k] != phraseChars[k] {
                    matched = false
                    break
                }
            }
            if matched {
                for k in 0..<phraseChars.count {
                    charOffsets.insert(sourceOffsets[start + k])
                }
            }
        }
        guard !charOffsets.isEmpty else { return }

        var offset = 0
        for syl in occurrence.line.syllables {
            let oid = ObjectIdentifier(syl)
            let sylChars = Array(syl.text)
            if case .all = glyphs[oid] {
                // already all
            } else {
                var indices: Set<Int>
                if case .indices(let existing) = glyphs[oid] {
                    indices = existing
                } else {
                    indices = []
                }
                for idx in 0..<sylChars.count {
                    if charOffsets.contains(offset + idx) {
                        indices.insert(idx)
                    }
                }
                if !indices.isEmpty {
                    glyphs[oid] = .indices(indices)
                }
            }
            offset += sylChars.count + (syl.hasTrailingSpace ? 1 : 0)
        }
    }
}

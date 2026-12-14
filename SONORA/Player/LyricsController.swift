import Foundation
import Combine

// MARK: - Lyric models

struct LyricLine: Identifiable, Equatable {
    let id = UUID()
    /// 起始时间（秒）
    let time: Double
    /// 原文
    let text: String
    /// 翻译（可能为空）
    var translation: String?

    static func == (lhs: LyricLine, rhs: LyricLine) -> Bool {
        lhs.time == rhs.time && lhs.text == rhs.text && lhs.translation == rhs.translation
    }
}

enum LyricsStatus: Equatable {
    case idle
    case loading
    case loaded
    case unavailable(String)
}

// MARK: - LRC parser

enum LyricParser {
    /// 解析标准 LRC。支持一行多个时间标签、`[mm:ss.xxx]`、`[mm:ss:xxx]`。
    /// 返回按时间升序排列的歌词行。
    static func parseLRC(_ text: String) -> [(time: Double, text: String)] {
        var result: [(Double, String)] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            var times: [Double] = []
            var rest = line[...]

            // 逐段剥离行首时间标签
            while rest.first == "[" {
                guard let close = rest.firstIndex(of: "]") else { break }
                let tag = String(rest[rest.index(after: rest.startIndex)..<close])
                if let time = parseTimeTag(tag) {
                    times.append(time)
                    rest = rest[rest.index(after: close)...]
                } else {
                    // 非时间标签（如 [ti:]、[ar:]）直接丢弃该行
                    times.removeAll()
                    break
                }
            }

            guard !times.isEmpty else { continue }
            let content = String(rest).trimmingCharacters(in: .whitespaces)
            for time in times {
                result.append((time, content))
            }
        }

        result.sort { $0.0 < $1.0 }
        return result.map { (time: $0.0, text: $0.1) }
    }

    private static func parseTimeTag(_ tag: String) -> Double? {
        // 允许 mm:ss / mm:ss.xx / mm:ss:xx / hh:mm:ss.xx
        let parts = tag.split(whereSeparator: { $0 == ":" || $0 == "." })
        guard parts.count >= 2 else { return nil }
        let numbers = parts.compactMap { Double($0) }
        guard numbers.count == parts.count else { return nil }

        switch numbers.count {
        case 2:
            return numbers[0] * 60 + numbers[1]
        case 3:
            // mm:ss.xxx 或 hh:mm:ss
            if tag.contains(".") {
                return numbers[0] * 60 + numbers[1] + numbers[2] / pow(10, Double(String(parts[2]).count))
            }
            return numbers[0] * 3600 + numbers[1] * 60 + numbers[2]
        case 4:
            return numbers[0] * 3600 + numbers[1] * 60 + numbers[2] + numbers[3] / pow(10, Double(String(parts[3]).count))
        default:
            return nil
        }
    }

    /// LX 逐字歌词（`[mm:ss.xxx]<mm:ss.xxx>字...`）转成普通 LRC 行。
    static func stripWordTags(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
    }

    /// 合并原文与翻译，按时间对齐。
    static func merge(original: [(time: Double, text: String)],
                      translated: [(time: Double, text: String)]) -> [LyricLine] {
        guard !translated.isEmpty else {
            return original.map { LyricLine(time: $0.time, text: $0.text) }
        }
        var translationMap: [Int: String] = [:]
        for item in translated {
            let key = Int((item.time * 10).rounded())
            if translationMap[key] == nil {
                translationMap[key] = item.text
            }
        }
        return original.map { line in
            let key = Int((line.time * 10).rounded())
            return LyricLine(time: line.time, text: line.text, translation: translationMap[key])
        }
    }
}

// MARK: - Lyrics controller

@MainActor
final class LyricsController: ObservableObject {
    @Published private(set) var lines: [LyricLine] = []
    /// Metal 歌词引擎需要的原始文本
    @Published private(set) var rawLyric: String = ""
    @Published private(set) var rawTranslation: String = ""
    @Published private(set) var rawWordLyric: String = ""
    @Published private(set) var status: LyricsStatus = .idle
    @Published private(set) var currentIndex: Int = -1

    private(set) var loadedTrackID: String?
    /// 当前歌词所属曲目 id（供歌词舞台判断歌词是否已切换到新曲）
    var trackID: String? { loadedTrackID }
    private var loadToken = UUID()

    func clear() {
        loadToken = UUID()
        lines = []
        currentIndex = -1
        loadedTrackID = nil
        status = .idle
    }

    /// 按播放进度更新时间轴
    func update(progress seconds: Double) {
        guard !lines.isEmpty else {
            if currentIndex != -1 { currentIndex = -1 }
            return
        }
        // 二分查找最后一个 time <= seconds 的行
        var low = 0
        var high = lines.count - 1
        var found = -1
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].time <= seconds + 0.15 {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        if found != currentIndex {
            currentIndex = found
        }
    }

    /// 加载歌词（同一首歌只请求一次）
    func load(track: MusicTrack, source: SourceManager, force: Bool = false) async {
        if !force, loadedTrackID == track.id, status == .loaded { return }
        if !force, loadedTrackID == track.id, case .loading = status { return }

        let token = UUID()
        loadToken = token
        loadedTrackID = track.id
        lines = []
        rawLyric = ""
        rawTranslation = ""
        rawWordLyric = ""
        currentIndex = -1
        status = .loading

        do {
            let payload = try await LyricProvider.fetch(track: track, source: source)
            guard loadToken == token else { return }

            let originalRaw = (payload["lyric"] as? String) ?? ""
            let translatedRaw = (payload["tlyric"] as? String) ?? ""
            let wordRaw = (payload["lxlyric"] as? String) ?? ""

            rawLyric = originalRaw
            rawTranslation = translatedRaw
            rawWordLyric = wordRaw

            var original = LyricParser.parseLRC(originalRaw)
            if original.isEmpty, !wordRaw.isEmpty {
                original = LyricParser.parseLRC(LyricParser.stripWordTags(wordRaw))
            }
            let translated = LyricParser.parseLRC(translatedRaw)

            guard !original.isEmpty else {
                status = .unavailable("暂无歌词")
                DebugLog.write("[LYRIC] empty \(track.name)")
                return
            }
            lines = LyricParser.merge(original: original, translated: translated)
            status = .loaded
            DebugLog.write("[LYRIC] loaded \(track.name) lines=\(lines.count)")
        } catch {
            guard loadToken == token else { return }
            status = .unavailable((error as? LocalizedError)?.errorDescription ?? "暂无歌词")
            DebugLog.write("[LYRIC] failed \(track.name) \(error.localizedDescription)")
        }
    }
}

// MARK: - Lyric providers

/// 歌词获取顺序：
/// 1. 当前 LX 音源的 lyric action（最准确）
/// 2. 同平台公开歌词接口（酷我 / 酷狗）
/// 3. 网易云搜索同曲后取歌词（跨平台兜底）
@MainActor
enum LyricProvider {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
        ]
        return URLSession(configuration: configuration)
    }()

    static func fetch(track: MusicTrack, source: SourceManager) async throws -> [String: Any] {
        var lastError: Error?

        // 1) 音源自带 lyric
        if source.supportsLyric(for: track.platform) {
            do {
                let payload = try await source.lyric(for: track)
                if let lyric = payload["lyric"] as? String, !lyric.isEmpty {
                    DebugLog.write("[LYRIC] source \(track.platform.rawValue)")
                    return payload
                }
                if let word = payload["lxlyric"] as? String, !word.isEmpty {
                    DebugLog.write("[LYRIC] source lxlyric \(track.platform.rawValue)")
                    return payload
                }
            } catch {
                lastError = error
                DebugLog.write("[LYRIC] source failed \(error.localizedDescription)")
            }
        }

        // 2) 同平台公开接口
        switch track.platform {
        case .kw:
            if let payload = try? await kuwoLyric(songmid: track.songmid) { return payload }
        case .kg:
            if let payload = try? await kugouLyricByHash(track: track) { return payload }
        default:
            break
        }

        // 3) 酷狗按歌名搜索歌词（与来源平台无关）
        if let payload = try? await kugouLyricByKeyword(track: track) { return payload }

        // 4) 网易云多候选兜底
        if let payload = try? await neteaseLyric(track: track) { return payload }

        throw lastError ?? AppError.message("暂无歌词")
    }

    // MARK: 酷我

    private static func kuwoLyric(songmid: String) async throws -> [String: Any] {
        guard let url = URL(string: "https://m.kuwo.cn/newh5/singles/songinfoandlrc?musicId=\(songmid)") else {
            throw AppError.message("歌词地址无效")
        }
        let data = try await request(url, headers: ["Referer": "https://m.kuwo.cn/"])
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let list = payload["lrclist"] as? [[String: Any]], !list.isEmpty else {
            throw AppError.message("暂无歌词")
        }
        var text = ""
        for item in list {
            let time = doubleValue(item["time"])
            let content = stringValue(item["lineLyric"])
            let minutes = Int(time) / 60
            let seconds = time - Double(minutes * 60)
            text += String(format: "[%02d:%05.2f]%@\n", minutes, seconds, content)
        }
        guard !text.isEmpty else { throw AppError.message("暂无歌词") }
        DebugLog.write("[LYRIC] kuwo api")
        return ["lyric": text]
    }

    // MARK: 酷狗（按 hash）

    private static func kugouLyricByHash(track: MusicTrack) async throws -> [String: Any] {
        let meta = track.payload["meta"] as? [String: Any] ?? [:]
        var hash = stringValue(track.payload["hash"])
        if hash.isEmpty { hash = stringValue(meta["hash"]) }
        guard !hash.isEmpty else { throw AppError.message("暂无歌词") }

        var components = URLComponents(string: "https://krcs.kugou.com/search")
        components?.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: ""),
            URLQueryItem(name: "duration", value: ""),
            URLQueryItem(name: "hash", value: hash),
        ]
        guard let url = components?.url else { throw AppError.message("歌词地址无效") }
        let data = try await request(url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]], !candidates.isEmpty else {
            throw AppError.message("暂无歌词")
        }
        DebugLog.write("[LYRIC] kugou hash api")
        return try await downloadKugouLyric(candidates: candidates, track: track)
    }

    // MARK: 酷狗（按歌名）

    private static func kugouLyricByKeyword(track: MusicTrack) async throws -> [String: Any] {
        var components = URLComponents(string: "https://krcs.kugou.com/search")
        components?.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: track.name),
            URLQueryItem(name: "duration", value: track.duration > 0 ? String(Int(track.duration * 1000)) : ""),
            URLQueryItem(name: "hash", value: ""),
        ]
        guard let url = components?.url else { throw AppError.message("歌词地址无效") }
        let data = try await request(url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]], !candidates.isEmpty else {
            throw AppError.message("暂无歌词")
        }
        DebugLog.write("[LYRIC] kugou keyword api")
        return try await downloadKugouLyric(candidates: candidates, track: track)
    }

    private static func downloadKugouLyric(candidates: [[String: Any]], track: MusicTrack) async throws -> [String: Any] {
        // 按时长接近程度排序，最多尝试 3 个候选
        let sorted = candidates.sorted { lhs, rhs in
            let l = abs(Double(intValue(lhs["duration"])) / 1000 - track.duration)
            let r = abs(Double(intValue(rhs["duration"])) / 1000 - track.duration)
            return l < r
        }
        for candidate in sorted.prefix(3) {
            guard let id = stringValue(candidate["id"]) as String?, !id.isEmpty,
                  let accesskey = candidate["accesskey"] as? String else { continue }
            var components = URLComponents(string: "https://lyrics.kugou.com/download")
            components?.queryItems = [
                URLQueryItem(name: "ver", value: "1"),
                URLQueryItem(name: "client", value: "pc"),
                URLQueryItem(name: "id", value: id),
                URLQueryItem(name: "accesskey", value: accesskey),
                URLQueryItem(name: "fmt", value: "lrc"),
                URLQueryItem(name: "charset", value: "utf8"),
            ]
            guard let url = components?.url,
                  let data = try? await request(url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let base64 = root["content"] as? String,
                  let lyricData = Data(base64Encoded: base64),
                  let text = String(data: lyricData, encoding: .utf8),
                  !text.isEmpty else { continue }
            return ["lyric": LyricParser.stripWordTags(text)]
        }
        throw AppError.message("暂无歌词")
    }

    // MARK: 网易云兜底

    private static func neteaseLyric(track: MusicTrack) async throws -> [String: Any] {
        let candidates = try await SearchService.shared.search(
            platform: .wy,
            keyword: "\(track.name) \(track.singer)".trimmingCharacters(in: .whitespaces),
            page: 1,
            limit: 10
        )
        for match in rankedMatches(candidates, for: track).prefix(5) {
            var components = URLComponents(string: "https://music.163.com/api/song/lyric")
            components?.queryItems = [
                URLQueryItem(name: "id", value: match.songmid),
                URLQueryItem(name: "lv", value: "1"),
                URLQueryItem(name: "kv", value: "1"),
                URLQueryItem(name: "tv", value: "-1"),
            ]
            guard let url = components?.url,
                  let data = try? await request(url, headers: ["Referer": "https://music.163.com/"]),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let lyric = (root["lrc"] as? [String: Any])?["lyric"] as? String ?? ""
            guard !lyric.isEmpty else { continue }
            let translation = (root["tlyric"] as? [String: Any])?["lyric"] as? String ?? ""
            DebugLog.write("[LYRIC] netease api \(match.songmid)")
            var payload: [String: Any] = ["lyric": lyric]
            if !translation.isEmpty { payload["tlyric"] = translation }
            return payload
        }
        throw AppError.message("暂无歌词")
    }

    private static func rankedMatches(_ tracks: [MusicTrack], for original: MusicTrack) -> [MusicTrack] {
        func normalize(_ text: String) -> String {
            let allowed = CharacterSet.alphanumerics
            return String(text.lowercased().unicodeScalars.filter { allowed.contains($0) })
        }
        let name = normalize(original.name)
        let singer = normalize(original.singer)
        guard !name.isEmpty else { return [] }

        return tracks.compactMap { candidate -> (MusicTrack, Int)? in
            let candidateName = normalize(candidate.name)
            guard !candidateName.isEmpty else { return nil }
            var score = 0
            if candidateName == name { score += 100 }
            else if candidateName.contains(name) || name.contains(candidateName) { score += 40 }
            else { return nil }

            let candidateSinger = normalize(candidate.singer)
            if !singer.isEmpty, !candidateSinger.isEmpty {
                if candidateSinger == singer { score += 40 }
                else if candidateSinger.contains(singer) || singer.contains(candidateSinger) { score += 20 }
                else { score -= 25 }
            }
            let delta = abs(candidate.duration - original.duration)
            if delta > 0, delta <= 5 { score += 15 }
            else if delta > 60 { score -= 20 }
            return (candidate, score)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    private static func request(_ url: URL, headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: url)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw AppError.message("歌词请求失败")
        }
        return data
    }
}

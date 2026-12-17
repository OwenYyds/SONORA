import Foundation

/// 歌词内存缓存：按音源 + 曲目键保存，最多 60 首。
@MainActor
final class LyricCache {
    static let shared = LyricCache()

    private var storage: [String: [String: Any]] = [:]
    private var order: [String] = []
    private var parsedStorage: [String: LyricsDocument] = [:]
    private var parsedOrder: [String] = []
    private let limit = 60
    private let parsedLimit = 40

    var count: Int { storage.count }

    func value(for key: String) -> [String: Any]? {
        guard let value = storage[key] else { return nil }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
        return value
    }

    func set(_ value: [String: Any], for key: String) {
        storage[key] = value
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
        order.append(key)
        while order.count > limit {
            let old = order.removeFirst()
            storage.removeValue(forKey: old)
        }
    }

    /// 已解析歌词文档缓存：切回听过的歌时不再重复请求和解析。
    func document(for key: String) -> LyricsDocument? {
        guard let value = parsedStorage[key] else { return nil }
        if let index = parsedOrder.firstIndex(of: key) {
            parsedOrder.remove(at: index)
            parsedOrder.append(key)
        }
        return value
    }

    func setDocument(_ value: LyricsDocument, for key: String) {
        parsedStorage[key] = value
        if let index = parsedOrder.firstIndex(of: key) { parsedOrder.remove(at: index) }
        parsedOrder.append(key)
        while parsedOrder.count > parsedLimit {
            let old = parsedOrder.removeFirst()
            parsedStorage.removeValue(forKey: old)
        }
    }

    func clear() {
        storage.removeAll()
        order.removeAll()
        parsedStorage.removeAll()
        parsedOrder.removeAll()
    }
}

/// 歌词获取顺序：
/// 1. 当前 LX 音源的 lyric action（最准确，可能直接带逐字歌词）
/// 2. 同平台公开接口（酷我 / 酷狗）
/// 3. 酷狗按歌名搜索兜底
/// 4. 网易云搜索同曲后取歌词兜底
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
                    var merged = payload
                    // 部分 LX 音源只返回主歌词/翻译；网易云曲目直接按 ID 补齐音译，避免额外搜索。
                    let hasRomanization = !((merged["rlyric"] as? String) ?? "").isEmpty
                        || !((merged["romalrc"] as? String) ?? "").isEmpty
                    if track.platform == .wy, !hasRomanization,
                       let extra = try? await neteaseLyricByID(songmid: track.songmid) {
                        for key in ["tlyric", "romalrc"] {
                            if ((merged[key] as? String) ?? "").isEmpty, let value = extra[key] as? String, !value.isEmpty {
                                merged[key] = value
                            }
                        }
                    }
                    DebugLog.write("[LYRIC] source \(track.platform.rawValue)")
                    return merged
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
            // 远端字段可能是 NaN/Infinity/超大值，直接 Int(time) 会触发运行时崩溃
            guard time.isFinite, time >= 0, time < 10_000_000 else { continue }
            let content = stringValue(item["lineLyric"])
            let minutes = Int(time) / 60
            let seconds = time - Double(minutes * 60)
            text += String(format: "[%02d:%05.2f]%@\n", locale: Locale(identifier: "en_US_POSIX"), minutes, seconds, content)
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
        let durationMs = track.duration.isFinite && track.duration > 0
            ? String(Int((min(track.duration, 86_400) * 1000).rounded()))
            : ""
        var components = URLComponents(string: "https://krcs.kugou.com/search")
        components?.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: track.name),
            URLQueryItem(name: "duration", value: durationMs),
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
            guard let id = candidate["id"] as? String, !id.isEmpty,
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
            return ["lyric": text]
        }
        throw AppError.message("暂无歌词")
    }

    // MARK: 网易云兜底

    private static func neteaseLyricByID(songmid: String) async throws -> [String: Any] {
        guard !songmid.isEmpty else { throw AppError.message("暂无歌词") }
        var components = URLComponents(string: "https://music.163.com/api/song/lyric")
        components?.queryItems = [
            URLQueryItem(name: "id", value: songmid),
            URLQueryItem(name: "lv", value: "1"),
            URLQueryItem(name: "kv", value: "1"),
            URLQueryItem(name: "tv", value: "-1"),
            URLQueryItem(name: "rv", value: "1"),
        ]
        guard let url = components?.url,
              let data = try? await request(url, headers: ["Referer": "https://music.163.com/"]),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError.message("暂无歌词")
        }
        var payload: [String: Any] = [:]
        if let lyric = (root["lrc"] as? [String: Any])?["lyric"] as? String, !lyric.isEmpty {
            payload["lyric"] = lyric
        }
        if let translation = (root["tlyric"] as? [String: Any])?["lyric"] as? String, !translation.isEmpty {
            payload["tlyric"] = translation
        }
        if let romanization = (root["romalrc"] as? [String: Any])?["lyric"] as? String, !romanization.isEmpty {
            payload["romalrc"] = romanization
        }
        return payload
    }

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
                URLQueryItem(name: "rv", value: "1"),
            ]
            guard let url = components?.url,
                  let data = try? await request(url, headers: ["Referer": "https://music.163.com/"]),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let lyric = (root["lrc"] as? [String: Any])?["lyric"] as? String ?? ""
            guard !lyric.isEmpty else { continue }
            let translation = (root["tlyric"] as? [String: Any])?["lyric"] as? String ?? ""
            let romanization = (root["romalrc"] as? [String: Any])?["lyric"] as? String ?? ""
            DebugLog.write("[LYRIC] netease api \(match.songmid)")
            var payload: [String: Any] = ["lyric": lyric]
            if !translation.isEmpty { payload["tlyric"] = translation }
            if !romanization.isEmpty { payload["romalrc"] = romanization }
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

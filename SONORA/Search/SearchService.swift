import Foundation
import UIKit

/// 部分第三方接口（如 QQ 歌单搜索）会混入非法 UTF-8 字节，直接 JSONSerialization 会整体失败。
/// 首次解析失败时用 UTF-8 容错解码替换非法字节，再解析一次。
private func decodeJSON(_ data: Data) throws -> Any {
    do {
        return try JSONSerialization.jsonObject(with: data)
    } catch {
        let sanitized = String(decoding: data, as: UTF8.self)
        return try JSONSerialization.jsonObject(with: Data(sanitized.utf8))
    }
}

/// 搜索框输入预测：展示文本与真正提交的查询词可以不同（例如“周杰伦全部歌曲”实际搜索“周杰伦”）。
struct SearchSuggestion: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case artist
        case song
        case keyword

        var symbol: String {
            switch self {
            case .artist: return "music.mic"
            case .song: return "music.note"
            case .keyword: return "magnifyingglass"
            }
        }
    }

    let text: String
    let query: String
    let kind: Kind

    var id: String { "\(kind.rawValue)|\(text)|\(query)" }
}

struct SearchService {
    static let shared = SearchService()

    private let session: URLSession

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) lx-music-mobile/2.0.0",
            "Accept": "application/json, text/plain, */*",
        ]
        session = URLSession(configuration: configuration)
    }

    func search(platform: MusicPlatform, keyword: String, page: Int, limit: Int = 30) async throws -> [MusicTrack] {
        switch platform {
        case .kw:
            return try await searchKW(keyword: keyword, page: page, limit: limit)
        case .kg:
            return try await searchKG(keyword: keyword, page: page, limit: limit)
        case .tx:
            return try await searchTX(keyword: keyword, page: page, limit: limit)
        case .wy:
            return try await searchWY(keyword: keyword, page: page, limit: limit)
        case .mg:
            return try await searchMG(keyword: keyword, page: page, limit: limit)
        }
    }

    // MARK: - 酷我

    private func searchKW(keyword: String, page: Int, limit: Int) async throws -> [MusicTrack] {
        var components = URLComponents(string: "http://search.kuwo.cn/r.s")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "kt"),
            URLQueryItem(name: "all", value: keyword),
            URLQueryItem(name: "pn", value: String(max(0, page - 1))),
            URLQueryItem(name: "rn", value: String(limit)),
            URLQueryItem(name: "uid", value: "794762570"),
            URLQueryItem(name: "ver", value: "kwplayer_ar_9.2.2.1"),
            URLQueryItem(name: "vipver", value: "1"),
            URLQueryItem(name: "show_copyright_off", value: "1"),
            URLQueryItem(name: "newver", value: "1"),
            URLQueryItem(name: "ft", value: "music"),
            URLQueryItem(name: "cluster", value: "0"),
            URLQueryItem(name: "strategy", value: "2012"),
            URLQueryItem(name: "encoding", value: "utf8"),
            URLQueryItem(name: "rformat", value: "json"),
            URLQueryItem(name: "vermerge", value: "1"),
            URLQueryItem(name: "mobi", value: "1"),
            URLQueryItem(name: "issubtitle", value: "1"),
        ]
        guard let url = components?.url else { throw AppError.message("酷我搜索地址无效") }
        let data = try await request(url)
        guard let root = try decodeJSON(data) as? [String: Any] else {
            throw AppError.message("酷我搜索返回格式不正确")
        }
        let list = root["abslist"] as? [[String: Any]] ?? []
        return list.compactMap { item -> MusicTrack? in
            let rawID = stringValue(item["MUSICRID"])
            let songmid = rawID.replacingOccurrences(of: "MUSIC_", with: "")
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["SONGNAME"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singer = stringValue(item["ARTIST"]).replacingOccurrences(of: "&", with: "、")
            let albumName = stringValue(item["ALBUM"])
            let albumId = stringValue(item["ALBUMID"])
            let seconds = Int(doubleValue(item["DURATION"]))
            let interval = Self.formatTime(seconds)
            let quality = Self.parseKWQuality(stringValue(item["N_MINFO"]))
            let payload: [String: Any] = [
                "source": "kw",
                "songmid": songmid,
                "name": name,
                "singer": singer,
                "albumName": albumName,
                "albumId": albumId,
                "interval": interval,
                "img": "",
                "types": quality.types,
                "_types": quality.details,
                "typeUrl": [String: Any](),
            ]
            return MusicTrack(
                platform: .kw,
                songmid: songmid,
                name: name,
                singer: singer,
                albumName: albumName,
                albumId: albumId,
                interval: interval,
                imageURL: nil,
                payload: payload
            )
        }
    }

    static func parseKWQuality(_ text: String) -> (types: [[String: Any]], details: [String: Any]) {
        var types: [[String: Any]] = []
        var details: [String: Any] = [:]
        var seen = Set<String>()
        for part in text.split(separator: ";") {
            let fields = part.split(separator: ",")
            var bitrate = 0
            var size = ""
            for field in fields {
                let pair = field.split(separator: ":", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { continue }
                if pair[0] == "bitrate" { bitrate = Int(pair[1]) ?? 0 }
                if pair[0] == "size" { size = pair[1] }
            }
            let type: String
            switch bitrate {
            case 4000: type = "flac24bit"
            case 2000: type = "flac"
            case 320: type = "320k"
            case 128: type = "128k"
            default: continue
            }
            guard seen.insert(type).inserted else { continue }
            types.append(["type": type, "size": size])
            details[type] = ["size": size]
        }
        if types.isEmpty {
            types = [["type": "128k", "size": ""]]
            details["128k"] = ["size": ""]
        }
        return (types, details)
    }

    // MARK: - 酷狗

    private func searchKG(keyword: String, page: Int, limit: Int) async throws -> [MusicTrack] {
        var components = URLComponents(string: "http://songsearch.kugou.com/song_search_v2")
        components?.queryItems = [
            URLQueryItem(name: "platform", value: "AndroidFilter"),
            URLQueryItem(name: "iscorrection", value: "1"),
            URLQueryItem(name: "keyword", value: keyword),
            URLQueryItem(name: "hifiquality", value: "0"),
            URLQueryItem(name: "pagesize", value: String(limit)),
            URLQueryItem(name: "PrivilegeFilter", value: "0"),
            URLQueryItem(name: "page", value: String(max(1, page))),
        ]
        guard let url = components?.url else { throw AppError.message("酷狗搜索地址无效") }
        let data = try await request(url)
        guard let root = try decodeJSON(data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let list = payload["lists"] as? [[String: Any]] else {
            throw AppError.message("酷狗搜索返回格式不正确")
        }
        return list.compactMap { item -> MusicTrack? in
            let songmid = stringValue(item["Audioid"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["OriSongName"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singers = (item["Singers"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let singer = singers.isEmpty ? stringValue(item["SingerName"]) : singers.joined(separator: "、")
            let albumName = stringValue(item["AlbumName"])
            let albumId = stringValue(item["AlbumID"])
            let seconds = Int(doubleValue(item["Duration"]))
            let interval = Self.formatTime(seconds)
            let hash = stringValue(item["FileHash"]).uppercased()
            let quality = Self.parseKGQuality(item)
            var imageText = stringValue(item["Image"]).replacingOccurrences(of: "{size}", with: "500")
            if imageText.hasPrefix("http://") {
                imageText = "https://" + String(imageText.dropFirst(7))
            }
            let imageURL = URL(string: imageText)
            var payload: [String: Any] = [
                "source": "kg",
                "songmid": songmid,
                "name": name,
                "singer": singer,
                "albumName": albumName,
                "albumId": albumId,
                "interval": interval,
                "img": imageText,
                "hash": hash,
                "albumAudioId": stringValue(item["MixSongID"]),
                "types": quality.types,
                "_types": quality.details,
                "typeUrl": [String: Any](),
            ]
            if let image = payload["img"] as? String, image.isEmpty {
                payload["img"] = ""
            }
            return MusicTrack(
                platform: .kg,
                songmid: songmid,
                name: name,
                singer: singer,
                albumName: albumName,
                albumId: albumId,
                interval: interval,
                imageURL: imageURL,
                payload: payload
            )
        }
    }

    static func parseKGQuality(_ item: [String: Any]) -> (types: [[String: Any]], details: [String: Any]) {
        var types: [[String: Any]] = []
        var details: [String: Any] = [:]
        func add(_ type: String, hash: String, size: Int) {
            guard !hash.isEmpty, details[type] == nil else { return }
            let sizeText = size > 0 ? String(format: "%.1fM", locale: Locale(identifier: "en_US_POSIX"), Double(size) / 1_048_576) : ""
            types.append(["type": type, "size": sizeText])
            details[type] = ["hash": hash.uppercased(), "size": sizeText]
        }
        add("128k", hash: stringValue(item["FileHash"]), size: intValue(item["FileSize"]))
        add("320k", hash: stringValue(item["HQFileHash"]), size: intValue(item["HQFileSize"]))
        add("flac", hash: stringValue(item["SQFileHash"]), size: intValue(item["SQFileSize"]))
        add("flac24bit", hash: stringValue(item["ResFileHash"]), size: intValue(item["ResFileSize"]))
        if types.isEmpty {
            types = [["type": "128k", "size": ""]]
            details["128k"] = ["hash": stringValue(item["FileHash"]).uppercased(), "size": ""]
        }
        return (types, details)
    }

    // MARK: - HTTP

    private func request(
        _ url: URL,
        headers: [String: String] = [:],
        method: String = "GET",
        body: Data? = nil
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AppError.message("搜索请求失败（HTTP \(code)）")
        }
        return data
    }

    // MARK: - QQ 音乐

    private func searchTX(keyword: String, page: Int, limit: Int) async throws -> [MusicTrack] {
        // QQ 音乐新版搜索接口（musicu.fcg）；旧的 c.y.qq.com/soso/fcgi-bin/search_for_qq_cp 已失效返回 500
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw AppError.message("QQ 音乐搜索地址无效")
        }
        let payload: [String: Any] = [
            "comm": ["ct": 19, "cv": 1859, "uin": "0"],
            "req": [
                "method": "DoSearchForQQMusicDesktop",
                "module": "music.search.SearchCgiService",
                "param": [
                    "num_per_page": limit,
                    "page_num": page,
                    "query": keyword,
                    "search_type": 0,
                    "grp": 1,
                ],
            ],
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        // QQ 接口偶发限流：空结果时稍等重试一次
        var list: [[String: Any]] = []
        for attempt in 0..<2 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw AppError.message("QQ 音乐搜索请求失败（HTTP \(code)）")
            }
            guard let root = try decodeJSON(data) as? [String: Any],
                  let reqObj = root["req"] as? [String: Any],
                  let dataObj = reqObj["data"] as? [String: Any],
                  let body = dataObj["body"] as? [String: Any],
                  let song = body["song"] as? [String: Any],
                  let items = song["list"] as? [[String: Any]] else {
                throw AppError.message("QQ 音乐搜索返回格式不正确")
            }
            list = items
            if !list.isEmpty { break }
        }
        return list.compactMap { item -> MusicTrack? in
            let songmid = stringValue(item["mid"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singers = (item["singer"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let album = item["album"] as? [String: Any] ?? [:]
            let albumName = stringValue(album["name"])
            let albumId = stringValue(album["mid"])
            let seconds = intValue(item["interval"])
            let interval = Self.formatTime(seconds)
            let file = item["file"] as? [String: Any] ?? [:]
            let mediaMid = stringValue(file["media_mid"]).isEmpty ? songmid : stringValue(file["media_mid"])
            let types = qualityTypes(sizes: [
                ("128k", intValue(file["size_128mp3"])),
                ("320k", intValue(file["size_320mp3"])),
                ("flac", intValue(file["size_flac"])),
                ("flac24bit", intValue(file["size_hires"])),
            ])
            let image = albumId.isEmpty ? nil : URL(string: "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(albumId).jpg")
            return makeTrack(
                platform: .tx,
                songmid: songmid,
                name: name,
                singer: singers.joined(separator: "、"),
                albumName: albumName,
                albumId: albumId,
                interval: interval,
                imageURL: image,
                types: types.types,
                details: types.details,
                extra: [
                    "songId": item["id"] ?? songmid,
                    "strMediaMid": mediaMid,
                    "albumMid": albumId,
                ]
            )
        }
    }

    // MARK: - 网易云

    private func searchWY(keyword: String, page: Int, limit: Int) async throws -> [MusicTrack] {
        var components = URLComponents(string: "https://music.163.com/api/search/get/web")
        components?.queryItems = [
            URLQueryItem(name: "s", value: keyword),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "offset", value: String((page - 1) * limit)),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "total", value: "true"),
        ]
        guard let url = components?.url else { throw AppError.message("网易云搜索地址无效") }
        let data = try await request(url, headers: [
            "Referer": "https://music.163.com/",
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1",
        ])
        guard let root = try decodeJSON(data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let list = result["songs"] as? [[String: Any]] else {
            throw AppError.message("网易云搜索返回格式不正确")
        }
        return list.compactMap { item -> MusicTrack? in
            let songmid = stringValue(item["id"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singers = (item["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let album = item["album"] as? [String: Any] ?? [:]
            let albumName = stringValue(album["name"])
            let albumId = stringValue(album["id"])
            let duration = doubleValue(item["duration"]) / 1000
            let interval = Self.formatTime(Int(duration))
            let imageText = stringValue(album["picUrl"])
            let types = qualityTypes(sizes: [("128k", 1), ("320k", 1), ("flac", 1)])
            return makeTrack(
                platform: .wy,
                songmid: songmid,
                name: name,
                singer: singers.joined(separator: "、"),
                albumName: albumName,
                albumId: albumId,
                interval: interval,
                imageURL: URL(string: imageText),
                types: types.types,
                details: types.details,
                extra: ["copyrightId": item["copyrightId"] ?? ""]
            )
        }
    }

    // MARK: - 咪咕

    private func searchMG(keyword: String, page: Int, limit: Int) async throws -> [MusicTrack] {
        var components = URLComponents(string: "https://app.c.nf.migu.cn/MIGUM2.0/v1.0/content/search_all.do")
        components?.queryItems = [
            URLQueryItem(name: "text", value: keyword),
            URLQueryItem(name: "pageNo", value: String(page)),
            URLQueryItem(name: "pageSize", value: String(limit)),
            URLQueryItem(name: "searchSwitch", value: "{\"song\":1}"),
        ]
        guard let url = components?.url else { throw AppError.message("咪咕搜索地址无效") }
        let data = try await request(url, headers: [
            "channel": "014000D",
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1",
        ])
        guard let root = try decodeJSON(data) as? [String: Any],
              let result = root["songResultData"] as? [String: Any],
              let list = result["result"] as? [[String: Any]] else {
            throw AppError.message("咪咕搜索返回格式不正确")
        }
        return list.compactMap { item -> MusicTrack? in
            let songmid = stringValue(item["id"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singers = (item["singers"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let album = (item["albums"] as? [[String: Any]])?.first ?? [:]
            let albumName = stringValue(album["name"])
            let albumId = stringValue(album["id"])
            let images = item["imgItems"] as? [[String: Any]] ?? []
            let imageText = images.last.flatMap { $0["img"] as? String } ?? ""
            let types = qualityTypes(sizes: [("128k", 1), ("320k", 1), ("flac", 1)])
            return makeTrack(
                platform: .mg,
                songmid: songmid,
                name: name,
                singer: singers.joined(separator: "、"),
                albumName: albumName,
                albumId: albumId,
                interval: "",
                imageURL: URL(string: imageText),
                types: types.types,
                details: types.details,
                extra: ["copyrightId": item["copyrightId"] ?? "", "songId": songmid]
            )
        }
    }

    func qualityTypes(sizes: [(String, Int)]) -> (types: [[String: Any]], details: [String: Any]) {
        var types: [[String: Any]] = []
        var details: [String: Any] = [:]
        for (type, size) in sizes where size > 0 {
            let sizeText = size > 0 ? String(format: "%.1fM", locale: Locale(identifier: "en_US_POSIX"), Double(size) / 1_048_576) : ""
            types.append(["type": type, "size": sizeText])
            details[type] = ["size": sizeText]
        }
        if types.isEmpty {
            types = [["type": "128k", "size": ""]]
            details["128k"] = ["size": ""]
        }
        return (types, details)
    }

    func makeTrack(
        platform: MusicPlatform,
        songmid: String,
        name: String,
        singer: String,
        albumName: String,
        albumId: String,
        interval: String,
        imageURL: URL?,
        types: [[String: Any]],
        details: [String: Any],
        extra: [String: Any]
    ) -> MusicTrack {
        var meta: [String: Any] = [
            "songId": songmid,
            "albumName": albumName,
            "albumId": albumId,
            "qualitys": types,
            "_qualitys": details,
        ]
        if let image = imageURL?.absoluteString, !image.isEmpty { meta["picUrl"] = image }
        for (key, value) in extra { meta[key] = value }
        var payload: [String: Any] = [
            "source": platform.rawValue,
            "songmid": songmid,
            "name": name,
            "singer": singer,
            "albumName": albumName,
            "albumId": albumId,
            "interval": interval,
            "img": imageURL?.absoluteString ?? "",
            "types": types,
            "_types": details,
            "typeUrl": [String: Any](),
            "meta": meta,
        ]
        for (key, value) in extra { payload[key] = value }
        return MusicTrack(
            platform: platform,
            songmid: songmid,
            name: name,
            singer: singer,
            albumName: albumName,
            albumId: albumId,
            interval: interval,
            imageURL: imageURL,
            payload: payload
        )
    }

    static func formatTime(_ seconds: Int) -> String {
        guard seconds > 0 else { return "00:00" }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let secs = seconds % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}


@MainActor
final class CoverService {
    static let shared = CoverService()

    private var cache: [String: URL] = [:]
    private var failed: Set<String> = []
    private let imageCache = NSCache<NSString, UIImage>()
    private let session: URLSession

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        session = URLSession(configuration: configuration)
    }

    func clearCache() {
        cache.removeAll()
        failed.removeAll()
        imageCache.removeAllObjects()
    }

    func image(for track: MusicTrack) async -> UIImage? {
        let key = track.id as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        if let local = track.localCoverURL, let image = UIImage(contentsOfFile: local.path) {
            imageCache.setObject(image, forKey: key)
            return image
        }
        let sourceURL: URL?
        if let imageURL = track.imageURL {
            sourceURL = imageURL
        } else {
            sourceURL = await coverURL(for: track)
        }
        guard let url = sourceURL else { return nil }
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let raw = UIImage(data: data) else { return nil }
        // 在后台把位图解码好，避免播放页首次绘制封面时在主线程解码
        let image = await raw.byPreparingForDisplay() ?? raw
        imageCache.setObject(image, forKey: key)
        return image
    }

    /// KW 搜索结果没有封面字段，需要通过 rid 换取图片地址；KG 已在结果里。
    func coverURL(for track: MusicTrack) async -> URL? {
        if track.platform != .kw {
            return track.imageURL
        }
        if let cached = cache[track.id] { return cached }
        if failed.contains(track.id) { return nil }
        var components = URLComponents(string: "http://artistpicserver.kuwo.cn/pic.web")
        components?.queryItems = [
            URLQueryItem(name: "corp", value: "kuwo"),
            URLQueryItem(name: "type", value: "rid_pic"),
            URLQueryItem(name: "pictype", value: "500"),
            URLQueryItem(name: "size", value: "500"),
            URLQueryItem(name: "rid", value: track.songmid),
        ]
        guard let url = components?.url else { return nil }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8) else {
                failed.insert(track.id)
                return nil
            }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("http"), let imageURL = URL(string: value) else {
                failed.insert(track.id)
                return nil
            }
            cache[track.id] = imageURL
            return imageURL
        } catch {
            failed.insert(track.id)
            return nil
        }
    }
}

// MARK: - Charts

struct ChartBoard: Identifiable, Hashable {
    let id: String
    let name: String
    let platform: MusicPlatform
    let bangid: String
}

final class ChartService {
    static let shared = ChartService()
    private let session: URLSession

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) lx-music-mobile/2.0.0",
            "Accept": "application/json, text/plain, */*",
        ]
        session = URLSession(configuration: configuration)
    }

    static let chartPlatforms: [MusicPlatform] = [.wy, .tx, .kw, .kg]

    func boards(for platform: MusicPlatform) -> [ChartBoard] {
        // 榜单 id 与名称均按各平台当前接口核对（2026-12 实测）：
        // 酷我 kbangserver / 酷狗 rank/list / QQ 音乐 fcg_myqq_toplist / 网易云 playlist
        switch platform {
        case .kw:
            return [
                ("kw__93", "飙升榜", "93"), ("kw__16", "热歌榜", "16"),
                ("kw__145", "畅销榜", "145"), ("kw__158", "短视频热歌榜", "158"),
                ("kw__187", "流行趋势榜", "187"), ("kw__26", "经典榜", "26"),
                ("kw__104", "先锋榜", "104"), ("kw__182", "粤语榜", "182"),
                ("kw__22", "欧美榜", "22"), ("kw__184", "韩语榜", "184"),
                ("kw__183", "日语榜", "183"),
            ].map { ChartBoard(id: $0.0, name: $0.1, platform: .kw, bangid: $0.2) }
        case .kg:
            return [
                ("kg__8888", "TOP500", "8888"), ("kg__6666", "飙升榜", "6666"),
                ("kg__74534", "新歌榜", "74534"), ("kg__82831", "网络热歌榜", "82831"),
                ("kg__31310", "欧美榜", "31310"), ("kg__33166", "欧美金曲榜", "33166"),
                ("kg__33165", "粤语金曲榜", "33165"), ("kg__31311", "韩国榜", "31311"),
                ("kg__31312", "日本榜", "31312"), ("kg__31308", "内地榜", "31308"),
                ("kg__59900", "纯音乐榜", "59900"), ("kg__33160", "电音榜", "33160"),
                ("kg__24971", "DJ热歌榜", "24971"), ("kg__59896", "摇滚榜", "59896"),
                ("kg__51341", "民谣榜", "51341"), ("kg__85897", "国潮音乐榜", "85897"),
            ].map { ChartBoard(id: $0.0, name: $0.1, platform: .kg, bangid: $0.2) }
        case .tx:
            return [
                ("tx__26", "热歌榜", "26"), ("tx__4", "流行指数", "4"),
                ("tx__27", "新歌榜", "27"), ("tx__62", "飙升榜", "62"),
                ("tx__3", "欧美榜", "3"), ("tx__5", "内地榜", "5"),
                ("tx__59", "香港地区榜", "59"), ("tx__61", "台湾地区榜", "61"),
                ("tx__16", "韩国榜", "16"), ("tx__17", "日本榜", "17"),
                ("tx__58", "说唱榜", "58"), ("tx__57", "电音榜", "57"),
                ("tx__60", "抖音热歌榜", "60"), ("tx__63", "DJ舞曲榜", "63"),
            ].map { ChartBoard(id: $0.0, name: $0.1, platform: .tx, bangid: $0.2) }
        case .wy:
            return [
                ("wy__3778678", "热歌榜", "3778678"),
                ("wy__3779629", "新歌榜", "3779629"),
                ("wy__2884035", "原创榜", "2884035"),
                ("wy__19723756", "飙升榜", "19723756"),
            ].map { ChartBoard(id: $0.0, name: $0.1, platform: .wy, bangid: $0.2) }
        default:
            return []
        }
    }

    func songs(for board: ChartBoard) async throws -> [MusicTrack] {
        switch board.platform {
        case .kw: return try await kwSongs(bangid: board.bangid)
        case .kg: return try await kgSongs(bangid: board.bangid)
        case .tx: return try await txSongs(topid: board.bangid)
        case .wy: return try await wySongs(playlistID: board.bangid)
        default: return []
        }
    }

    private func kwSongs(bangid: String) async throws -> [MusicTrack] {
        var components = URLComponents(string: "http://kbangserver.kuwo.cn/ksong.s")
        components?.queryItems = [
            URLQueryItem(name: "from", value: "pc"), URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "pn", value: "0"), URLQueryItem(name: "rn", value: "100"),
            URLQueryItem(name: "type", value: "bang"), URLQueryItem(name: "data", value: "content"),
            URLQueryItem(name: "id", value: bangid), URLQueryItem(name: "show_copyright_off", value: "0"),
            URLQueryItem(name: "pcmp4", value: "1"), URLQueryItem(name: "isbang", value: "1"),
        ]
        guard let url = components?.url else { throw AppError.message("榜单地址无效") }
        let data = try await request(url)
        guard let root = try decodeJSON(data) as? [String: Any],
              let list = root["musiclist"] as? [[String: Any]] else {
            throw AppError.message("排行榜返回格式不正确")
        }
        return list.compactMap { item -> MusicTrack? in
            let songmid = stringValue(item["id"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singer = stringValue(item["artist"]).replacingOccurrences(of: "&", with: "、")
            let quality = SearchService.parseKWQuality(stringValue(item["n_minfo"]))
            return SearchService.shared.makeTrack(
                platform: .kw, songmid: songmid, name: name, singer: singer,
                albumName: stringValue(item["album"]), albumId: stringValue(item["albumid"]),
                interval: SearchService.formatTime(intValue(item["duration"])),
                imageURL: URL(string: stringValue(item["pic"])),
                types: quality.types, details: quality.details, extra: [:]
            )
        }
    }

    private func kgSongs(bangid: String) async throws -> [MusicTrack] {
        var components = URLComponents(string: "http://mobilecdnbj.kugou.com/api/v3/rank/song")
        components?.queryItems = [
            URLQueryItem(name: "version", value: "9108"), URLQueryItem(name: "ranktype", value: "1"),
            URLQueryItem(name: "plat", value: "0"), URLQueryItem(name: "pagesize", value: "100"),
            URLQueryItem(name: "area_code", value: "1"), URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "rankid", value: bangid), URLQueryItem(name: "with_res_tag", value: "0"),
            URLQueryItem(name: "show_portrait_mv", value: "1"),
        ]
        guard let url = components?.url else { throw AppError.message("榜单地址无效") }
        let data = try await request(url)
        guard let root = try decodeJSON(data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let list = payload["info"] as? [[String: Any]] else {
            throw AppError.message("排行榜返回格式不正确")
        }
        return list.compactMap { item -> MusicTrack? in
            let songmid = stringValue(item["audio_id"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["songname"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singers = (item["authors"] as? [[String: Any]] ?? []).compactMap { $0["author_name"] as? String }
            let singer = singers.isEmpty ? stringValue(item["author_name"]) : singers.joined(separator: "、")
            let quality = SearchService.parseKGQuality(item)
            var imageText = stringValue(item["img"]).replacingOccurrences(of: "{size}", with: "500")
            if imageText.hasPrefix("http://") { imageText = "https://" + String(imageText.dropFirst(7)) }
            return SearchService.shared.makeTrack(
                platform: .kg, songmid: songmid, name: name, singer: singer,
                albumName: stringValue(item["remark"]), albumId: stringValue(item["album_id"]),
                interval: SearchService.formatTime(intValue(item["duration"])),
                imageURL: URL(string: imageText),
                types: quality.types, details: quality.details,
                extra: ["hash": stringValue(item["hash"]), "albumAudioId": stringValue(item["album_audio_id"])]
            )
        }
    }

    private func txSongs(topid: String) async throws -> [MusicTrack] {
        var components = URLComponents(string: "https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg")
        components?.queryItems = [
            URLQueryItem(name: "topid", value: topid), URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "page", value: "detail"), URLQueryItem(name: "tpl", value: "3"),
            URLQueryItem(name: "type", value: "top"), URLQueryItem(name: "song_begin", value: "0"),
            URLQueryItem(name: "song_num", value: "100"),
        ]
        guard let url = components?.url else { throw AppError.message("榜单地址无效") }
        let data = try await request(url, headers: ["Referer": "https://y.qq.com/"])
        guard let root = try decodeJSON(data) as? [String: Any],
              let list = root["songlist"] as? [[String: Any]] else {
            throw AppError.message("排行榜返回格式不正确")
        }
        return list.compactMap { entry -> MusicTrack? in
            guard let item = entry["data"] as? [String: Any] else { return nil }
            let songmid = stringValue(item["songmid"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["songname"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singers = (item["singer"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let albumId = stringValue(item["albummid"])
            let types = SearchService.shared.qualityTypes(sizes: [
                ("128k", intValue(item["size128"])), ("320k", intValue(item["size320"])),
                ("flac", intValue(item["sizeflac"])),
            ])
            return SearchService.shared.makeTrack(
                platform: .tx, songmid: songmid, name: name,
                singer: singers.joined(separator: "、"),
                albumName: stringValue(item["albumname"]), albumId: albumId,
                interval: SearchService.formatTime(intValue(item["interval"])),
                imageURL: albumId.isEmpty ? nil : URL(string: "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(albumId).jpg"),
                types: types.types, details: types.details,
                extra: ["songId": item["songid"] ?? songmid, "strMediaMid": songmid, "albumMid": albumId]
            )
        }
    }

    private func wySongs(playlistID: String) async throws -> [MusicTrack] {
        var components = URLComponents(string: "https://music.163.com/api/playlist/detail")
        components?.queryItems = [URLQueryItem(name: "id", value: playlistID)]
        guard let url = components?.url else { throw AppError.message("榜单地址无效") }
        let data = try await request(url, headers: ["Referer": "https://music.163.com/"])
        guard let root = try decodeJSON(data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let list = result["tracks"] as? [[String: Any]] else {
            throw AppError.message("排行榜返回格式不正确")
        }
        return list.compactMap { item -> MusicTrack? in
            let songmid = stringValue(item["id"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singers = (item["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let album = item["album"] as? [String: Any] ?? [:]
            let types = SearchService.shared.qualityTypes(sizes: [("128k", 0), ("320k", 0), ("flac", 0)])
            return SearchService.shared.makeTrack(
                platform: .wy, songmid: songmid, name: name,
                singer: singers.joined(separator: "、"),
                albumName: stringValue(album["name"]), albumId: stringValue(album["id"]),
                interval: SearchService.formatTime(intValue(item["duration"]) / 1000),
                imageURL: URL(string: stringValue(album["picUrl"])),
                types: types.types, details: types.details,
                extra: ["copyrightId": item["copyrightId"] ?? ""]
            )
        }
    }

    private func request(_ url: URL, headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw AppError.message("排行榜请求失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）")
        }
        return data
    }
}

// MARK: - Playlist / artist scoped search

extension SearchService {
    func searchPlaylists(platform: MusicPlatform, keyword: String, page: Int, limit: Int = 30) async throws -> [PlaylistResult] {
        switch platform {
        case .kw:
            var components = URLComponents(string: "http://search.kuwo.cn/r.s")
            components?.queryItems = [
                URLQueryItem(name: "client", value: "kt"), URLQueryItem(name: "all", value: keyword),
                URLQueryItem(name: "pn", value: String(max(0, page - 1))), URLQueryItem(name: "rn", value: String(limit)),
                URLQueryItem(name: "uid", value: "794762570"), URLQueryItem(name: "ver", value: "kwplayer_ar_9.2.2.1"),
                URLQueryItem(name: "vipver", value: "1"), URLQueryItem(name: "show_copyright_off", value: "1"),
                URLQueryItem(name: "newver", value: "1"), URLQueryItem(name: "ft", value: "playlist"),
                URLQueryItem(name: "cluster", value: "0"), URLQueryItem(name: "strategy", value: "2012"),
                URLQueryItem(name: "encoding", value: "utf8"), URLQueryItem(name: "rformat", value: "json"),
                URLQueryItem(name: "mobi", value: "1"),
            ]
            guard let url = components?.url else { throw AppError.message("酷我歌单搜索地址无效") }
            let data = try await request(url)
            guard let root = try decodeJSON(data) as? [String: Any],
                  let list = root["abslist"] as? [[String: Any]] else { throw AppError.message("酷我歌单搜索返回格式不正确") }
            return list.compactMap { item in
                let rawID = stringValue(item["DC_TARGETID"])
                let name = stringValue(item["name"])
                guard !rawID.isEmpty, !name.isEmpty else { return nil }
                let cover = stringValue(item["hts_pic"]).isEmpty ? stringValue(item["pic"]) : stringValue(item["hts_pic"])
                return PlaylistResult(
                    id: "kw_pl_\(rawID)", name: name, author: stringValue(item["nickname"]),
                    coverURL: URL(string: cover), trackCount: intValue(item["songnum"]),
                    platform: .kw, rawID: rawID
                )
            }
        case .kg:
            var components = URLComponents(string: "http://mobilecdnbj.kugou.com/api/v3/search/special")
            components?.queryItems = [
                URLQueryItem(name: "keyword", value: keyword), URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "pagesize", value: String(limit)), URLQueryItem(name: "showtype", value: "1"),
                URLQueryItem(name: "filter", value: "10"),
            ]
            guard let url = components?.url else { throw AppError.message("酷狗歌单搜索地址无效") }
            let data = try await request(url)
            guard let root = try decodeJSON(data) as? [String: Any],
                  let payload = root["data"] as? [String: Any],
                  let list = payload["info"] as? [[String: Any]] else { throw AppError.message("酷狗歌单搜索返回格式不正确") }
            return list.compactMap { item in
                let rawID = stringValue(item["specialid"])
                let name = stringValue(item["specialname"])
                guard !rawID.isEmpty, !name.isEmpty else { return nil }
                var cover = stringValue(item["imgurl"]).replacingOccurrences(of: "{size}", with: "500")
                if cover.hasPrefix("http://") { cover = "https://" + String(cover.dropFirst(7)) }
                return PlaylistResult(
                    id: "kg_pl_\(rawID)", name: name, author: stringValue(item["nickname"]),
                    coverURL: URL(string: cover), trackCount: intValue(item["songcount"]),
                    platform: .kg, rawID: rawID
                )
            }
        case .wy:
            var components = URLComponents(string: "https://music.163.com/api/search/get/web")
            components?.queryItems = [
                URLQueryItem(name: "s", value: keyword), URLQueryItem(name: "type", value: "1000"),
                URLQueryItem(name: "offset", value: String((page - 1) * limit)),
                URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "total", value: "true"),
            ]
            guard let url = components?.url else { throw AppError.message("网易云歌单搜索地址无效") }
            let data = try await request(url, headers: ["Referer": "https://music.163.com/"])
            guard let root = try decodeJSON(data) as? [String: Any],
                  let result = root["result"] as? [String: Any],
                  let list = result["playlists"] as? [[String: Any]] else { throw AppError.message("网易云歌单搜索返回格式不正确") }
            return list.compactMap { item in
                let rawID = stringValue(item["id"])
                let name = stringValue(item["name"])
                guard !rawID.isEmpty, !name.isEmpty else { return nil }
                let creator = item["creator"] as? [String: Any] ?? [:]
                return PlaylistResult(
                    id: "wy_pl_\(rawID)", name: name, author: stringValue(creator["nickname"]),
                    coverURL: URL(string: stringValue(item["coverImgUrl"])),
                    trackCount: intValue(item["trackCount"]), platform: .wy, rawID: rawID
                )
            }
        case .tx:
            var components = URLComponents(string: "http://c.y.qq.com/soso/fcgi-bin/client_music_search_songlist")
            components?.queryItems = [
                URLQueryItem(name: "page_no", value: String(page - 1)),
                URLQueryItem(name: "num_per_page", value: String(limit)),
                URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "query", value: keyword),
                URLQueryItem(name: "remoteplace", value: "txt.yqq.playlist"),
                URLQueryItem(name: "inCharset", value: "utf8"), URLQueryItem(name: "outCharset", value: "utf-8"),
            ]
            guard let url = components?.url else { throw AppError.message("QQ歌单搜索地址无效") }
            let data = try await request(url, headers: [
                "Referer": "http://y.qq.com/portal/search.html",
                "User-Agent": "Mozilla/5.0 (compatible; MSIE 9.0; Windows NT 6.1; WOW64; Trident/5.0)",
            ])
            guard let root = try decodeJSON(data) as? [String: Any],
                  let payload = root["data"] as? [String: Any],
                  let list = payload["list"] as? [[String: Any]] else { throw AppError.message("QQ歌单搜索返回格式不正确") }
            return list.compactMap { item in
                let rawID = stringValue(item["dissid"])
                let name = stringValue(item["dissname"])
                guard !rawID.isEmpty, !name.isEmpty else { return nil }
                let creator = item["creator"] as? [String: Any] ?? [:]
                return PlaylistResult(
                    id: "tx_pl_\(rawID)", name: name, author: stringValue(creator["name"]),
                    coverURL: URL(string: stringValue(item["imgurl"])),
                    trackCount: intValue(item["song_count"]), platform: .tx, rawID: rawID
                )
            }
        case .mg:
            throw AppError.message("咪咕暂不支持歌单搜索")
        }
    }

    func searchArtists(platform: MusicPlatform, keyword: String, page: Int, limit: Int = 30) async throws -> [ArtistResult] {
        switch platform {
        case .kw:
            var components = URLComponents(string: "http://search.kuwo.cn/r.s")
            components?.queryItems = [
                URLQueryItem(name: "client", value: "kt"), URLQueryItem(name: "all", value: keyword),
                URLQueryItem(name: "pn", value: String(max(0, page - 1))), URLQueryItem(name: "rn", value: String(limit)),
                URLQueryItem(name: "uid", value: "794762570"), URLQueryItem(name: "ver", value: "kwplayer_ar_9.2.2.1"),
                URLQueryItem(name: "vipver", value: "1"), URLQueryItem(name: "show_copyright_off", value: "1"),
                URLQueryItem(name: "newver", value: "1"), URLQueryItem(name: "ft", value: "artist"),
                URLQueryItem(name: "cluster", value: "0"), URLQueryItem(name: "strategy", value: "2012"),
                URLQueryItem(name: "encoding", value: "utf8"), URLQueryItem(name: "rformat", value: "json"),
                URLQueryItem(name: "mobi", value: "1"),
            ]
            guard let url = components?.url else { throw AppError.message("酷我歌手搜索地址无效") }
            let data = try await request(url)
            guard let root = try decodeJSON(data) as? [String: Any],
                  let list = root["abslist"] as? [[String: Any]] else { throw AppError.message("酷我歌手搜索返回格式不正确") }
            let base = stringValue(root["BASEPICPATH"])
            return list.compactMap { item in
                let rawID = stringValue(item["ARTISTID"])
                let name = stringValue(item["ARTIST"])
                guard !rawID.isEmpty, !name.isEmpty else { return nil }
                var pic = stringValue(item["hts_PICPATH"])
                if pic.isEmpty { pic = base + stringValue(item["PICPATH"]) }
                return ArtistResult(
                    id: "kw_ar_\(rawID)", name: name, imageURL: URL(string: pic),
                    songCount: intValue(item["SONGNUM"]), platform: .kw, rawID: rawID
                )
            }
        case .kg:
            var components = URLComponents(string: "http://mobilecdnbj.kugou.com/api/v3/search/singer")
            components?.queryItems = [
                URLQueryItem(name: "keyword", value: keyword), URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "pagesize", value: String(limit)),
            ]
            guard let url = components?.url else { throw AppError.message("酷狗歌手搜索地址无效") }
            let data = try await request(url)
            guard let root = try decodeJSON(data) as? [String: Any],
                  let list = root["data"] as? [[String: Any]] else { throw AppError.message("酷狗歌手搜索返回格式不正确") }
            return list.compactMap { item in
                let rawID = stringValue(item["singerid"])
                let name = stringValue(item["singername"])
                guard !rawID.isEmpty, !name.isEmpty else { return nil }
                return ArtistResult(id: "kg_ar_\(rawID)", name: name, imageURL: nil,
                                    songCount: 0, platform: .kg, rawID: rawID)
            }
        case .wy:
            var components = URLComponents(string: "https://music.163.com/api/search/get/web")
            components?.queryItems = [
                URLQueryItem(name: "s", value: keyword), URLQueryItem(name: "type", value: "100"),
                URLQueryItem(name: "offset", value: String((page - 1) * limit)),
                URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "total", value: "true"),
            ]
            guard let url = components?.url else { throw AppError.message("网易云歌手搜索地址无效") }
            let data = try await request(url, headers: ["Referer": "https://music.163.com/"])
            guard let root = try decodeJSON(data) as? [String: Any],
                  let result = root["result"] as? [String: Any],
                  let list = result["artists"] as? [[String: Any]] else { throw AppError.message("网易云歌手搜索返回格式不正确") }
            return list.compactMap { item in
                let rawID = stringValue(item["id"])
                let name = stringValue(item["name"])
                guard !rawID.isEmpty, !name.isEmpty else { return nil }
                return ArtistResult(
                    id: "wy_ar_\(rawID)", name: name, imageURL: URL(string: stringValue(item["picUrl"])),
                    songCount: intValue(item["musicSize"]), platform: .wy, rawID: rawID
                )
            }
        case .tx, .mg:
            throw AppError.message("\(platform.title) 暂不支持歌手搜索")
        }
    }

    // MARK: - 歌手热门歌曲（搜索词正好是歌手名时返回该歌手的热门歌曲）

    /// 单源：搜索词完全匹配某位歌手名时返回该歌手的热门歌曲；不是歌手名返回 nil
    func artistHotSongs(platform: MusicPlatform, keyword: String, limit: Int = 30) async -> [MusicTrack]? {
        let key = Self.normalizeForMatch(keyword)
        guard !key.isEmpty else { return nil }
        guard let artists = try? await searchArtists(platform: platform, keyword: keyword, page: 1, limit: 5) else { return nil }
        guard let artist = artists.first(where: { Self.normalizeForMatch($0.name) == key }) else { return nil }
        return await artistHotSongs(artist: artist, limit: limit)
    }

    /// 聚合：在所有支持歌手搜索的平台中找完全匹配的歌手，取优先级最高平台的热门歌曲
    func artistHotSongsAll(keyword: String, limit: Int = 30) async -> [MusicTrack]? {
        let key = Self.normalizeForMatch(keyword)
        guard !key.isEmpty else { return nil }
        let artists = await searchArtistsAll(keyword: keyword, page: 1, limit: 5, displayLimit: 10)
        guard let artist = artists.first(where: { Self.normalizeForMatch($0.name) == key }) else { return nil }
        return await artistHotSongs(artist: artist, limit: limit)
    }

    private func artistHotSongs(artist: ArtistResult, limit: Int) async -> [MusicTrack]? {
        let songs: [MusicTrack]
        switch artist.platform {
        case .wy:
            songs = (try? await wyArtistHotSongs(artistID: artist.rawID, limit: limit)) ?? []
        case .kw:
            songs = (try? await kwArtistHotSongs(artistID: artist.rawID, limit: limit)) ?? []
        case .kg:
            songs = (try? await kgArtistHotSongs(artistID: artist.rawID, limit: limit)) ?? []
        case .tx, .mg:
            // 没有公开的歌手热歌接口：退回按歌手名搜歌
            songs = (try? await search(platform: artist.platform, keyword: artist.name, page: 1, limit: limit)) ?? []
        }
        return songs.isEmpty ? nil : songs
    }

    /// 网易云歌手热门歌曲
    private func wyArtistHotSongs(artistID: String, limit: Int) async throws -> [MusicTrack] {
        var components = URLComponents(string: "https://music.163.com/api/artist/top/song")
        components?.queryItems = [
            URLQueryItem(name: "id", value: artistID),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let url = components?.url else { throw AppError.message("网易云歌手歌曲地址无效") }
        let data = try await request(url, headers: [
            "Referer": "https://music.163.com/",
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1",
        ])
        guard let root = try decodeJSON(data) as? [String: Any],
              let list = root["songs"] as? [[String: Any]] else {
            throw AppError.message("网易云歌手歌曲返回格式不正确")
        }
        return Array(list.prefix(limit)).compactMap { item -> MusicTrack? in
            let songmid = stringValue(item["id"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singers = (item["ar"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let album = item["al"] as? [String: Any] ?? [:]
            let albumName = stringValue(album["name"])
            let albumId = stringValue(album["id"])
            let duration = doubleValue(item["dt"]) / 1000
            let interval = Self.formatTime(Int(duration))
            let imageText = stringValue(album["picUrl"])
            let types = qualityTypes(sizes: [
                ("128k", item["l"] == nil ? 0 : 1),
                ("320k", item["h"] == nil ? 0 : 1),
                ("flac", item["sq"] == nil ? 0 : 1),
            ])
            return makeTrack(
                platform: .wy,
                songmid: songmid,
                name: name,
                singer: singers.joined(separator: "、"),
                albumName: albumName,
                albumId: albumId,
                interval: interval,
                imageURL: URL(string: imageText),
                types: types.types,
                details: types.details,
                extra: ["copyrightId": ""]
            )
        }
    }

    /// 酷我歌手热门歌曲
    private func kwArtistHotSongs(artistID: String, limit: Int) async throws -> [MusicTrack] {
        var components = URLComponents(string: "http://wapi.kuwo.cn/api/www/artist/artistMusic")
        components?.queryItems = [
            URLQueryItem(name: "artistid", value: artistID),
            URLQueryItem(name: "pn", value: "1"),
            URLQueryItem(name: "rn", value: String(limit)),
            URLQueryItem(name: "httpsStatus", value: "1"),
        ]
        guard let url = components?.url else { throw AppError.message("酷我歌手歌曲地址无效") }
        let data = try await request(url, headers: [
            "Referer": "http://www.kuwo.cn/",
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15",
            "Cookie": "kw_token=SONORA",
            "csrf": "SONORA",
        ])
        guard let root = try decodeJSON(data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let list = payload["list"] as? [[String: Any]] else {
            throw AppError.message("酷我歌手歌曲返回格式不正确")
        }
        return list.compactMap { item -> MusicTrack? in
            let rawID = stringValue(item["musicrid"])
            let songmid = rawID.replacingOccurrences(of: "MUSIC_", with: "")
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singer = stringValue(item["artist"]).replacingOccurrences(of: "&", with: "、")
            let albumName = stringValue(item["album"])
            let albumId = stringValue(item["albumid"])
            let seconds = Int(doubleValue(item["duration"]))
            let interval = Self.formatTime(seconds)
            let hasLossless = (item["hasLossless"] as? Bool) ?? (intValue(item["hasLossless"]) == 1)
            let types = qualityTypes(sizes: [
                ("128k", 1),
                ("320k", 1),
                ("flac", hasLossless ? 1 : 0),
            ])
            var imageText = stringValue(item["pic"])
            if imageText.hasPrefix("http://") { imageText = "https://" + String(imageText.dropFirst(7)) }
            return makeTrack(
                platform: .kw,
                songmid: songmid,
                name: name,
                singer: singer,
                albumName: albumName,
                albumId: albumId,
                interval: interval,
                imageURL: URL(string: imageText),
                types: types.types,
                details: types.details,
                extra: ["copyrightId": ""]
            )
        }
    }

    /// 酷狗歌手热门歌曲
    private func kgArtistHotSongs(artistID: String, limit: Int) async throws -> [MusicTrack] {
        var components = URLComponents(string: "http://mobilecdn.kugou.com/api/v3/singer/song")
        components?.queryItems = [
            URLQueryItem(name: "singerid", value: artistID),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pagesize", value: String(limit)),
            URLQueryItem(name: "version", value: "9108"),
        ]
        guard let url = components?.url else { throw AppError.message("酷狗歌手歌曲地址无效") }
        let data = try await request(url, headers: ["User-Agent": "Mozilla/5.0"])
        guard let root = try decodeJSON(data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let list = payload["info"] as? [[String: Any]] else {
            throw AppError.message("酷狗歌手歌曲返回格式不正确")
        }
        // 酷狗歌手歌曲接口不带封面：按专辑 id 并发取专辑封面
        var covers: [String: URL] = [:]
        let albumIDs = Set(list.map { stringValue($0["album_id"]) }.filter { !$0.isEmpty })
        await withTaskGroup(of: (String, URL?).self) { group in
            for albumID in albumIDs {
                group.addTask { [self] in
                    (albumID, await kgAlbumCover(albumID: albumID))
                }
            }
            for await (albumID, url) in group {
                if let url { covers[albumID] = url }
            }
        }
        return list.compactMap { item -> MusicTrack? in
            let parts = Self.splitKGFileName(stringValue(item["filename"]))
            let name = parts.name
            guard !name.isEmpty else { return nil }
            let songmid = stringValue(item["audio_id"])
            guard !songmid.isEmpty else { return nil }
            let singer = parts.singer.isEmpty ? stringValue(item["singername"]) : parts.singer
            let albumName = stringValue(item["album_name"])
            let albumId = stringValue(item["album_id"])
            let seconds = intValue(item["duration"])
            let interval = Self.formatTime(seconds)
            let hash = stringValue(item["hash"]).uppercased()
            let quality = Self.parseKGQuality([
                "FileHash": hash,
                "FileSize": item["filesize"] ?? 0,
                "HQFileHash": item["320hash"] ?? "",
                "HQFileSize": item["320filesize"] ?? 0,
                "SQFileHash": item["sqhash"] ?? "",
                "SQFileSize": item["sqfilesize"] ?? 0,
            ])
            return makeTrack(
                platform: .kg,
                songmid: songmid,
                name: name,
                singer: singer,
                albumName: albumName,
                albumId: albumId,
                interval: interval,
                imageURL: covers[albumId],
                types: quality.types,
                details: quality.details,
                extra: [
                    "hash": hash,
                    "albumAudioId": stringValue(item["album_audio_id"]),
                ]
            )
        }
    }

    /// 酷狗专辑封面
    private func kgAlbumCover(albumID: String) async -> URL? {
        var components = URLComponents(string: "http://mobilecdn.kugou.com/api/v3/album/info")
        components?.queryItems = [
            URLQueryItem(name: "albumid", value: albumID),
            URLQueryItem(name: "version", value: "9108"),
        ]
        guard let url = components?.url,
              let data = try? await request(url, headers: ["User-Agent": "Mozilla/5.0"]),
              let root = try? decodeJSON(data) as? [String: Any],
              let payload = root["data"] as? [String: Any] else { return nil }
        var imageText = stringValue(payload["imgurl"]).replacingOccurrences(of: "{size}", with: "240")
        guard !imageText.isEmpty else { return nil }
        if imageText.hasPrefix("http://") { imageText = "https://" + String(imageText.dropFirst(7)) }
        return URL(string: imageText)
    }

    /// 酷狗新版接口只给 filename（"歌手 - 歌名"），这里拆开
    static func splitKGFileName(_ text: String) -> (singer: String, name: String) {
        guard let range = text.range(of: " - ") else {
            return ("", text.trimmingCharacters(in: .whitespaces))
        }
        let singer = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let name = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        return (singer, name)
    }

    /// 整包返回的平台（网易云 / QQ）在本地切页
    static func pageSlice<T>(_ items: [T], page: Int, limit: Int) -> [T] {
        let start = max(page - 1, 0) * limit
        guard start < items.count else { return [] }
        return Array(items[start..<min(start + limit, items.count)])
    }

    /// 分页取歌单歌曲：page 从 1 开始
    func playlistSongs(_ playlist: PlaylistResult, page: Int = 1, limit: Int = 100) async throws -> [MusicTrack] {
        switch playlist.platform {
        case .kw:
            var components = URLComponents(string: "http://nplserver.kuwo.cn/pl.svc")
            components?.queryItems = [
                URLQueryItem(name: "op", value: "getlistinfo"), URLQueryItem(name: "pid", value: playlist.rawID),
                URLQueryItem(name: "pn", value: String(max(page - 1, 0))),
                URLQueryItem(name: "rn", value: String(limit)),
                URLQueryItem(name: "encode", value: "utf8"), URLQueryItem(name: "keyset", value: "pl2012"),
                URLQueryItem(name: "identity", value: "kuwo"), URLQueryItem(name: "pcmp4", value: "1"),
                URLQueryItem(name: "vipver", value: "MUSIC_9.0.5.0_W1"), URLQueryItem(name: "newver", value: "1"),
            ]
            guard let url = components?.url else { throw AppError.message("歌单地址无效") }
            let data = try await request(url)
            guard let root = try decodeJSON(data) as? [String: Any],
                  let list = root["musiclist"] as? [[String: Any]] else { throw AppError.message("歌单返回格式不正确") }
            return list.compactMap { item in
                let songmid = stringValue(item["id"])
                let name = stringValue(item["name"])
                guard !songmid.isEmpty, !name.isEmpty else { return nil }
                let quality = Self.parseKWQuality(stringValue(item["n_minfo"]))
                return makeTrack(
                    platform: .kw, songmid: songmid, name: name,
                    singer: stringValue(item["artist"]).replacingOccurrences(of: "&", with: "、"),
                    albumName: stringValue(item["album"]), albumId: stringValue(item["albumid"]),
                    interval: Self.formatTime(intValue(item["duration"])),
                    imageURL: URL(string: stringValue(item["pic"])),
                    types: quality.types, details: quality.details, extra: [:]
                )
            }
        case .kg:
            var components = URLComponents(string: "http://mobilecdnbj.kugou.com/api/v3/special/song")
            components?.queryItems = [
                URLQueryItem(name: "specialid", value: playlist.rawID),
                URLQueryItem(name: "page", value: String(max(page, 1))),
                URLQueryItem(name: "pagesize", value: String(limit)), URLQueryItem(name: "version", value: "9108"),
                URLQueryItem(name: "plat", value: "0"), URLQueryItem(name: "area_code", value: "1"),
                URLQueryItem(name: "with_res_tag", value: "0"),
            ]
            guard let url = components?.url else { throw AppError.message("歌单地址无效") }
            let data = try await request(url)
            guard let root = try decodeJSON(data) as? [String: Any],
                  let payload = root["data"] as? [String: Any],
                  let list = payload["info"] as? [[String: Any]] else { throw AppError.message("歌单返回格式不正确") }
            return list.compactMap { item in
                let songmid = stringValue(item["audio_id"])
                // 新版接口不再返回 songname / authors，只能从 filename（"歌手 - 歌名"）里拆
                let fileName = stringValue(item["filename"])
                let parsed = Self.splitKGFileName(fileName)
                let name = stringValue(item["songname"]).isEmpty ? parsed.name : stringValue(item["songname"])
                guard !songmid.isEmpty, !name.isEmpty else { return nil }
                let singers = (item["authors"] as? [[String: Any]] ?? []).compactMap { $0["author_name"] as? String }
                var singer = singers.isEmpty ? stringValue(item["author_name"]) : singers.joined(separator: "、")
                if singer.isEmpty { singer = parsed.singer }
                let quality = Self.parseKGQuality(item)
                var imageText = stringValue(item["img"]).replacingOccurrences(of: "{size}", with: "500")
                if imageText.hasPrefix("http://") { imageText = "https://" + String(imageText.dropFirst(7)) }
                return makeTrack(
                    platform: .kg, songmid: songmid, name: name, singer: singer,
                    albumName: stringValue(item["album_name"]), albumId: stringValue(item["album_id"]),
                    interval: Self.formatTime(intValue(item["duration"])),
                    imageURL: URL(string: imageText), types: quality.types, details: quality.details,
                    extra: ["hash": stringValue(item["hash"]), "albumAudioId": stringValue(item["album_audio_id"])]
                )
            }
        case .wy:
            var components = URLComponents(string: "https://music.163.com/api/playlist/detail")
            components?.queryItems = [URLQueryItem(name: "id", value: playlist.rawID)]
            guard let url = components?.url else { throw AppError.message("歌单地址无效") }
            let data = try await request(url, headers: ["Referer": "https://music.163.com/"])
            guard let root = try decodeJSON(data) as? [String: Any],
                  let result = root["result"] as? [String: Any],
                  let list = result["tracks"] as? [[String: Any]] else { throw AppError.message("歌单返回格式不正确") }
            return Self.pageSlice(list, page: page, limit: limit).compactMap { item in
                let songmid = stringValue(item["id"])
                let name = stringValue(item["name"])
                guard !songmid.isEmpty, !name.isEmpty else { return nil }
                let singers = (item["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                let album = item["album"] as? [String: Any] ?? [:]
                let types = qualityTypes(sizes: [("128k", 0), ("320k", 0), ("flac", 0)])
                return makeTrack(
                    platform: .wy, songmid: songmid, name: name,
                    singer: singers.joined(separator: "、"),
                    albumName: stringValue(album["name"]), albumId: stringValue(album["id"]),
                    interval: Self.formatTime(intValue(item["duration"]) / 1000),
                    imageURL: URL(string: stringValue(album["picUrl"])),
                    types: types.types, details: types.details,
                    extra: ["copyrightId": item["copyrightId"] ?? ""]
                )
            }
        case .tx:
            var components = URLComponents(string: "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg")
            components?.queryItems = [
                URLQueryItem(name: "type", value: "1"), URLQueryItem(name: "json", value: "1"),
                URLQueryItem(name: "utf8", value: "1"), URLQueryItem(name: "onlysong", value: "0"),
                URLQueryItem(name: "new_format", value: "1"), URLQueryItem(name: "disstid", value: playlist.rawID),
                URLQueryItem(name: "loginUin", value: "0"), URLQueryItem(name: "hostUin", value: "0"),
                URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "inCharset", value: "utf8"),
                URLQueryItem(name: "outCharset", value: "utf-8"), URLQueryItem(name: "notice", value: "0"),
                URLQueryItem(name: "platform", value: "yqq.json"), URLQueryItem(name: "needNewCode", value: "0"),
            ]
            guard let url = components?.url else { throw AppError.message("歌单地址无效") }
            let data = try await request(url, headers: ["Referer": "https://y.qq.com/"])
            guard let root = try decodeJSON(data) as? [String: Any],
                  let cdlist = root["cdlist"] as? [[String: Any]],
                  let list = cdlist.first?["songlist"] as? [[String: Any]] else { throw AppError.message("歌单返回格式不正确") }
            return Self.pageSlice(list, page: page, limit: limit).compactMap { item in
                let songmid = stringValue(item["songmid"])
                let name = stringValue(item["songname"])
                guard !songmid.isEmpty, !name.isEmpty else { return nil }
                let singers = (item["singer"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                let albumId = stringValue(item["albummid"])
                let types = qualityTypes(sizes: [
                    ("128k", intValue(item["size128"])), ("320k", intValue(item["size320"])),
                    ("flac", intValue(item["sizeflac"])),
                ])
                return makeTrack(
                    platform: .tx, songmid: songmid, name: name,
                    singer: singers.joined(separator: "、"),
                    albumName: stringValue(item["albumname"]), albumId: albumId,
                    interval: Self.formatTime(intValue(item["interval"])),
                    imageURL: albumId.isEmpty ? nil : URL(string: "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(albumId).jpg"),
                    types: types.types, details: types.details,
                    extra: ["songId": item["songid"] ?? songmid, "strMediaMid": songmid, "albumMid": albumId]
                )
            }
        case .mg:
            throw AppError.message("咪咕暂不支持歌单详情")
        }
    }
}

// MARK: - 聚合搜索（全平台一次搜索）

extension SearchService {
    /// 平台排序权重：相同音质时网易云、QQ 优先
    static func platformPriority(_ platform: MusicPlatform) -> Int {
        switch platform {
        case .wy: return 0
        case .tx: return 1
        case .kg: return 2
        case .kw: return 3
        case .mg: return 4
        }
    }

    /// 一次搜索全部平台，按“音质 > 平台优先级 > 相关性”排序并去重。
    func searchAll(keyword: String, page: Int, limit: Int = 10, displayLimit: Int = 10) async -> [MusicTrack] {
        let platforms = MusicPlatform.searchable
        var merged: [MusicTrack] = []

        await withTaskGroup(of: [MusicTrack].self) { group in
            for platform in platforms {
                group.addTask { [self] in
                    (try? await search(platform: platform, keyword: keyword, page: page, limit: limit)) ?? []
                }
            }
            for await tracks in group {
                merged.append(contentsOf: tracks)
            }
        }

        let scored = merged.compactMap { track -> (MusicTrack, Int, Int)? in
            let relevance = Self.relevance(track: track, keyword: keyword)
            guard relevance > 0 else { return nil }
            let quality = track.qualityOptions.map(\.rank).max() ?? 0
            return (track, quality, relevance)
        }

        // 同一首歌只保留一个版本：优先网易云 / QQ 音乐，其次音质更高者
        var best: [String: (track: MusicTrack, quality: Int, relevance: Int)] = [:]
        for item in scored {
            let key = Self.dedupeKey(item.0)
            if let existing = best[key] {
                let newPriority = Self.platformPriority(item.0.platform)
                let oldPriority = Self.platformPriority(existing.track.platform)
                if newPriority < oldPriority || (newPriority == oldPriority && item.1 > existing.quality) {
                    best[key] = (item.0, item.1, item.2)
                }
            } else {
                best[key] = (item.0, item.1, item.2)
            }
        }

        let result = best.values.sorted { lhs, rhs in
            // 展示顺序：音质优先，其次相关性
            if lhs.quality != rhs.quality { return lhs.quality > rhs.quality }
            if lhs.relevance != rhs.relevance { return lhs.relevance > rhs.relevance }
            return lhs.track.name < rhs.track.name
        }.map(\.track)

        let page1 = Array(result.prefix(displayLimit))
        DebugLog.write("[SEARCH] all platforms merged=\(merged.count) kept=\(result.count) page=\(page1.count) platforms=\(page1.map(\.platform.rawValue).joined(separator: ","))")
        return page1
    }

    /// 一次搜索全部平台的歌单
    func searchPlaylistsAll(keyword: String, page: Int, limit: Int = 10, displayLimit: Int = 10) async -> [PlaylistResult] {
        let platforms: [MusicPlatform] = [.wy, .tx, .kg, .kw]
        var merged: [PlaylistResult] = []
        await withTaskGroup(of: [PlaylistResult].self) { group in
            for platform in platforms {
                group.addTask { [self] in
                    (try? await searchPlaylists(platform: platform, keyword: keyword, page: page, limit: limit)) ?? []
                }
            }
            for await items in group { merged.append(contentsOf: items) }
        }
        let normalized = Self.normalizeForMatch(keyword)
        var seen = Set<String>()
        return merged
            .filter { $0.name.isEmpty == false }
            .sorted { lhs, rhs in
                let lp = Self.platformPriority(lhs.platform)
                let rp = Self.platformPriority(rhs.platform)
                let lMatch = Self.normalizeForMatch(lhs.name).contains(normalized) ? 1 : 0
                let rMatch = Self.normalizeForMatch(rhs.name).contains(normalized) ? 1 : 0
                if lMatch != rMatch { return lMatch > rMatch }
                if lp != rp { return lp < rp }
                return lhs.trackCount > rhs.trackCount
            }
            .filter { item in
                let key = Self.normalizeForMatch(item.name)
                if seen.contains(key) { return false }
                seen.insert(key)
                return true
            }
    }

    /// 一次搜索全部平台的歌手
    func searchArtistsAll(keyword: String, page: Int, limit: Int = 10, displayLimit: Int = 10) async -> [ArtistResult] {
        let platforms: [MusicPlatform] = [.wy, .kg, .kw]
        var merged: [ArtistResult] = []
        await withTaskGroup(of: [ArtistResult].self) { group in
            for platform in platforms {
                group.addTask { [self] in
                    (try? await searchArtists(platform: platform, keyword: keyword, page: page, limit: limit)) ?? []
                }
            }
            for await items in group { merged.append(contentsOf: items) }
        }
        let normalized = Self.normalizeForMatch(keyword)
        var seen = Set<String>()
        return merged
            .sorted { lhs, rhs in
                let lName = Self.normalizeForMatch(lhs.name)
                let rName = Self.normalizeForMatch(rhs.name)
                let lScore = Self.nameRelevance(lName, keyword: normalized)
                let rScore = Self.nameRelevance(rName, keyword: normalized)
                if lScore != rScore { return lScore > rScore }
                let lp = Self.platformPriority(lhs.platform)
                let rp = Self.platformPriority(rhs.platform)
                if lp != rp { return lp < rp }
                return lhs.songCount > rhs.songCount
            }
            .filter { item in
                let key = Self.normalizeForMatch(item.name)
                if seen.contains(key) { return false }
                seen.insert(key)
                return true
            }
            .prefix(displayLimit)
            .map { $0 }
    }

    /// 名称相关性：完全一致 > 前缀 > 包含 > 其它
    private static func nameRelevance(_ name: String, keyword: String) -> Int {
        if name == keyword { return 3 }
        if name.hasPrefix(keyword) { return 2 }
        if name.contains(keyword) { return 1 }
        return 0
    }

    static func normalizeForMatch(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics
        return String(text.lowercased().unicodeScalars.filter { allowed.contains($0) })
    }

    /// 关键词按空格拆词，每个词都必须命中歌名/歌手/专辑之一
    private static func relevance(track: MusicTrack, keyword: String) -> Int {
        let tokens = keyword.split(whereSeparator: { $0 == " " || $0 == "\u{3000}" })
            .map { normalizeForMatch(String($0)) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return 1 }

        let name = normalizeForMatch(track.name)
        let singer = normalizeForMatch(track.singer)
        let album = normalizeForMatch(track.albumName)

        var nameHits = 0
        var singerHits = 0
        for token in tokens {
            if name.contains(token) { nameHits += 1 }
            else if singer.contains(token) { singerHits += 1 }
            else if album.contains(token) { /* 专辑命中不加分，但不算失配 */ }
            else { return 0 }
        }
        // 歌手命中权重更高：避免“歌名里堆关键词”的翻唱/伴奏排在原曲前面
        var score = nameHits * 40 + singerHits * 60
        if tokens.contains(name) { score += 100 }
        return score
    }

    private static func dedupeKey(_ track: MusicTrack) -> String {
        let name = normalizeForMatch(track.name)
        let singer = normalizeForMatch(track.singer)
        return "\(name)|\(singer)"
    }
}

// MARK: - Search suggestions

extension SearchService {
    /// 输入预测：指定平台优先走平台补全接口，失败时退回该平台搜索结果；
    /// platform == nil 表示聚合搜索，合并 QQ 音乐 / 网易云的补全结果。
    func suggestions(platform: MusicPlatform?, keyword: String, limit: Int = 10) async -> [SearchSuggestion] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if let platform {
            let remote: [SearchSuggestion]
            switch platform {
            case .tx:
                remote = await txSuggestions(keyword: trimmed, limit: limit)
            case .wy:
                remote = await wySuggestions(keyword: trimmed, limit: limit)
            case .kw, .kg, .mg:
                remote = []
            }
            if !remote.isEmpty { return dedupeSuggestions(remote, limit: limit) }
            return await fallbackSuggestions(platform: platform, keyword: trimmed, limit: limit)
        }

        async let txTask = txSuggestions(keyword: trimmed, limit: limit)
        async let wyTask = wySuggestions(keyword: trimmed, limit: limit)
        let (txItems, wyItems) = await (txTask, wyTask)
        var merged = txItems + wyItems
        if merged.isEmpty {
            async let kwTask = fallbackSuggestions(platform: .kw, keyword: trimmed, limit: limit)
            async let kgTask = fallbackSuggestions(platform: .kg, keyword: trimmed, limit: limit)
            let (kwItems, kgItems) = await (kwTask, kgTask)
            merged = kwItems + kgItems
        }
        return dedupeSuggestions(merged, limit: limit)
    }

    private func txSuggestions(keyword: String, limit: Int) async -> [SearchSuggestion] {
        var components = URLComponents(string: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg")
        components?.queryItems = [
            URLQueryItem(name: "key", value: keyword),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "uin", value: "0"),
            URLQueryItem(name: "g_tk", value: "5381"),
            URLQueryItem(name: "hostUin", value: "0"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
        ]
        guard let url = components?.url else { return [] }
        do {
            let data = try await request(url, headers: ["Referer": "https://y.qq.com/"])
            guard let root = try decodeJSON(data) as? [String: Any],
                  let payload = root["data"] as? [String: Any] else { return [] }
            var result: [SearchSuggestion] = []

            let singers = (payload["singer"] as? [String: Any])?["itemlist"] as? [[String: Any]] ?? []
            for item in singers {
                let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                result.append(SearchSuggestion(text: name, query: name, kind: .artist))
            }

            let songs = (payload["song"] as? [String: Any])?["itemlist"] as? [[String: Any]] ?? []
            for item in songs {
                let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let singer = stringValue(item["singer"]).trimmingCharacters(in: .whitespacesAndNewlines)
                let text = singer.isEmpty ? name : "\(singer) \(name)"
                let query = singer.isEmpty ? name : "\(name) \(singer)"
                result.append(SearchSuggestion(text: text, query: query, kind: .song))
            }
            return addingArtistAll(result, limit: limit)
        } catch {
            return []
        }
    }

    private func wySuggestions(keyword: String, limit: Int) async -> [SearchSuggestion] {
        guard let url = URL(string: "https://music.163.com/api/search/suggest/web") else { return [] }
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "s", value: keyword),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let body = components.percentEncodedQuery?.data(using: .utf8) else { return [] }
        do {
            let data = try await request(
                url,
                headers: [
                    "Referer": "https://music.163.com/",
                    "Content-Type": "application/x-www-form-urlencoded",
                ],
                method: "POST",
                body: body
            )
            guard let root = try decodeJSON(data) as? [String: Any],
                  let result = root["result"] as? [String: Any] else { return [] }
            var suggestions: [SearchSuggestion] = []

            let artists = result["artists"] as? [[String: Any]] ?? []
            for item in artists {
                let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                suggestions.append(SearchSuggestion(text: name, query: name, kind: .artist))
            }

            let songs = result["songs"] as? [[String: Any]] ?? []
            for item in songs {
                let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let singerNames = (item["artists"] as? [[String: Any]] ?? [])
                    .compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let singer = singerNames.joined(separator: "、")
                let text = singer.isEmpty ? name : "\(singer) \(name)"
                let query = singer.isEmpty ? name : "\(name) \(singer)"
                suggestions.append(SearchSuggestion(text: text, query: query, kind: .song))
            }
            return addingArtistAll(suggestions, limit: limit)
        } catch {
            return []
        }
    }

    private func fallbackSuggestions(platform: MusicPlatform, keyword: String, limit: Int) async -> [SearchSuggestion] {
        async let artistsTask = try? await searchArtists(platform: platform, keyword: keyword, page: 1, limit: 5)
        async let songsTask = try? await search(platform: platform, keyword: keyword, page: 1, limit: 6)
        let (artists, songs) = await (artistsTask ?? [], songsTask ?? [])
        var result: [SearchSuggestion] = []

        for artist in artists {
            let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            result.append(SearchSuggestion(text: name, query: name, kind: .artist))
        }
        for track in songs {
            let name = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let singer = track.singer.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = singer.isEmpty ? name : "\(singer) \(name)"
            let query = singer.isEmpty ? name : "\(name) \(singer)"
            result.append(SearchSuggestion(text: text, query: query, kind: .song))
        }
        return addingArtistAll(result, limit: limit)
    }

    private func addingArtistAll(_ items: [SearchSuggestion], limit: Int) -> [SearchSuggestion] {
        var result = items
        let artists = items.filter { $0.kind == .artist }.prefix(2)
        for artist in artists {
            result.append(SearchSuggestion(text: "\(artist.text)全部歌曲", query: artist.query, kind: .keyword))
        }
        return dedupeSuggestions(result, limit: limit)
    }

    private func dedupeSuggestions(_ items: [SearchSuggestion], limit: Int) -> [SearchSuggestion] {
        var seen = Set<String>()
        var result: [SearchSuggestion] = []
        for item in items {
            guard seen.insert(item.text).inserted else { continue }
            result.append(item)
            if result.count >= limit { break }
        }
        return result
    }
}

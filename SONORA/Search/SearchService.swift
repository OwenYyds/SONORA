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
        case playlist
        case keyword

        var symbol: String {
            switch self {
            case .artist: return "music.mic"
            case .song: return "music.note"
            case .playlist: return "music.note.list"
            case .keyword: return "magnifyingglass"
            }
        }

        var title: String {
            switch self {
            case .artist: return "歌手"
            case .song: return "单曲"
            case .playlist: return "歌单"
            case .keyword: return "搜索"
            }
        }
    }

    let text: String
    let query: String
    let kind: Kind
    /// 副标题：单曲显示歌手、歌手显示别名、歌单显示作者与曲目数
    let subtitle: String?

    init(text: String, query: String, kind: Kind, subtitle: String? = nil) {
        self.text = text
        self.query = query
        self.kind = kind
        self.subtitle = subtitle
    }

    var id: String { "\(kind.rawValue)|\(text)|\(subtitle ?? "")|\(query)" }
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
            let seconds = safeInt(item["DURATION"])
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
            let seconds = safeInt(item["Duration"])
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
        let (data, response) = try await LimitedHTTP.data(request, maxBytes: 4 * 1024 * 1024, session: session)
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

        // QQ 接口偶发限流：空结果时稍等重试一次（取消要能向上传播）
        var list: [[String: Any]] = []
        for attempt in 0..<2 {
            if attempt > 0 {
                try await Task.sleep(nanoseconds: 800_000_000)
            }
            let (data, response) = try await LimitedHTTP.data(request, maxBytes: 4 * 1024 * 1024, session: session)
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

    private static let wyHeaders = [
        "Referer": "https://music.163.com/",
        "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1",
    ]

    /// 网易云搜索：优先 cloudsearch（返回 al.picUrl，列表和下载都有封面），失败时回退旧接口。
    private func searchWY(keyword: String, page: Int, limit: Int) async throws -> [MusicTrack] {
        do {
            return try await searchWYCloud(keyword: keyword, page: page, limit: limit)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            DebugLog.write("[SEARCH] wy cloudsearch failed: \(error.localizedDescription)")
        }
        return try await searchWYLegacy(keyword: keyword, page: page, limit: limit)
    }

    private func searchWYCloud(keyword: String, page: Int, limit: Int) async throws -> [MusicTrack] {
        var components = URLComponents(string: "https://music.163.com/api/cloudsearch/pc")
        components?.queryItems = [
            URLQueryItem(name: "s", value: keyword),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "offset", value: String((page - 1) * limit)),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let url = components?.url else { throw AppError.message("网易云搜索地址无效") }
        let data = try await request(url, headers: Self.wyHeaders)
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
            let singers = (item["ar"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let album = item["al"] as? [String: Any] ?? [:]
            let albumName = stringValue(album["name"])
            let albumId = stringValue(album["id"])
            let duration = doubleValue(item["dt"]) / 1000
            let interval = Self.formatTime(safeInt(duration))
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

    private func searchWYLegacy(keyword: String, page: Int, limit: Int) async throws -> [MusicTrack] {
        var components = URLComponents(string: "https://music.163.com/api/search/get/web")
        components?.queryItems = [
            URLQueryItem(name: "s", value: keyword),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "offset", value: String((page - 1) * limit)),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "total", value: "true"),
        ]
        guard let url = components?.url else { throw AppError.message("网易云搜索地址无效") }
        let data = try await request(url, headers: Self.wyHeaders)
        guard let root = try decodeJSON(data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let list = result["songs"] as? [[String: Any]] else {
            throw AppError.message("网易云搜索返回格式不正确")
        }
        var tracks = list.compactMap { item -> MusicTrack? in
            let songmid = stringValue(item["id"])
            guard !songmid.isEmpty else { return nil }
            let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let singers = (item["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let album = item["album"] as? [String: Any] ?? [:]
            let albumName = stringValue(album["name"])
            let albumId = stringValue(album["id"])
            let duration = doubleValue(item["duration"]) / 1000
            let interval = Self.formatTime(safeInt(duration))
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
        // 旧接口的 album 没有 picUrl，用歌曲详情接口补封面，保证列表和下载都能拿到图
        let missing = tracks.filter { $0.imageURL == nil }.map(\.songmid)
        if !missing.isEmpty, let covers = try? await wyCoverURLs(songIDs: missing) {
            tracks = tracks.map { track in
                guard track.imageURL == nil, let cover = covers[track.songmid] else { return track }
                return track.withImageURL(URL(string: cover))
            }
        }
        return tracks
    }

    /// 网易云歌曲详情接口批量补封面（id → picUrl），最多一次 50 首。
    private func wyCoverURLs(songIDs: [String]) async throws -> [String: String] {
        var result: [String: String] = [:]
        for chunk in stride(from: 0, to: songIDs.count, by: 50) {
            let ids = Array(songIDs[chunk..<min(chunk + 50, songIDs.count)])
            let list = "[" + ids.joined(separator: ",") + "]"
            var components = URLComponents(string: "https://music.163.com/api/song/detail")
            components?.queryItems = [URLQueryItem(name: "ids", value: list)]
            guard let url = components?.url else { continue }
            let data = try await request(url, headers: Self.wyHeaders)
            guard let root = try decodeJSON(data) as? [String: Any],
                  let songs = root["songs"] as? [[String: Any]] else { continue }
            for song in songs {
                let id = stringValue(song["id"])
                let album = song["album"] as? [String: Any] ?? [:]
                let pic = stringValue(album["picUrl"])
                if !id.isEmpty, !pic.isEmpty { result[id] = pic }
            }
        }
        return result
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
    /// 失败负缓存带时间戳，避免一次瞬时失败导致整会话不再尝试
    private var failed: [String: Date] = [:]
    private var coverTasks: [String: (token: UUID, task: Task<URL?, Never>)] = [:]
    private let imageCache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let failureTTL: TimeInterval = 60

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        session = URLSession(configuration: configuration)
        imageCache.countLimit = 150
        imageCache.totalCostLimit = 64 * 1024 * 1024
    }

    func clearCache() {
        coverTasks.values.forEach { $0.task.cancel() }
        coverTasks.removeAll()
        cache.removeAll()
        failed.removeAll()
        imageCache.removeAllObjects()
    }

    private func cost(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 1 }
        return max(1, cgImage.bytesPerRow * cgImage.height)
    }

    func image(for track: MusicTrack) async -> UIImage? {
        // 内存缓存键跟随实际图片地址（而不是 track.id）：同一首歌补全封面、下载完成改用本地封面
        // 或换源替换音源后，必须立即显示新图，不能继续命中旧封面。
        if let local = track.localCoverURL {
            let key = "local:\(local.path)" as NSString
            if let cached = imageCache.object(forKey: key) { return cached }
            let loaded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let raw = UIImage(contentsOfFile: local.path) else { return nil }
                return raw.preparingForDisplay() ?? raw
            }.value
            if let image = loaded {
                imageCache.setObject(image, forKey: key, cost: cost(of: image))
                return image
            }
        }
        let sourceURL: URL?
        if let imageURL = track.displayImageURL {
            sourceURL = imageURL
        } else {
            sourceURL = await coverURL(for: track)
        }
        guard let url = sourceURL else { return nil }
        let key = "url:\(url.absoluteString)" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        let diskKey = CoverDiskCache.key(for: url)
        if let data = await CoverDiskCache.shared.data(for: diskKey),
           let raw = UIImage(data: data) {
            let image = await raw.byPreparingForDisplay() ?? raw
            imageCache.setObject(image, forKey: key, cost: cost(of: image))
            return image
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await LimitedHTTP.data(request, maxBytes: 20 * 1024 * 1024, session: session),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let raw = UIImage(data: data) else { return nil }
        await CoverDiskCache.shared.store(data, for: diskKey)
        // 在后台把位图解码好，避免播放页首次绘制封面时在主线程解码
        let image = await raw.byPreparingForDisplay() ?? raw
        imageCache.setObject(image, forKey: key, cost: cost(of: image))
        return image
    }

    /// KW 搜索结果没有封面字段，需要通过 rid 换取图片地址；KG 已在结果里。
    func coverURL(for track: MusicTrack) async -> URL? {
        if track.platform != .kw {
            return track.displayImageURL
        }
        if let cached = cache[track.id] { return cached }
        if let failedAt = failed[track.id], Date().timeIntervalSince(failedAt) < failureTTL { return nil }
        // 同一首歌的并发封面请求合并为一次网络请求
        if let entry = coverTasks[track.id] { return await entry.task.value }
        let token = UUID()
        let task = Task { [weak self] in
            await self?.fetchCoverURL(for: track) ?? nil
        }
        coverTasks[track.id] = (token, task)
        let url = await task.value
        // 只清理自己登记的那次请求：期间可能已被 clearCache 清掉并重新发起
        if coverTasks[track.id]?.token == token {
            coverTasks.removeValue(forKey: track.id)
        }
        return url
    }

    private func fetchCoverURL(for track: MusicTrack) async -> URL? {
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
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            let (data, response) = try await LimitedHTTP.data(request, maxBytes: 64 * 1024, session: session)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8) else {
                failed[track.id] = Date()
                return nil
            }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("http"), let imageURL = URL(string: value) else {
                failed[track.id] = Date()
                return nil
            }
            failed.removeValue(forKey: track.id)
            cache[track.id] = imageURL
            return imageURL
        } catch is CancellationError {
            // 取消不是真实失败，不写入负缓存
            return nil
        } catch {
            failed[track.id] = Date()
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
        let (data, response) = try await LimitedHTTP.data(request, maxBytes: 4 * 1024 * 1024, session: session)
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
            let interval = Self.formatTime(safeInt(duration))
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
            let seconds = safeInt(item["duration"])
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

// MARK: - 匹配辅助

extension SearchService {
    static func normalizeForMatch(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics
        return String(text.lowercased().unicodeScalars.filter { allowed.contains($0) })
    }
}

// MARK: - Search suggestions

extension SearchService {
    private struct SuggestionBuckets {
        var songs: [SearchSuggestion] = []
        var artists: [SearchSuggestion] = []
        var playlists: [SearchSuggestion] = []
        var isEmpty: Bool { songs.isEmpty && artists.isEmpty && playlists.isEmpty }
    }

    /// 输入预测：优先走平台补全接口（单曲 / 歌手 / 歌单），缺失单曲时补搜单曲，
    /// 避免列表清一色是歌手；接口不可用时退回该平台的歌曲 / 歌手 / 歌单搜索结果。
    func suggestions(platform: MusicPlatform, keyword: String, limit: Int = 10) async -> [SearchSuggestion] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }

        var native: SuggestionBuckets?
        var prefetchedPlaylists: [PlaylistResult]?
        switch platform {
        case .tx:
            // QQ 补全接口不含歌单：歌单搜索与补全请求并发，避免预测结果多等一个网络往返
            async let bucketsTask = txSuggestionBuckets(keyword: trimmed)
            async let playlistsTask = searchPlaylists(platform: .tx, keyword: trimmed, page: 1, limit: 3)
            native = await bucketsTask
            prefetchedPlaylists = (try? await playlistsTask) ?? []
        case .wy:
            native = await wySuggestionBuckets(keyword: trimmed)
        case .kw, .kg, .mg:
            native = nil
        }
        if Task.isCancelled { return [] }

        if var buckets = native, !buckets.isEmpty {
            // 平台补全有时只返回歌手，或缺少歌单（如 QQ 补全接口不含歌单）：
            // 用搜索接口补齐缺失的分类，保证预测内容更全面
            if buckets.songs.isEmpty, buckets.playlists.isEmpty {
                // 单曲与歌单都缺失时两个补充请求并发
                async let songsTask = search(platform: platform, keyword: trimmed, page: 1, limit: 6)
                async let listsTask = searchPlaylists(platform: platform, keyword: trimmed, page: 1, limit: 3)
                let songs = (try? await songsTask) ?? []
                buckets.songs = songs.map(songSuggestion).filter { !$0.text.isEmpty }
                buckets.playlists = ((try? await listsTask) ?? []).compactMap(playlistSuggestion)
            } else if buckets.songs.isEmpty {
                let songs = (try? await search(platform: platform, keyword: trimmed, page: 1, limit: 6)) ?? []
                buckets.songs = songs.map(songSuggestion).filter { !$0.text.isEmpty }
            } else if buckets.playlists.isEmpty {
                let lists: [PlaylistResult]
                if let prefetchedPlaylists {
                    lists = prefetchedPlaylists
                } else {
                    lists = (try? await searchPlaylists(platform: platform, keyword: trimmed, page: 1, limit: 3)) ?? []
                }
                buckets.playlists = lists.compactMap(playlistSuggestion)
            }
            if Task.isCancelled { return [] }
            return mergeSuggestions(buckets, limit: limit)
        }
        return await fallbackSuggestions(platform: platform, keyword: trimmed, limit: limit)
    }

    private func playlistSuggestion(from playlist: PlaylistResult) -> SearchSuggestion? {
        let name = playlist.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        var details: [String] = []
        if !playlist.author.isEmpty { details.append(playlist.author) }
        if playlist.trackCount > 0 { details.append("\(playlist.trackCount) 首") }
        return SearchSuggestion(
            text: name,
            query: name,
            kind: .playlist,
            subtitle: details.isEmpty ? nil : details.joined(separator: " · ")
        )
    }

    private func songSuggestion(from track: MusicTrack) -> SearchSuggestion {
        let name = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let singer = track.singer.trimmingCharacters(in: .whitespacesAndNewlines)
        return SearchSuggestion(
            text: name,
            query: singer.isEmpty ? name : "\(name) \(singer)",
            kind: .song,
            subtitle: singer.isEmpty ? nil : singer
        )
    }

    private func txSuggestionBuckets(keyword: String) async -> SuggestionBuckets {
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
        guard let url = components?.url else { return SuggestionBuckets() }
        do {
            let data = try await request(url, headers: ["Referer": "https://y.qq.com/"])
            guard let root = try decodeJSON(data) as? [String: Any],
                  let payload = root["data"] as? [String: Any] else { return SuggestionBuckets() }
            var buckets = SuggestionBuckets()

            let songs = (payload["song"] as? [String: Any])?["itemlist"] as? [[String: Any]] ?? []
            for item in songs {
                let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let singer = stringValue(item["singer"]).trimmingCharacters(in: .whitespacesAndNewlines)
                buckets.songs.append(SearchSuggestion(
                    text: name,
                    query: singer.isEmpty ? name : "\(name) \(singer)",
                    kind: .song,
                    subtitle: singer.isEmpty ? nil : singer
                ))
            }

            let singers = (payload["singer"] as? [String: Any])?["itemlist"] as? [[String: Any]] ?? []
            for item in singers {
                let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                buckets.artists.append(SearchSuggestion(text: name, query: name, kind: .artist))
            }
            return buckets
        } catch {
            return SuggestionBuckets()
        }
    }

    private func wySuggestionBuckets(keyword: String) async -> SuggestionBuckets {
        guard let url = URL(string: "https://music.163.com/api/search/suggest/web") else { return SuggestionBuckets() }
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "s", value: keyword),
            URLQueryItem(name: "limit", value: "10"),
        ]
        guard let body = components.percentEncodedQuery?.data(using: .utf8) else { return SuggestionBuckets() }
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
                  let result = root["result"] as? [String: Any] else { return SuggestionBuckets() }
            var buckets = SuggestionBuckets()

            let songs = result["songs"] as? [[String: Any]] ?? []
            for item in songs {
                let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let singer = (item["artists"] as? [[String: Any]] ?? [])
                    .compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "、")
                buckets.songs.append(SearchSuggestion(
                    text: name,
                    query: singer.isEmpty ? name : "\(name) \(singer)",
                    kind: .song,
                    subtitle: singer.isEmpty ? nil : singer
                ))
            }

            let artists = result["artists"] as? [[String: Any]] ?? []
            for item in artists {
                let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let alias = (item["alias"] as? [Any] ?? [])
                    .map { stringValue($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .prefix(2)
                    .joined(separator: " / ")
                buckets.artists.append(SearchSuggestion(
                    text: name,
                    query: name,
                    kind: .artist,
                    subtitle: alias.isEmpty ? nil : alias
                ))
            }

            let playlists = result["playlists"] as? [[String: Any]] ?? []
            for item in playlists {
                let name = stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let creator = stringValue((item["creator"] as? [String: Any])?["nickname"])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let count = intValue(item["trackCount"])
                var details: [String] = []
                if !creator.isEmpty { details.append(creator) }
                if count > 0 { details.append("\(count) 首") }
                buckets.playlists.append(SearchSuggestion(
                    text: name,
                    query: name,
                    kind: .playlist,
                    subtitle: details.isEmpty ? nil : details.joined(separator: " · ")
                ))
            }
            return buckets
        } catch {
            return SuggestionBuckets()
        }
    }

    private func fallbackSuggestions(platform: MusicPlatform, keyword: String, limit: Int) async -> [SearchSuggestion] {
        guard !Task.isCancelled else { return [] }
        async let songsTask = try? await search(platform: platform, keyword: keyword, page: 1, limit: 8)
        async let artistsTask = try? await searchArtists(platform: platform, keyword: keyword, page: 1, limit: 4)
        async let playlistsTask = try? await searchPlaylists(platform: platform, keyword: keyword, page: 1, limit: 4)
        let (songs, artists, playlists) = await (songsTask ?? [], artistsTask ?? [], playlistsTask ?? [])
        guard !Task.isCancelled else { return [] }

        var buckets = SuggestionBuckets()
        buckets.songs = songs.map(songSuggestion).filter { !$0.text.isEmpty }
        for artist in artists {
            let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            buckets.artists.append(SearchSuggestion(text: name, query: name, kind: .artist))
        }
        buckets.playlists = playlists.compactMap(playlistSuggestion)
        return mergeSuggestions(buckets, limit: limit)
    }

    /// 均衡合并各类预测：每轮 2 首单曲 + 1 位歌手（前两位附“全部歌曲”）+ 1 个歌单，
    /// 避免某一类（尤其是歌手）过多把单曲 / 歌单挤出列表。
    private func mergeSuggestions(_ buckets: SuggestionBuckets, limit: Int) -> [SearchSuggestion] {
        let songs = dedupe(buckets.songs)
        let artists = dedupe(buckets.artists)
        let playlists = dedupe(buckets.playlists)

        var result: [SearchSuggestion] = []
        var songIndex = 0
        var artistIndex = 0
        var playlistIndex = 0
        var artistAllCount = 0

        func appendSong() -> Bool {
            guard songIndex < songs.count, result.count < limit else { return false }
            result.append(songs[songIndex])
            songIndex += 1
            return true
        }
        func appendPlaylist() -> Bool {
            guard playlistIndex < playlists.count, result.count < limit else { return false }
            result.append(playlists[playlistIndex])
            playlistIndex += 1
            return true
        }
        func appendArtist() -> Bool {
            guard artistIndex < artists.count, result.count < limit else { return false }
            let artist = artists[artistIndex]
            artistIndex += 1
            result.append(artist)
            if artistAllCount < 2, result.count < limit {
                artistAllCount += 1
                result.append(SearchSuggestion(text: "\(artist.text)全部歌曲", query: artist.query, kind: .keyword))
            }
            return true
        }

        while result.count < limit {
            var progressed = false
            if appendSong() { progressed = true }
            if appendSong() { progressed = true }
            if appendArtist() { progressed = true }
            if appendPlaylist() { progressed = true }
            if !progressed { break }
        }
        return result
    }

    private func dedupe(_ items: [SearchSuggestion]) -> [SearchSuggestion] {
        var seen = Set<String>()
        var result: [SearchSuggestion] = []
        for item in items {
            let key = "\(item.text.lowercased())|\(item.subtitle?.lowercased() ?? "")"
            guard seen.insert(key).inserted else { continue }
            result.append(item)
        }
        return result
    }
}

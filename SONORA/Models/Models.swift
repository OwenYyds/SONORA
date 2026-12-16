import Foundation
import UIKit
import Combine
import Security
import CommonCrypto
import CryptoKit
import zlib

// MARK: - Platform / quality

enum MusicPlatform: String, CaseIterable, Identifiable, Codable {
    case kw
    case kg
    case tx
    case wy
    case mg

    static let searchable: [MusicPlatform] = [.kw, .kg, .tx, .wy, .mg]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .kw: return "酷我"
        case .kg: return "酷狗"
        case .tx: return "QQ音乐"
        case .wy: return "网易云"
        case .mg: return "咪咕"
        }
    }
}

enum AudioQuality: String, CaseIterable, Identifiable, Codable {
    case k128 = "128k"
    case k320 = "320k"
    case flac = "flac"
    case flac24bit = "flac24bit"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .k128: return "标准 128k"
        case .k320: return "高品 320k"
        case .flac: return "无损 FLAC"
        case .flac24bit: return "Hi-Res 无损"
        }
    }

    var rank: Int {
        switch self {
        case .k128: return 0
        case .k320: return 1
        case .flac: return 2
        case .flac24bit: return 3
        }
    }
}

// MARK: - Track

struct MusicTrack: Identifiable {
    let platform: MusicPlatform
    let songmid: String
    let name: String
    let singer: String
    let albumName: String
    let albumId: String
    let interval: String
    var imageURL: URL?
    /// 下载歌曲的本地封面文件（离线可用）。
    var localCoverURL: URL? = nil
    /// 完整 LX musicInfo，播放时原样交给音源脚本。
    let payload: [String: Any]

    var id: String { "\(platform.rawValue)_\(songmid)" }

    var subtitle: String {
        albumName.isEmpty ? singer : "\(singer) · \(albumName)"
    }

    var duration: TimeInterval {
        if let value = payload["_interval"] as? NSNumber {
            return value.doubleValue
        }
        let parts = interval.split(separator: ":").compactMap { Double($0) }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        return 0
    }

    var qualityOptions: [AudioQuality] {
        let types = (payload["types"] as? [[String: Any]])?.compactMap { $0["type"] as? String } ?? []
        let set = Set(types)
        let options = AudioQuality.allCases.filter { set.contains($0.rawValue) }
        return options.isEmpty ? [.k128] : options
    }

    /// 优先使用偏好音质；没有对应音质时，使用当前歌曲可用的最高音质。
    /// allowed 用于进一步限制音源实际支持的音质。
    func effectiveQuality(preferred: AudioQuality, allowed: Set<AudioQuality>? = nil) -> AudioQuality {
        var options = qualityOptions
        if let allowed, !allowed.isEmpty {
            let filtered = options.filter { allowed.contains($0) }
            if !filtered.isEmpty { options = filtered }
        }
        if options.contains(preferred) { return preferred }
        return options.max(by: { $0.rank < $1.rank }) ?? .k128
    }
}

// MARK: - Source metadata

struct LXSourceCapability: Equatable {
    var actions: [String]
    var qualities: [String]
}

struct LXSourceInfo: Equatable {
    var name: String
    var version: String
    var author: String
    var sources: [String: LXSourceCapability]

    var supportedPlatforms: [MusicPlatform] {
        MusicPlatform.allCases.filter { sources[$0.rawValue] != nil }
    }

    var qualitySummary: String {
        let all = sources.values.flatMap(\.qualities)
        let unique = Array(Set(all)).sorted()
        return unique.joined(separator: " / ")
    }
}

struct StoredSource: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var version: String
    var author: String
    var fileName: String
    var createdAt: Date = Date()
    /// 通过链接导入时记录原始地址，用于自动更新；本地文件导入为 nil
    var remoteURL: String? = nil
    /// 上次更新时间
    var updatedAt: Date? = nil
}

// MARK: - Errors

enum AppError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

// MARK: - JSON helpers

func stringValue(_ value: Any?) -> String {
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return ""
}

func intValue(_ value: Any?) -> Int {
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String { return Int(text) ?? 0 }
    return 0
}

func doubleValue(_ value: Any?) -> Double {
    if let number = value as? NSNumber { return number.doubleValue }
    if let text = value as? String { return Double(text) ?? 0 }
    return 0
}

/// 统一的稳定 JSON 字符串：用于同步 MD5 和冲突比较。
func canonicalJSONString(_ object: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return "{}" }
    return text
}

/// 统一的 Application Support 子目录定位，避免各 Store 重复 force unwrap。
enum AppStoragePaths {
    static func directory(named name: String, fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent(name, isDirectory: true)
    }
}

// MARK: - Debug log (DEBUG only)

/// 调试钩子的一次性标记：Tab 重建时不要重复触发自动搜索/自动播放
enum DebugHooks {
    static var didAutoSearch = false
}

enum DebugLog {
    static func write(_ text: String) {
        #if DEBUG
        guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = directory.appendingPathComponent("lx-debug.log")
        let line = "\(Date().timeIntervalSince1970) \(text)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
        #endif
    }
}


// MARK: - Downloads

struct DownloadRecord: Codable, Identifiable, Equatable {
    var id: String
    var platform: MusicPlatform
    var songmid: String
    var name: String
    var singer: String
    var albumName: String
    var albumId: String
    var interval: String
    var quality: String
    var fileName: String
    var coverFileName: String?
    var fileSize: Int64
    var downloadedAt: Date
    /// 下载完成后是否已把标题/封面/歌词写入音频文件；旧记录为 nil。
    var metadataEmbedded: Bool? = nil

    var musicTrack: MusicTrack {
        let payload: [String: Any] = [
            "source": platform.rawValue,
            "songmid": songmid,
            "name": name,
            "singer": singer,
            "albumName": albumName,
            "albumId": albumId,
            "interval": interval,
            "types": [["type": quality]],
            "_types": [quality: [String: Any]()],
            "typeUrl": [String: Any](),
        ]
        return MusicTrack(
            platform: platform,
            songmid: songmid,
            name: name,
            singer: singer,
            albumName: albumName,
            albumId: albumId,
            interval: interval,
            imageURL: nil,
            localCoverURL: nil,
            payload: payload
        )
    }
}

@MainActor
struct DownloadHistoryEntry: Codable, Identifiable, Equatable {
    var id: String
    var trackID: String
    var name: String
    var singer: String
    var albumName: String?
    /// 重试需要的歌曲信息
    var platform: String?
    var songmid: String?
    var payloadJSON: String?
    var success: Bool
    var message: String?
    var date: Date

    /// 用历史记录还原出可下载的歌曲
    var musicTrack: MusicTrack? {
        guard let platformRaw = platform,
              let platform = MusicPlatform(rawValue: platformRaw),
              let songmid, !songmid.isEmpty else { return nil }
        var payload: [String: Any] = [:]
        if let payloadJSON,
           let data = payloadJSON.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            payload = dict
        }
        payload["source"] = platform.rawValue
        payload["songmid"] = songmid
        payload["name"] = name
        payload["singer"] = singer
        if payload["albumName"] == nil { payload["albumName"] = albumName ?? "" }
        let imageText = (payload["img"] as? String) ?? ""
        return MusicTrack(
            platform: platform,
            songmid: songmid,
            name: name,
            singer: singer,
            albumName: albumName ?? (payload["albumName"] as? String ?? ""),
            albumId: payload["albumId"] as? String ?? "",
            interval: payload["interval"] as? String ?? "",
            imageURL: URL(string: imageText),
            payload: payload
        )
    }
}

/// 下载进度与落盘：URLSession 的 delegate 方式是唯一能稳定拿到进度的途径
final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate {
    private let destination: URL
    private let expectedBytes: Int64
    private let onProgress: (Double) -> Void
    private let onComplete: (Result<(URL, URLResponse?), Error>) -> Void
    private var lastValue: Double = -1
    private var finished = false

    init(
        destination: URL,
        expectedBytes: Int64,
        onProgress: @escaping (Double) -> Void,
        onComplete: @escaping (Result<(URL, URLResponse?), Error>) -> Void
    ) {
        self.destination = destination
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // 很多 CDN 是 chunked 传输、没有 Content-Length，用时长×码率估算总量
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        guard total > 0 else { return }
        let value = min(max(Double(totalBytesWritten) / Double(total), 0), 0.99)
        guard value - lastValue >= 0.02 else { return }
        lastValue = value
        onProgress(value)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard !finished else { return }
        finished = true
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try? FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            onComplete(.success((destination, downloadTask.response)))
        } catch {
            onComplete(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, !finished else { return }
        finished = true
        onComplete(.failure(error))
    }
}

/// 分享文件元数据写入：MP3 使用 ID3v2.3（标题/歌手/专辑/封面/歌词），FLAC 使用 Vorbis Comment + PICTURE。
enum AudioMetadataEmbedder {
    static func write(
        source: URL,
        destination: URL,
        title: String,
        artist: String,
        album: String,
        coverData: Data?,
        lyrics: String?
    ) throws {
        let data = try Data(contentsOf: source)
        let ext = source.pathExtension.lowercased()
        let result: Data
        if data.starts(with: Data("fLaC".utf8)) || ext == "flac" {
            result = try embedFLAC(data, title: title, artist: artist, album: album, coverData: coverData, lyrics: lyrics)
        } else if ext == "m4a" || ext == "mp4" || data.starts(with: Data("ftyp".utf8)) {
            result = try embedMP4(data, title: title, artist: artist, album: album, coverData: coverData, lyrics: lyrics)
        } else {
            result = try embedMP3(data, title: title, artist: artist, album: album, coverData: coverData, lyrics: lyrics)
        }
        try result.write(to: destination, options: [.atomic])
    }

    // MARK: - M4A / MP4

    private struct MP4Atom {
        let type: Data
        let payload: Data
    }

    private static func embedMP4(
        _ data: Data,
        title: String,
        artist: String,
        album: String,
        coverData: Data?,
        lyrics: String?
    ) throws -> Data {
        let top = try parseMP4Atoms(data)
        let moovType = Data("moov".utf8)
        guard let moovIndex = top.firstIndex(where: { $0.type == moovType }) else {
            throw AppError.message("M4A 文件缺少 moov")
        }
        let oldMoov = top[moovIndex]
        var moovChildren = try parseMP4Atoms(oldMoov.payload)

        let udtaType = Data("udta".utf8)
        var udtaChildren: [MP4Atom]
        if let index = moovChildren.firstIndex(where: { $0.type == udtaType }) {
            udtaChildren = try parseMP4Atoms(moovChildren[index].payload)
        } else {
            udtaChildren = []
        }

        let metaType = Data("meta".utf8)
        let ilstType = Data("ilst".utf8)
        var metaChildren: [MP4Atom]
        var metaVersionFlags = Data(count: 4)
        if let index = udtaChildren.firstIndex(where: { $0.type == metaType }) {
            let payload = udtaChildren[index].payload
            guard payload.count >= 4 else { throw AppError.message("M4A meta 损坏") }
            metaVersionFlags = payload.subdata(in: 0..<4)
            metaChildren = try parseMP4Atoms(payload.subdata(in: 4..<payload.count))
        } else {
            metaChildren = []
        }

        var ilstItems: [MP4Atom]
        if let index = metaChildren.firstIndex(where: { $0.type == ilstType }) {
            ilstItems = try parseMP4Atoms(metaChildren[index].payload)
        } else {
            ilstItems = []
        }

        let titleType = Data([0xA9, 0x6E, 0x61, 0x6D]) // ©nam
        let artistType = Data([0xA9, 0x41, 0x52, 0x54]) // ©ART
        let albumType = Data([0xA9, 0x61, 0x6C, 0x62]) // ©alb
        let lyricsType = Data([0xA9, 0x6C, 0x79, 0x72]) // ©lyr
        let coverType = Data("covr".utf8)

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLyrics = lyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var replacedTypes = Set<Data>()
        if !cleanTitle.isEmpty { replacedTypes.insert(titleType) }
        if !cleanArtist.isEmpty { replacedTypes.insert(artistType) }
        if !cleanAlbum.isEmpty { replacedTypes.insert(albumType) }
        if !cleanLyrics.isEmpty { replacedTypes.insert(lyricsType) }
        if let coverData, !coverData.isEmpty { replacedTypes.insert(coverType) }
        ilstItems.removeAll { replacedTypes.contains($0.type) }

        if !cleanTitle.isEmpty {
            ilstItems.append(MP4Atom(type: titleType, payload: mp4DataAtom(type: 1, content: Data(cleanTitle.utf8))))
        }
        if !cleanArtist.isEmpty {
            ilstItems.append(MP4Atom(type: artistType, payload: mp4DataAtom(type: 1, content: Data(cleanArtist.utf8))))
        }
        if !cleanAlbum.isEmpty {
            ilstItems.append(MP4Atom(type: albumType, payload: mp4DataAtom(type: 1, content: Data(cleanAlbum.utf8))))
        }
        if !cleanLyrics.isEmpty {
            ilstItems.append(MP4Atom(type: lyricsType, payload: mp4DataAtom(type: 1, content: Data(cleanLyrics.utf8))))
        }
        if let coverData, !coverData.isEmpty {
            let type: UInt32 = imageMimeType(coverData) == "image/png" ? 14 : 13
            ilstItems.append(MP4Atom(type: coverType, payload: mp4DataAtom(type: type, content: coverData)))
        }

        let ilstPayload = try ilstItems.map { try mp4Atom($0.type, $0.payload) }.reduce(Data(), +)
        if let index = metaChildren.firstIndex(where: { $0.type == ilstType }) {
            metaChildren[index] = MP4Atom(type: ilstType, payload: ilstPayload)
        } else {
            metaChildren.append(MP4Atom(type: ilstType, payload: ilstPayload))
        }
        if !metaChildren.contains(where: { $0.type == Data("hdlr".utf8) }) {
            metaChildren.insert(MP4Atom(type: Data("hdlr".utf8), payload: mp4HandlerPayload()), at: 0)
        }

        let metaPayload = metaVersionFlags + (try metaChildren.map { try mp4Atom($0.type, $0.payload) }.reduce(Data(), +))
        if let index = udtaChildren.firstIndex(where: { $0.type == metaType }) {
            udtaChildren[index] = MP4Atom(type: metaType, payload: metaPayload)
        } else {
            udtaChildren.append(MP4Atom(type: metaType, payload: metaPayload))
        }
        let udtaPayload = try udtaChildren.map { try mp4Atom($0.type, $0.payload) }.reduce(Data(), +)
        if let index = moovChildren.firstIndex(where: { $0.type == udtaType }) {
            moovChildren[index] = MP4Atom(type: udtaType, payload: udtaPayload)
        } else {
            moovChildren.append(MP4Atom(type: udtaType, payload: udtaPayload))
        }

        let newMoovPayload = try moovChildren.map { try mp4Atom($0.type, $0.payload) }.reduce(Data(), +)
        let oldMoovSize = 8 + oldMoov.payload.count
        let newMoovSize = 8 + newMoovPayload.count
        let delta = newMoovSize - oldMoovSize
        let hasMdatAfterMoov = top.indices.contains { $0 > moovIndex && top[$0].type == Data("mdat".utf8) }
        let finalMoovPayload = hasMdatAfterMoov && delta != 0
            ? try adjustMP4ChunkOffsets(newMoovPayload, delta: delta)
            : newMoovPayload
        let newMoovAtom = try mp4Atom(moovType, finalMoovPayload)

        var output = Data()
        for (index, atom) in top.enumerated() {
            if index == moovIndex {
                output.append(newMoovAtom)
            } else {
                output.append(try mp4Atom(atom.type, atom.payload))
            }
        }
        return output
    }

    private static func parseMP4Atoms(_ data: Data) throws -> [MP4Atom] {
        var atoms: [MP4Atom] = []
        var offset = 0
        while offset < data.count {
            guard offset + 8 <= data.count else { throw AppError.message("M4A atom 损坏") }
            let size32 = readBE32(data, offset: offset)
            let type = data.subdata(in: (offset + 4)..<(offset + 8))
            var headerSize = 8
            var atomSize: Int
            if size32 == 1 {
                guard offset + 16 <= data.count else { throw AppError.message("M4A atom 损坏") }
                let large = readBE64(data, offset: offset + 8)
                guard large <= UInt64(Int.max) else { throw AppError.message("M4A atom 过大") }
                atomSize = Int(large)
                headerSize = 16
            } else if size32 == 0 {
                atomSize = data.count - offset
            } else {
                atomSize = Int(size32)
            }
            guard atomSize >= headerSize, offset + atomSize <= data.count else {
                throw AppError.message("M4A atom 损坏")
            }
            let payload = data.subdata(in: (offset + headerSize)..<(offset + atomSize))
            atoms.append(MP4Atom(type: type, payload: payload))
            offset += atomSize
        }
        return atoms
    }

    private static func mp4Atom(_ type: Data, _ payload: Data) throws -> Data {
        guard payload.count <= Int(UInt32.max) - 8 else { throw AppError.message("M4A atom 过大") }
        var data = be32(payload.count + 8)
        data.append(type)
        data.append(payload)
        return data
    }

    private static func mp4DataAtom(type: UInt32, content: Data) -> Data {
        var payload = be32(Int(type))
        payload.append(Data(count: 4))
        payload.append(content)
        return (try? mp4Atom(Data("data".utf8), payload)) ?? Data()
    }

    private static func mp4HandlerPayload() -> Data {
        var data = Data(count: 8)
        data.append(Data("mdir".utf8))
        data.append(Data(count: 12))
        data.append(0)
        return data
    }

    private static func adjustMP4ChunkOffsets(_ data: Data, delta: Int) throws -> Data {
        let atoms = try parseMP4Atoms(data)
        return try adjustMP4AtomList(atoms, delta: delta)
    }

    private static func adjustMP4AtomList(_ atoms: [MP4Atom], delta: Int) throws -> Data {
        let containers: Set<Data> = [
            Data("moov".utf8), Data("trak".utf8), Data("mdia".utf8),
            Data("minf".utf8), Data("stbl".utf8), Data("edts".utf8),
            Data("dinf".utf8), Data("udta".utf8), Data("moof".utf8), Data("traf".utf8),
        ]
        let metaType = Data("meta".utf8)
        let stcoType = Data("stco".utf8)
        let co64Type = Data("co64".utf8)
        var output = Data()
        for atom in atoms {
            if atom.type == stcoType {
                output.append(try adjustSTCO(atom.payload, delta: delta))
            } else if atom.type == co64Type {
                output.append(try adjustCO64(atom.payload, delta: delta))
            } else if atom.type == metaType, atom.payload.count >= 4 {
                let children = try parseMP4Atoms(atom.payload.subdata(in: 4..<atom.payload.count))
                let adjusted = try adjustMP4AtomList(children, delta: delta)
                output.append(try mp4Atom(atom.type, atom.payload.subdata(in: 0..<4) + adjusted))
            } else if containers.contains(atom.type) {
                let children = try parseMP4Atoms(atom.payload)
                output.append(try mp4Atom(atom.type, try adjustMP4AtomList(children, delta: delta)))
            } else {
                output.append(try mp4Atom(atom.type, atom.payload))
            }
        }
        return output
    }

    private static func adjustSTCO(_ payload: Data, delta: Int) throws -> Data {
        guard payload.count >= 8 else { throw AppError.message("M4A stco 损坏") }
        let count = Int(readBE32(payload, offset: 4))
        guard payload.count >= 8 + count * 4 else { throw AppError.message("M4A stco 损坏") }
        var output = payload.subdata(in: 0..<8)
        for index in 0..<count {
            let offset = Int(readBE32(payload, offset: 8 + index * 4))
            let newOffset = offset + delta
            guard newOffset >= 0, newOffset <= Int(UInt32.max) else { throw AppError.message("M4A 偏移调整失败") }
            output.append(be32(newOffset))
        }
        output.append(payload.subdata(in: (8 + count * 4)..<payload.count))
        return (try? mp4Atom(Data("stco".utf8), output)) ?? Data()
    }

    private static func adjustCO64(_ payload: Data, delta: Int) throws -> Data {
        guard payload.count >= 8 else { throw AppError.message("M4A co64 损坏") }
        let count = Int(readBE32(payload, offset: 4))
        guard payload.count >= 8 + count * 8 else { throw AppError.message("M4A co64 损坏") }
        var output = payload.subdata(in: 0..<8)
        for index in 0..<count {
            let offset = readBE64(payload, offset: 8 + index * 8)
            let newOffset = Int64(bitPattern: offset) + Int64(delta)
            guard newOffset >= 0 else { throw AppError.message("M4A 偏移调整失败") }
            output.append(be64(UInt64(newOffset)))
        }
        output.append(payload.subdata(in: (8 + count * 8)..<payload.count))
        return (try? mp4Atom(Data("co64".utf8), output)) ?? Data()
    }

    private static func readBE32(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }

    private static func readBE64(_ data: Data, offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value = (value << 8) | UInt64(data[offset + index]) }
        return value
    }

    private static func be64(_ value: UInt64) -> Data {
        var data = Data(count: 8)
        for index in 0..<8 { data[index] = UInt8((value >> UInt64((7 - index) * 8)) & 0xFF) }
        return data
    }

    // MARK: - MP3 / ID3v2.3

    private static func embedMP3(
        _ data: Data,
        title: String,
        artist: String,
        album: String,
        coverData: Data?,
        lyrics: String?
    ) throws -> Data {
        var audio = data
        if data.count >= 10,
           data[data.startIndex] == 0x49,
           data[data.startIndex + 1] == 0x44,
           data[data.startIndex + 2] == 0x33 {
            let flags = data[data.startIndex + 5]
            let size = syncsafeValue(data.subdata(in: (data.startIndex + 6)..<(data.startIndex + 10)))
            var offset = 10 + size
            if flags & 0x10 != 0 { offset += 10 }
            audio = data.subdata(in: min(offset, data.count)..<data.count)
        }

        var frames = Data()
        if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            frames.append(id3Frame("TIT2", payload: Data([0x01]) + utf16(title)))
        }
        if !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            frames.append(id3Frame("TPE1", payload: Data([0x01]) + utf16(artist)))
        }
        if !album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            frames.append(id3Frame("TALB", payload: Data([0x01]) + utf16(album)))
        }
        if let coverData, !coverData.isEmpty {
            let mime = imageMimeType(coverData)
            var payload = Data([0x00])
            payload.append(Data(mime.utf8))
            payload.append(0x00)
            payload.append(0x03)
            payload.append(0x00)
            payload.append(coverData)
            frames.append(id3Frame("APIC", payload: payload))
        }
        if let lyrics = lyrics?.trimmingCharacters(in: .whitespacesAndNewlines), !lyrics.isEmpty {
            var payload = Data([0x01])
            payload.append(Data("chi".utf8))
            payload.append(Data([0x00, 0x00]))
            payload.append(utf16(lyrics))
            frames.append(id3Frame("USLT", payload: payload))
        }
        guard frames.count < 0x10000000 else { throw AppError.message("歌词或封面过大") }
        var output = Data("ID3".utf8)
        output.append(Data([0x03, 0x00, 0x00]))
        output.append(syncsafe(frames.count))
        output.append(frames)
        output.append(audio)
        return output
    }

    private static func id3Frame(_ id: String, payload: Data) -> Data {
        var frame = Data(id.utf8)
        frame.append(be32(payload.count))
        frame.append(Data([0x00, 0x00]))
        frame.append(payload)
        return frame
    }

    private static func utf16(_ text: String) -> Data {
        var data = Data([0xFF, 0xFE])
        data.append(text.data(using: .utf16LittleEndian) ?? Data())
        return data
    }

    private static func syncsafe(_ value: Int) -> Data {
        Data([
            UInt8((value >> 21) & 0x7F),
            UInt8((value >> 14) & 0x7F),
            UInt8((value >> 7) & 0x7F),
            UInt8(value & 0x7F),
        ])
    }

    private static func syncsafeValue(_ data: Data) -> Int {
        guard data.count >= 4 else { return 0 }
        return (Int(data[data.startIndex]) << 21)
            | (Int(data[data.startIndex + 1]) << 14)
            | (Int(data[data.startIndex + 2]) << 7)
            | Int(data[data.startIndex + 3])
    }

    // MARK: - FLAC

    private static func embedFLAC(
        _ data: Data,
        title: String,
        artist: String,
        album: String,
        coverData: Data?,
        lyrics: String?
    ) throws -> Data {
        guard data.starts(with: Data("fLaC".utf8)) else {
            throw AppError.message("不是有效的 FLAC 文件")
        }
        var offset = 4
        var blocks: [(type: UInt8, data: Data)] = []
        var isLast = false
        while !isLast {
            guard offset + 4 <= data.count else { throw AppError.message("FLAC 元数据损坏") }
            let header = data[offset]
            offset += 1
            let type = header & 0x7F
            isLast = header & 0x80 != 0
            let length = (Int(data[offset]) << 16) | (Int(data[offset + 1]) << 8) | Int(data[offset + 2])
            offset += 3
            guard length >= 0, offset + length <= data.count else { throw AppError.message("FLAC 元数据损坏") }
            blocks.append((type, data.subdata(in: offset..<(offset + length))))
            offset += length
        }
        let audio = data.subdata(in: offset..<data.count)

        var comments: [String] = []
        if let commentBlock = blocks.first(where: { $0.type == 4 })?.data {
            comments = parseVorbisComments(commentBlock)
        }
        let replaced: Set<String> = ["TITLE", "ARTIST", "ALBUM", "LYRICS", "UNSYNCEDLYRICS", "METADATA_BLOCK_PICTURE"]
        comments = comments.filter { comment in
            guard let eq = comment.firstIndex(of: "=") else { return true }
            let key = String(comment[..<eq]).uppercased()
            return !replaced.contains(key)
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLyrics = lyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanTitle.isEmpty { comments.append("TITLE=\(cleanTitle)") }
        if !cleanArtist.isEmpty { comments.append("ARTIST=\(cleanArtist)") }
        if !cleanAlbum.isEmpty { comments.append("ALBUM=\(cleanAlbum)") }
        if !cleanLyrics.isEmpty {
            comments.append("LYRICS=\(cleanLyrics)")
            comments.append("UNSYNCEDLYRICS=\(cleanLyrics)")
        }
        let commentBlock = makeVorbisComments(comments)

        var newBlocks: [(type: UInt8, data: Data)] = []
        for block in blocks where block.type != 4 && (coverData == nil || block.type != 6) {
            newBlocks.append(block)
        }
        newBlocks.append((4, commentBlock))
        if let coverData, !coverData.isEmpty {
            newBlocks.append((6, makeFLACPicture(coverData)))
        }

        var output = Data("fLaC".utf8)
        for (index, block) in newBlocks.enumerated() {
            let lastFlag: UInt8 = index == newBlocks.count - 1 ? 0x80 : 0x00
            output.append(lastFlag | (block.type & 0x7F))
            let length = block.data.count
            output.append(Data([
                UInt8((length >> 16) & 0xFF),
                UInt8((length >> 8) & 0xFF),
                UInt8(length & 0xFF),
            ]))
            output.append(block.data)
        }
        output.append(audio)
        return output
    }

    private static func parseVorbisComments(_ data: Data) -> [String] {
        var offset = 0
        func readLE32() -> Int? {
            guard offset + 4 <= data.count else { return nil }
            let value = Int(data[offset]) | (Int(data[offset + 1]) << 8)
                | (Int(data[offset + 2]) << 16) | (Int(data[offset + 3]) << 24)
            offset += 4
            return value
        }
        guard let vendorLength = readLE32(), vendorLength >= 0, offset + vendorLength <= data.count else { return [] }
        offset += vendorLength
        guard let count = readLE32(), count >= 0 else { return [] }
        var comments: [String] = []
        for _ in 0..<count {
            guard let length = readLE32(), length >= 0, offset + length <= data.count else { break }
            if let text = String(data: data.subdata(in: offset..<(offset + length)), encoding: .utf8) {
                comments.append(text)
            }
            offset += length
        }
        return comments
    }

    private static func makeVorbisComments(_ comments: [String]) -> Data {
        let vendor = Data("SONORA".utf8)
        var data = Data()
        data.append(le32(vendor.count))
        data.append(vendor)
        data.append(le32(comments.count))
        for comment in comments {
            let bytes = Data(comment.utf8)
            data.append(le32(bytes.count))
            data.append(bytes)
        }
        return data
    }

    private static func makeFLACPicture(_ imageData: Data) -> Data {
        let mime = imageMimeType(imageData)
        let image = UIImage(data: imageData)
        let width = image?.cgImage?.width ?? 0
        let height = image?.cgImage?.height ?? 0
        var data = Data()
        data.append(be32(3)) // front cover
        let mimeBytes = Data(mime.utf8)
        data.append(be32(mimeBytes.count))
        data.append(mimeBytes)
        data.append(be32(0)) // description
        data.append(be32(width))
        data.append(be32(height))
        data.append(be32(24)) // color depth
        data.append(be32(0)) // colors used
        data.append(be32(imageData.count))
        data.append(imageData)
        return data
    }

    private static func imageMimeType(_ data: Data) -> String {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if data.starts(with: [0xFF, 0xD8]) { return "image/jpeg" }
        return "image/jpeg"
    }

    private static func be32(_ value: Int) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ])
    }

    private static func le32(_ value: Int) -> Data {
        Data([
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ])
    }
}

final class DownloadManager: ObservableObject {
    @Published private(set) var records: [DownloadRecord] = []
    @Published var errorMessage: String?

    private let directory: URL
    private let metadataURL: URL
    private let fileManager = FileManager.default

    init() {
        directory = AppStoragePaths.directory(named: "LXMusicDownloads", fileManager: fileManager)
        metadataURL = directory.appendingPathComponent("downloads.json")
        historyURL = directory.appendingPathComponent("history.json")
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
        if let data = try? Data(contentsOf: historyURL),
           let decoded = try? JSONDecoder().decode([DownloadHistoryEntry].self, from: data) {
            history = decoded
        }
    }

    private func matches(_ record: DownloadRecord, _ track: MusicTrack) -> Bool {
        record.id == track.id || (record.platform == track.platform && record.songmid == track.songmid)
    }

    private func matches(_ lhs: MusicTrack, _ rhs: MusicTrack) -> Bool {
        lhs.id == rhs.id || (lhs.platform == rhs.platform && lhs.songmid == rhs.songmid)
    }

    func isDownloaded(_ track: MusicTrack) -> Bool {
        records.contains { matches($0, track) }
    }

    func isDownloading(_ track: MusicTrack) -> Bool {
        (currentTrack.map { matches($0, track) } ?? false)
            || pending.contains { matches($0, track) }
    }

    /// 队列里的进度（0 表示还没开始）
    func progress(for track: MusicTrack) -> Double {
        (currentTrack.map { matches($0, track) } ?? false) ? currentProgress : 0
    }

    func fileURL(_ record: DownloadRecord) -> URL {
        directory.appendingPathComponent(record.fileName)
    }

    /// 已内嵌元数据的下载文件可直接分享，不复制、不改名。
    func shareURL(for track: MusicTrack) -> URL? {
        guard let record = records.first(where: { matches($0, track) }),
              record.metadataEmbedded == true else { return nil }
        let url = fileURL(record)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    /// 旧下载记录在首次分享前补写元数据；之后返回原文件即可。
    @MainActor
    func prepareShareURL(for track: MusicTrack, source: SourceManager) async -> URL? {
        guard var record = records.first(where: { matches($0, track) }) else { return nil }
        let sourceURL = fileURL(record)
        guard fileManager.fileExists(atPath: sourceURL.path) else {
            errorMessage = "下载文件不存在，无法分享"
            return nil
        }
        while embeddingIDs.contains(record.id) {
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard let latest = records.first(where: { $0.id == record.id }) else { return nil }
            record = latest
            if record.metadataEmbedded == true { return fileURL(record) }
        }
        if record.metadataEmbedded == true { return sourceURL }
        let embedded = await embedMetadata(for: record, track: track, source: source)
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index].metadataEmbedded = embedded
            save()
        }
        return sourceURL
    }

    /// 把标题/歌手/专辑/封面/歌词写入下载文件；下载完成和旧记录回填共用。
    @MainActor
    private func embedMetadata(for record: DownloadRecord, track: MusicTrack, source: SourceManager) async -> Bool {
        guard !embeddingIDs.contains(record.id) else { return false }
        embeddingIDs.insert(record.id)
        defer { embeddingIDs.remove(record.id) }
        let sourceURL = fileURL(record)
        guard fileManager.fileExists(atPath: sourceURL.path) else { return false }
        var coverData: Data?
        if let coverURL = coverURL(record), let data = try? Data(contentsOf: coverURL) {
            coverData = data
        } else if let image = await CoverService.shared.image(for: track) {
            coverData = image.jpegData(compressionQuality: 0.92)
        }
        var lyrics: String?
        do {
            let payload = try await LyricProvider.fetch(track: track, source: source)
            let lyric = (payload["lyric"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let wordLyric = (payload["lxlyric"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let lyric, !lyric.isEmpty {
                lyrics = lyric
            } else if let wordLyric, !wordLyric.isEmpty {
                lyrics = wordLyric
            }
        } catch {
            DebugLog.write("[SHARE] lyric unavailable \(track.name): \(error.localizedDescription)")
        }
        let tempURL = directory.appendingPathComponent(record.fileName + ".metadata.tmp")
        do {
            try? fileManager.removeItem(at: tempURL)
            try AudioMetadataEmbedder.write(
                source: sourceURL,
                destination: tempURL,
                title: record.name,
                artist: record.singer,
                album: record.albumName,
                coverData: coverData,
                lyrics: lyrics
            )
            try fileManager.removeItem(at: sourceURL)
            try fileManager.moveItem(at: tempURL, to: sourceURL)
            return true
        } catch {
            try? fileManager.removeItem(at: tempURL)
            DebugLog.write("[SHARE] metadata embed failed \(error.localizedDescription)")
            return false
        }
    }

    /// 启动后后台补齐旧下载文件的封面/歌词元数据。
    @MainActor
    func backfillMetadataIfNeeded(source: SourceManager) async {
        guard !isBackfilling else { return }
        isBackfilling = true
        defer { isBackfilling = false }
        for record in records where record.metadataEmbedded != true {
            guard let index = records.firstIndex(where: { $0.id == record.id }) else { continue }
            let embedded = await embedMetadata(for: record, track: record.musicTrack, source: source)
            records[index].metadataEmbedded = embedded
            if embedded,
               let attributes = try? fileManager.attributesOfItem(atPath: fileURL(record).path),
               let newSize = (attributes[.size] as? NSNumber)?.int64Value {
                records[index].fileSize = newSize
            }
            save()
        }
    }

    /// 「歌曲 - 歌手」：去掉文件名非法字符并限制长度
    static func shareFileName(name: String, singer: String) -> String {
        var raw = singer.isEmpty ? name : "\(name) - \(singer)"
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        raw = raw.components(separatedBy: invalid).joined(separator: " ")
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.contains("  ") { raw = raw.replacingOccurrences(of: "  ", with: " ") }
        if raw.isEmpty { raw = "歌曲" }
        if raw.count > 80 { raw = String(raw.prefix(80)) }
        return raw
    }

    func coverURL(_ record: DownloadRecord) -> URL? {
        guard let name = record.coverFileName else { return nil }
        let url = directory.appendingPathComponent(name)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    /// 队列里的待下载歌曲（不含正在下载的那一首）
    @Published private(set) var pending: [MusicTrack] = []
    /// 正在下载的歌曲
    @Published private(set) var currentTrack: MusicTrack?
    /// 当前下载进度 0...1（按已下载字节估算，不追求精确）
    @Published private(set) var currentProgress: Double = 0
    /// 下载进度节流：避免 URLSession 回调过于频繁触发全局视图重绘
    private var lastProgressPublish = Date.distantPast
    /// 下载历史（成功与失败都记录）
    @Published private(set) var history: [DownloadHistoryEntry] = []

    private var workerRunning = false
    private var isBackfilling = false
    private var embeddingIDs = Set<String>()
    /// 必须强引用，否则 session 被释放后收不到 delegate 回调
    private var activeSession: URLSession?
    private var activeTask: URLSessionDownloadTask?
    private var cancelledTrackIDs: Set<String> = []
    private var workerSource: SourceManager?
    private let historyURL: URL

    /// 加入下载队列；同一时间只下载一首，其余排队
    @MainActor
    func enqueue(track: MusicTrack, source: SourceManager) async {
        guard source.info != nil else {
            errorMessage = "请先在「音源」页加载音源"
            return
        }
        if records.contains(where: { Self.isSameSong(track, name: $0.name, singer: $0.singer, album: $0.albumName) }) {
            errorMessage = "《\(track.name)》已经下载过了"
            return
        }
        if history.contains(where: {
            // 老记录没有专辑字段时用当前歌曲的专辑兜底，保证仍能判定为同一首
            $0.success && Self.isSameSong(
                track,
                name: $0.name,
                singer: $0.singer,
                album: $0.albumName ?? track.albumName
            )
        }) {
            errorMessage = "《\(track.name)》已经下载过了"
            return
        }
        guard !(currentTrack.map { matches($0, track) } ?? false),
              !pending.contains(where: { matches($0, track) }) else { return }

        DebugLog.write("[DL] enqueue \(track.name) pending=\(pending.count + 1)")
        pending.append(track)
        errorMessage = nil
        workerSource = source
        if !workerRunning {
            Task { await runQueue() }
        }
    }

    /// 失败记录重试：把这首歌重新放回下载队列
    @MainActor
    func retry(_ entry: DownloadHistoryEntry, source: SourceManager) async {
        if let track = entry.musicTrack {
            await enqueue(track: track, source: source)
            return
        }
        // 老记录没有存 songmid，退一步按「歌名 + 歌手」搜回来
        let keyword = "\(entry.name) \(entry.singer)".trimmingCharacters(in: .whitespaces)
        let candidates = (try? await SearchService.shared.search(
            platform: .kw, keyword: keyword, page: 1, limit: 10
        )) ?? []
        if let match = candidates.first(where: {
            Self.isSameSong($0, name: entry.name, singer: entry.singer, album: entry.albumName ?? $0.albumName)
        }) {
            await enqueue(track: match, source: source)
        } else {
            errorMessage = "没能找到《\(entry.name)》，请在搜索里重新下载"
        }
    }

    func cancelPending() {
        pending.removeAll()
    }

    /// 取消一首正在下载或排队中的歌曲。
    func cancel(_ track: MusicTrack) {
        if let currentTrack, matches(currentTrack, track) {
            cancelCurrentDownload()
        } else {
            pending.removeAll { matches($0, track) }
        }
    }

    /// 取消当前正在进行的下载；runQueue 会跳过历史记录并继续下一首。
    func cancelCurrentDownload() {
        guard let track = currentTrack else { return }
        cancelledTrackIDs.insert(track.id)
        activeTask?.cancel()
        activeTask = nil
        activeSession?.invalidateAndCancel()
        activeSession = nil
        currentProgress = 0
        DebugLog.write("[DL] cancel requested \(track.name)")
    }

    /// 串行下载：一首下完再下一首
    @MainActor
    private func runQueue() async {
        guard !workerRunning else { return }
        workerRunning = true
        defer {
            workerRunning = false
            currentTrack = nil
            currentProgress = 0
        }

        while !pending.isEmpty {
            let track = pending.removeFirst()
            guard let source = workerSource else {
                pending.removeAll()
                return
            }
            if cancelledTrackIDs.remove(track.id) != nil {
                DebugLog.write("[DL] cancelled before start \(track.name)")
                continue
            }
            currentTrack = track
            currentProgress = 0
            DebugLog.write("[DL] start \(track.name)")
            do {
                try await performDownload(track: track, source: source)
                if cancelledTrackIDs.remove(track.id) != nil {
                    DebugLog.write("[DL] cancelled at completion \(track.name)")
                    if let record = records.first(where: { $0.id == track.id }) {
                        records.removeAll { $0.id == track.id }
                        try? fileManager.removeItem(at: fileURL(record))
                        if let cover = record.coverFileName {
                            try? fileManager.removeItem(at: directory.appendingPathComponent(cover))
                        }
                        save()
                    }
                } else {
                    DebugLog.write("[DL] done \(track.name)")
                    appendHistory(track: track, success: true, message: nil)
                    TipCenter.shared.show("《\(track.name)》下载完成", symbol: "arrow.down.circle.fill", tint: .green)
                }
            } catch {
                if cancelledTrackIDs.remove(track.id) != nil {
                    DebugLog.write("[DL] cancelled \(track.name)")
                } else {
                    DebugLog.write("[DL] fail \(track.name) \(error.localizedDescription)")
                    // 带上歌曲名，交给全局 errorMessage 监听显示 tips，避免重复弹两次
                    errorMessage = "《\(track.name)》下载失败：\(error.localizedDescription)"
                    appendHistory(track: track, success: false, message: error.localizedDescription)
                }
            }
            currentTrack = nil
        }
    }

    @MainActor
    private func performDownload(track: MusicTrack, source: SourceManager) async throws {
        let preferredRaw = UserDefaults.standard.string(forKey: "lx.downloadQuality") ?? AudioQuality.k320.rawValue
        let preferred = AudioQuality(rawValue: preferredRaw) ?? .k320
        let allowed = source.supportedQualities(for: track.platform)
        let quality = track.effectiveQuality(preferred: preferred, allowed: allowed)
        if cancelledTrackIDs.contains(track.id) { throw CancellationError() }
        let urlString = try await source.musicURL(for: track, quality: quality)
        if cancelledTrackIDs.contains(track.id) { throw CancellationError() }
        guard let remoteURL = URL(string: urlString) else {
            throw AppError.message("音源返回的下载地址无效")
        }

        let fileExtension = Self.fileExtension(for: remoteURL, mimeType: nil)
        let safeID = Self.safeFileComponent(track.id)
        let fileName = "\(safeID).\(fileExtension)"
        let destination = directory.appendingPathComponent(fileName)

        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 60
        let expected = Self.expectedBytes(interval: track.interval, quality: quality)
        let (finalURL, response) = try await downloadFile(
            request: request,
            to: destination,
            expectedBytes: expected,
            trackID: track.id
        )
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            try? fileManager.removeItem(at: finalURL)
            throw AppError.message("下载失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）")
        }
        let attributes = try? fileManager.attributesOfItem(atPath: finalURL.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        // 明显不是音频的响应（错误页/空文件）直接判失败
        guard size > 100_000 else {
            try? fileManager.removeItem(at: finalURL)
            throw AppError.message("下载内容异常，请稍后重试")
        }

        var coverFileName: String?
        let coverSource: URL?
        if let imageURL = track.imageURL {
            coverSource = imageURL
        } else {
            coverSource = await CoverService.shared.coverURL(for: track)
        }
        if let coverURL = coverSource {
            if let (data, _) = try? await URLSession.shared.data(from: coverURL), !data.isEmpty {
                let name = "\(safeID).jpg"
                try? data.write(to: directory.appendingPathComponent(name), options: [.atomic])
                coverFileName = name
            }
        }

        for old in records where matches(old, track) {
            try? fileManager.removeItem(at: fileURL(old))
            if let oldCover = old.coverFileName {
                try? fileManager.removeItem(at: directory.appendingPathComponent(oldCover))
            }
        }
        var record = DownloadRecord(
            id: track.id,
            platform: track.platform,
            songmid: track.songmid,
            name: track.name,
            singer: track.singer,
            albumName: track.albumName,
            albumId: track.albumId,
            interval: track.interval,
            quality: quality.rawValue,
            fileName: fileName,
            coverFileName: coverFileName,
            fileSize: size,
            downloadedAt: Date(),
            metadataEmbedded: false
        )
        record.metadataEmbedded = await embedMetadata(for: record, track: track, source: source)
        if record.metadataEmbedded == true,
           let attributes = try? fileManager.attributesOfItem(atPath: destination.path),
           let newSize = (attributes[.size] as? NSNumber)?.int64Value {
            record.fileSize = newSize
        }
        records.removeAll { matches($0, track) }
        records.insert(record, at: 0)
        save()
    }

    /// 用 downloadTask + delegate 拿到进度，返回落盘位置与响应
    @MainActor
    private func downloadFile(
        request: URLRequest,
        to destination: URL,
        expectedBytes: Int64,
        trackID: String
    ) async throws -> (URL, URLResponse?) {
        try await withCheckedThrowingContinuation { continuation in
            var sessionHolder: URLSession?
            let delegate = DownloadProgressDelegate(
                destination: destination,
                expectedBytes: expectedBytes,
                onProgress: { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.currentTrack?.id == trackID else { return }
                        let now = Date()
                        if value < 1, now.timeIntervalSince(self.lastProgressPublish) < 0.2 { return }
                        self.lastProgressPublish = now
                        self.currentProgress = value
                    }
                },
                onComplete: { [weak self] result in
                    sessionHolder?.finishTasksAndInvalidate()
                    self?.activeSession = nil
                    self?.activeTask = nil
                    switch result {
                    case .success(let payload):
                        continuation.resume(returning: payload)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
            )
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            sessionHolder = session
            self.activeSession = session
            // 不能用带 completionHandler 的版本：那样不会回调 delegate 的 didFinishDownloadingTo
            let task = session.downloadTask(with: request)
            self.activeTask = task
            task.resume()
        }
    }

    private func appendHistory(track: MusicTrack, success: Bool, message: String?) {
        var payloadJSON: String?
        if let data = try? JSONSerialization.data(withJSONObject: track.payload),
           let text = String(data: data, encoding: .utf8) {
            payloadJSON = text
        }
        let entry = DownloadHistoryEntry(
            id: UUID().uuidString,
            trackID: track.id,
            name: track.name,
            singer: track.singer,
            albumName: track.albumName,
            platform: track.platform.rawValue,
            songmid: track.songmid,
            payloadJSON: payloadJSON,
            success: success,
            message: message,
            date: Date()
        )
        history.insert(entry, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
        saveHistory()
    }

    func clearHistory() {
        history.removeAll()
        saveHistory()
    }

    private func saveHistory() {
        guard let data = try? JSONEncoder().encode(history) else { return }
        try? data.write(to: historyURL, options: [.atomic])
    }

    private func deleteFiles(for record: DownloadRecord) {
        try? fileManager.removeItem(at: fileURL(record))
        if let cover = record.coverFileName {
            try? fileManager.removeItem(at: directory.appendingPathComponent(cover))
        }
    }

    func remove(_ record: DownloadRecord) {
        deleteFiles(for: record)
        records.removeAll { $0.id == record.id }
        save()
    }

    func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let targets = records.filter { ids.contains($0.id) }
        targets.forEach { deleteFiles(for: $0) }
        records.removeAll { ids.contains($0.id) }
        save()
    }

    func removeAll() {
        records.forEach { deleteFiles(for: $0) }
        records.removeAll()
        save()
    }

    func remove(at offsets: IndexSet) {
        let ids = Set(offsets.compactMap { records.indices.contains($0) ? records[$0].id : nil })
        remove(ids: ids)
    }

    func dismissError() { errorMessage = nil }

    private func load() {
        guard let data = try? Data(contentsOf: metadataURL) else { return }
        do {
            let decoded = try JSONDecoder().decode([DownloadRecord].self, from: data)
            records = decoded.filter { fileManager.fileExists(atPath: fileURL($0).path) }
        } catch {
            DebugLog.write("[DL] load metadata failed \(error.localizedDescription)")
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(records)
            try data.write(to: metadataURL, options: [.atomic])
        } catch {
            DebugLog.write("[DL] save metadata failed \(error.localizedDescription)")
        }
    }

    /// 同一首歌：歌名 + 歌手 + 专辑都一致（不同人翻唱 / 不同专辑不算同一首）
    static func isSameSong(_ track: MusicTrack, name: String, singer: String, album: String) -> Bool {
        func norm(_ text: String) -> String {
            let allowed = CharacterSet.alphanumerics
            return String(text.lowercased().unicodeScalars.filter { allowed.contains($0) })
        }
        return norm(track.name) == norm(name)
            && norm(track.singer) == norm(singer)
            && norm(track.albumName) == norm(album)
    }

    /// 用时长 × 码率粗略估算文件大小，给没有 Content-Length 的下载做进度用
    static func expectedBytes(interval: String, quality: AudioQuality) -> Int64 {
        let parts = interval.split(separator: ":").compactMap { Int($0) }
        let seconds: Int
        switch parts.count {
        case 3: seconds = parts[0] * 3600 + parts[1] * 60 + parts[2]
        case 2: seconds = parts[0] * 60 + parts[1]
        case 1: seconds = parts[0]
        default: seconds = 0
        }
        guard seconds > 0 else { return 0 }
        let kbps: Double
        switch quality {
        case .k128: kbps = 128
        case .k320: kbps = 320
        case .flac: kbps = 900
        case .flac24bit: kbps = 2300
        }
        return Int64(Double(seconds) * kbps * 1000 / 8)
    }

    private static func safeFileComponent(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "_")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? UUID().uuidString : String(trimmed.prefix(120))
    }

    private static func fileExtension(for url: URL, mimeType: String?) -> String {
        let pathExtension = url.pathExtension.lowercased()
        if ["mp3", "flac", "m4a", "aac"].contains(pathExtension) { return pathExtension }
        if let mimeType {
            if mimeType.contains("flac") { return "flac" }
            if mimeType.contains("mpeg") || mimeType.contains("mp3") { return "mp3" }
            if mimeType.contains("mp4") || mimeType.contains("aac") { return "m4a" }
        }
        return "mp3"
    }
}


// MARK: - In-memory URL cache

@MainActor
final class MusicURLCache {
    static let shared = MusicURLCache()

    private var storage: [String: String] = [:]
    private var order: [String] = []
    private let limit = 200

    var count: Int { storage.count }

    func value(for key: String) -> String? {
        guard let value = storage[key] else { return nil }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
        return value
    }

    func set(_ value: String, for key: String) {
        storage[key] = value
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
        order.append(key)
        while order.count > limit {
            let old = order.removeFirst()
            storage.removeValue(forKey: old)
        }
    }

    func clear() {
        storage.removeAll()
        order.removeAll()
    }
}


// MARK: - Custom playlists

struct SavedTrack: Codable, Identifiable {
    var id: String
    var platform: MusicPlatform
    var songmid: String
    var name: String
    var singer: String
    var albumName: String
    var albumId: String
    var interval: String
    var imageURLString: String?
    var payloadJSON: String
    /// 歌曲加入歌单的时间；旧数据没有该字段时回退到歌单 updatedAt。
    var addedAt: Date? = nil

    init(track: MusicTrack) {
        id = track.id
        platform = track.platform
        songmid = track.songmid
        name = track.name
        singer = track.singer
        albumName = track.albumName
        albumId = track.albumId
        interval = track.interval
        imageURLString = track.imageURL?.absoluteString
        addedAt = Date()
        if let data = try? JSONSerialization.data(withJSONObject: track.payload),
           let text = String(data: data, encoding: .utf8) {
            payloadJSON = text
        } else {
            payloadJSON = "{}"
        }
    }

    var payloadDictionary: [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(payloadJSON.utf8))) as? [String: Any] ?? [:]
    }

    var musicTrack: MusicTrack {
        var payload = payloadDictionary
        let meta = payload["meta"] as? [String: Any] ?? [:]
        payload["source"] = platform.rawValue
        payload["songmid"] = songmid
        payload["name"] = name
        payload["singer"] = singer
        if (payload["albumName"] as? String ?? "").isEmpty {
            payload["albumName"] = albumName.isEmpty ? (meta["albumName"] ?? "") : albumName
        }
        if (payload["albumId"] as? String ?? "").isEmpty, let albumId = meta["albumId"] {
            payload["albumId"] = albumId
        }
        if (payload["interval"] as? String ?? "").isEmpty { payload["interval"] = interval }
        if (payload["img"] as? String ?? "").isEmpty, let pic = meta["picUrl"] { payload["img"] = pic }
        if payload["types"] == nil, let qualitys = meta["qualitys"] { payload["types"] = qualitys }
        if payload["_types"] == nil, let qualitys = meta["_qualitys"] { payload["_types"] = qualitys }
        if payload["types"] == nil { payload["types"] = [["type": "128k", "size": ""]] }
        if payload["_types"] == nil { payload["_types"] = ["128k": ["size": ""]] }
        if payload["hash"] == nil, let hash = meta["hash"] { payload["hash"] = hash }
        if payload["strMediaMid"] == nil, let mediaMid = meta["strMediaMid"] { payload["strMediaMid"] = mediaMid }
        let imageText = imageURLString ?? (payload["img"] as? String) ?? ""
        return MusicTrack(
            platform: platform,
            songmid: songmid,
            name: name,
            singer: singer,
            albumName: albumName,
            albumId: albumId,
            interval: interval,
            imageURL: URL(string: imageText),
            payload: payload
        )
    }
}

struct UserPlaylist: Codable, Identifiable {
    var id: String
    var name: String
    var tracks: [SavedTrack]
    var createdAt: Date
    var updatedAt: Date
}

@MainActor
final class PlaylistStore: ObservableObject {
    @Published private(set) var playlists: [UserPlaylist] = []

    private let directory: URL
    private let fileURL: URL
    private let fileManager = FileManager.default

    init() {
        directory = AppStoragePaths.directory(named: "LXMusicPlaylists", fileManager: fileManager)
        fileURL = directory.appendingPathComponent("playlists.json")
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: fileURL) {
            do {
                playlists = try JSONDecoder().decode([UserPlaylist].self, from: data)
            } catch {
                DebugLog.write("[PLAYLIST] load failed \(error.localizedDescription)")
            }
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["LX_AUTO_SEED_MG"] == "1",
           !playlists.contains(where: { $0.name == "MG回退测试" }) {
            let track = MusicTrack(
                platform: .mg,
                songmid: "1140505222",
                name: "圣诞星",
                singer: "周杰伦",
                albumName: "圣诞星",
                albumId: "1140505221",
                interval: "03:30",
                imageURL: nil,
                payload: [
                    "source": "mg", "songmid": "1140505222", "name": "圣诞星",
                    "singer": "周杰伦", "albumName": "圣诞星", "albumId": "1140505221",
                    "interval": "03:30", "copyrightId": "60054704965",
                    "types": [["type": "128k", "size": ""]],
                    "_types": ["128k": ["size": ""]], "typeUrl": [String: Any](),
                    "meta": ["songId": "1140505222", "albumName": "圣诞星", "copyrightId": "60054704965"],
                ]
            )
            let playlist = create(name: "MG回退测试")
            add(track, to: playlist.id)
        }
        if ProcessInfo.processInfo.environment["LX_AUTO_SEED_PLAYLIST"] == "1", playlists.isEmpty {
            let track = MusicTrack(
                platform: .kw,
                songmid: "118990",
                name: "发如雪",
                singer: "周杰伦",
                albumName: "十一月的萧邦",
                albumId: "14466",
                interval: "04:59",
                imageURL: nil,
                payload: [
                    "source": "kw", "songmid": "118990", "name": "发如雪",
                    "singer": "周杰伦", "albumName": "十一月的萧邦", "albumId": "14466",
                    "interval": "04:59", "types": [["type": "128k"]],
                    "_types": ["128k": [String: Any]()], "typeUrl": [String: Any](),
                ]
            )
            let playlist = create(name: "测试歌单")
            add(track, to: playlist.id)
        }
        if ProcessInfo.processInfo.environment["LX_AUTO_SEED_TWO"] == "1", playlists.isEmpty {
            func make(_ songmid: String, _ singer: String) -> MusicTrack {
                MusicTrack(
                    platform: .kw, songmid: songmid, name: "一路向北", singer: singer,
                    albumName: "测试专辑", albumId: "1", interval: "04:55", imageURL: nil,
                    payload: [
                        "source": "kw", "songmid": songmid, "name": "一路向北", "singer": singer,
                        "albumName": "测试专辑", "albumId": "1", "interval": "04:55",
                        "types": [["type": "128k"]], "_types": ["128k": [String: Any]()],
                        "typeUrl": [String: Any](),
                    ]
                )
            }
            let playlist = create(name: "双版本歌单")
            add(make("228908", "周杰伦"), to: playlist.id)
            add(make("999001", "香香"), to: playlist.id)
        }
        #endif
    }

    func playlist(id: String) -> UserPlaylist? {
        playlists.first { $0.id == id }
    }

    @discardableResult
    func create(name: String) -> UserPlaylist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let playlist = UserPlaylist(
            id: UUID().uuidString,
            name: trimmed.isEmpty ? "新建歌单" : trimmed,
            tracks: [],
            createdAt: Date(),
            updatedAt: Date()
        )
        // 新歌单默认排在最前面。
        playlists.insert(playlist, at: 0)
        save()
        return playlist
    }

    func rename(_ id: String, name: String) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        playlists[index].name = trimmed
        playlists[index].updatedAt = Date()
        save()
    }

    func delete(_ id: String) {
        playlists.removeAll { $0.id == id }
        save()
    }

    func remove(at offsets: IndexSet) {
        let targets = Set(offsets.compactMap { playlists.indices.contains($0) ? playlists[$0].id : nil })
        guard !targets.isEmpty else { return }
        playlists.removeAll { targets.contains($0.id) }
        save()
    }

    /// 返回是否真正新增；已存在时返回 false，方便界面给出准确提示。
    @discardableResult
    func add(_ track: MusicTrack, to playlistID: String) -> Bool {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return false }
        guard !playlists[index].tracks.contains(where: { $0.id == track.id }) else { return false }
        var saved = SavedTrack(track: track)
        saved.addedAt = Date()
        // 新添加的歌曲默认排到歌单顶部。
        playlists[index].tracks.insert(saved, at: 0)
        playlists[index].updatedAt = Date()
        save()
        return true
    }

    /// 批量添加（收藏榜单 / 搜索歌单）：保持传入顺序整体插入顶部。
    func add(_ tracks: [MusicTrack], to playlistID: String) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let existing = Set(playlists[index].tracks.map(\.id))
        var seen = existing
        let now = Date()
        var inserted: [SavedTrack] = []
        for (offset, track) in tracks.enumerated() where !seen.contains(track.id) {
            seen.insert(track.id)
            var saved = SavedTrack(track: track)
            // 让第一首保持最新的 addedAt，后续依次稍早，Library 的“最近添加”也能保持顺序。
            saved.addedAt = now.addingTimeInterval(-Double(offset) * 0.001)
            inserted.append(saved)
        }
        guard !inserted.isEmpty else { return }
        playlists[index].tracks.insert(contentsOf: inserted, at: 0)
        playlists[index].updatedAt = now
        save()
    }

    func removeTrack(_ trackID: String, from playlistID: String) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[index].tracks.removeAll { $0.id == trackID }
        playlists[index].updatedAt = Date()
        save()
    }

    func replaceAll(_ newPlaylists: [UserPlaylist]) {
        playlists = newPlaylists
        save()
    }

    func tracks(in playlist: UserPlaylist) -> [MusicTrack] {
        playlist.tracks.map(\.musicTrack)
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(playlists)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            DebugLog.write("[PLAYLIST] save failed \(error.localizedDescription)")
        }
    }
}

// MARK: - Favorite songs

/// 播放页星标收藏的歌曲；与自定义歌单分开持久化，只由播放页星标按钮写入。
@MainActor
final class FavoriteStore: ObservableObject {
    @Published private(set) var tracks: [SavedTrack] = []

    private let directory: URL
    private let fileURL: URL
    private let fileManager = FileManager.default

    init() {
        directory = AppStoragePaths.directory(named: "LXMusicFavorites", fileManager: fileManager)
        fileURL = directory.appendingPathComponent("favorites.json")
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: fileURL) {
            do {
                tracks = try JSONDecoder().decode([SavedTrack].self, from: data)
            } catch {
                DebugLog.write("[FAVORITE] load failed \(error.localizedDescription)")
            }
        }
    }

    func isFavorite(_ track: MusicTrack) -> Bool {
        tracks.contains { sameSong($0, track: track) }
    }

    func toggle(_ track: MusicTrack) {
        if let index = tracks.firstIndex(where: { sameSong($0, track: track) }) {
            tracks.remove(at: index)
        } else {
            tracks.insert(SavedTrack(track: track), at: 0)
        }
        save()
    }

    func remove(_ id: String) {
        tracks.removeAll { $0.id == id }
        save()
    }

    private func sameSong(_ saved: SavedTrack, track: MusicTrack) -> Bool {
        saved.id == track.id || (saved.platform == track.platform && saved.songmid == track.songmid)
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(tracks)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            DebugLog.write("[FAVORITE] save failed \(error.localizedDescription)")
        }
    }
}

// MARK: - LX sync server (v4, playlists)

private struct LXSyncKeyInfo: Codable {
    var clientId: String
    var key: String
    var serverName: String
}

private enum SyncMode {
    case pull
    case push
    case merge

    var clientMode: String {
        switch self {
        // LX 客户端视角：remote 是云端/服务端，local 是本机。
        // 云端完整数据覆盖本机，服务端回传云端歌单。
        case .pull: return "overwrite_remote_local_full"
        // 本机完整数据覆盖云端，服务端不返回列表数据。
        case .push: return "overwrite_local_remote_full"
        // 云端执行合并，合并结果回传给本机。
        case .merge: return "merge_remote_local"
        }
    }
}

private enum SyncCrypto {
    static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func aesKey(password: String) -> Data {
        let hex = md5Hex(password)
        return Data(String(hex.prefix(16)).utf8)
    }

    static func aesECB(_ data: Data, key: Data, decrypt: Bool = false) -> Data? {
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let outputCount = output.count
        var moved = 0
        let options = CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding)
        let status = data.withUnsafeBytes { dataPtr in
            key.withUnsafeBytes { keyPtr in
                output.withUnsafeMutableBytes { outPtr in
                    CCCrypt(
                        CCOperation(decrypt ? kCCDecrypt : kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        options,
                        keyPtr.baseAddress,
                        key.count,
                        nil,
                        dataPtr.baseAddress,
                        data.count,
                        outPtr.baseAddress,
                        outputCount,
                        &moved
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return output.prefix(moved)
    }

    static func makeRSAKeyPair() -> (publicKeyBase64: String, privateKey: SecKey)? {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false],
        ]
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let pkcs1 = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else { return nil }
        // 2048-bit RSA SPKI header
        let header = Data([
            0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86,
            0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x0f, 0x00,
        ])
        return ((header + pkcs1).base64EncodedString(), privateKey)
    }

    static func rsaDecrypt(_ data: Data, privateKey: SecKey) -> Data? {
        var error: Unmanaged<CFError>?
        return SecKeyCreateDecryptedData(privateKey, .rsaEncryptionOAEPSHA1, data as CFData, &error) as Data?
    }
}

private enum Gzip {
    static func compress(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= Int(UInt32.max) else { return nil }
        var stream = z_stream()
        var status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            16 + MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 32768)
        let bufferCount = buffer.count
        data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            repeat {
                let written = buffer.withUnsafeMutableBytes { ptr -> Int in
                    stream.next_out = ptr.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(bufferCount)
                    status = deflate(&stream, Z_FINISH)
                    return bufferCount - Int(stream.avail_out)
                }
                if written > 0 { output.append(buffer, count: written) }
            } while status == Z_OK
        }
        return status == Z_STREAM_END ? output : nil
    }

    static func decompress(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= Int(UInt32.max) else { return nil }
        var stream = z_stream()
        var status = inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 32768)
        let bufferCount = buffer.count
        data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            repeat {
                let written = buffer.withUnsafeMutableBytes { ptr -> Int in
                    stream.next_out = ptr.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(bufferCount)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return bufferCount - Int(stream.avail_out)
                }
                if written > 0 { output.append(buffer, count: written) }
            } while status == Z_OK
        }
        return status == Z_STREAM_END ? output : nil
    }
}

private enum LXSyncError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

private final class LXSyncClient {
    private let baseURL: URL
    private let password: String
    private let mode: SyncMode
    private let localData: [String: Any]
    private let session: URLSession
    private var receivedData: [String: Any]?
    private var finished = false

    init(serverURL: String, password: String, mode: SyncMode, localData: [String: Any]) throws {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw LXSyncError.message("请填写 http(s) 同步服务器地址")
        }
        baseURL = url
        self.password = password
        self.mode = mode
        self.localData = localData
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)
    }

    func run() async throws -> [String: Any]? {
        let keyInfo = try await authenticate()
        try await connectAndSync(keyInfo: keyInfo)
        return receivedData
    }

    private func authenticate() async throws -> LXSyncKeyInfo {
        let hello = try await http(path: "/hello")
        guard hello.hasPrefix("Hello~::^-^::~") else {
            throw LXSyncError.message("不是 LX 同步服务器")
        }
        let idText = try await http(path: "/id")
        guard idText.hasPrefix("OjppZDo6") else {
            throw LXSyncError.message("无法获取同步服务器 ID")
        }
        guard let pair = SyncCrypto.makeRSAKeyPair() else {
            throw LXSyncError.message("无法生成 RSA 密钥")
        }
        let key = SyncCrypto.aesKey(password: password)
        let message = "lx-music auth::\n\(pair.publicKeyBase64)\nSONORA iOS\nlx_music_mobile"
        guard let encrypted = SyncCrypto.aesECB(Data(message.utf8), key: key),
              let response = try? await http(path: "/ah", method: "POST", headers: ["m": encrypted.base64EncodedString()]),
              let responseData = Data(base64Encoded: response) else {
            throw LXSyncError.message("同步服务器认证失败")
        }
        guard let decrypted = SyncCrypto.rsaDecrypt(responseData, privateKey: pair.privateKey),
              let info = try? JSONDecoder().decode(LXSyncKeyInfo.self, from: decrypted) else {
            throw LXSyncError.message("同步服务器认证失败")
        }
        return info
    }

    private func connectAndSync(keyInfo: LXSyncKeyInfo) async throws {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        var path = components?.path ?? ""
        if path.hasSuffix("/") { path.removeLast() }
        components?.path = path + "/socket"
        guard let key = Data(base64Encoded: keyInfo.key),
              let tokenData = SyncCrypto.aesECB(Data("lx-music connect".utf8), key: key) else {
            throw LXSyncError.message("同步连接密钥无效")
        }
        let encodedClient = keyInfo.clientId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let encodedToken = tokenData.base64EncodedString().addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        components?.percentEncodedQuery = "i=\(encodedClient)&t=\(encodedToken)"
        guard let url = components?.url else { throw LXSyncError.message("同步连接地址无效") }
        let socket = session.webSocketTask(with: url)
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }

        let deadline = Date().addingTimeInterval(25)
        while !finished && Date() < deadline {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                throw LXSyncError.message("同步连接失败：\(error.localizedDescription)")
            }
            let text: String
            switch message {
            case .string(let value): text = value
            case .data(let data): text = String(data: data, encoding: .utf8) ?? ""
            @unknown default: continue
            }
            if text == "ping" || text.isEmpty { continue }
            var payloadText = text
            if text.hasPrefix("cg_") {
                guard let compressed = Data(base64Encoded: String(text.dropFirst(3))),
                      let decompressed = Gzip.decompress(compressed),
                      let decoded = String(data: decompressed, encoding: .utf8) else { continue }
                payloadText = decoded
            }
            guard let data = payloadText.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if try await handle(object, socket: socket) { break }
        }
        if !finished {
            throw LXSyncError.message("同步超时")
        }
    }

    private func handle(_ object: [String: Any], socket: URLSessionWebSocketTask) async throws -> Bool {
        guard let name = object["name"] as? String,
              let path = object["path"] as? [String], !path.isEmpty else { return false }
        let action = path.joined(separator: ".")
        let arguments = object["data"] as? [Any] ?? []
        var result: Any = NSNull()
        switch action {
        case "getEnabledFeatures":
            // 对齐 LX desktop：list 能力版本为 1，返回对象并明确启用快照同步。
            let supported = arguments.count > 1 ? arguments[1] as? [String: Any] : nil
            let listVersion = (supported?["list"] as? NSNumber)?.intValue ?? 1
            if listVersion == 1 {
                result = ["list": ["skipSnapshot": false]]
            } else {
                result = [:]
            }
        case "list_sync_get_md5":
            result = SyncCrypto.md5Hex(canonicalJSONString(localData))
        case "list_sync_get_sync_mode":
            result = mode.clientMode
        case "list_sync_get_list_data":
            result = localData
        case "list_sync_set_list_data":
            if let data = arguments.first as? [String: Any] {
                receivedData = data
            }
            result = NSNull()
        case "list_sync_finished":
            result = NSNull()
        case "finished":
            finished = true
            result = NSNull()
        case "onListSyncAction":
            if let actionData = arguments.first as? [String: Any],
               (actionData["action"] as? String) == "list_data_overwrite",
               let data = actionData["data"] as? [String: Any] {
                receivedData = data
            }
            result = NSNull()
        default:
            result = NSNull()
        }
        let response: [String: Any] = ["name": name, "error": NSNull(), "data": result]
        guard let responseData = try? JSONSerialization.data(withJSONObject: response),
              let text = String(data: responseData, encoding: .utf8) else { return false }
        // 对齐 LX encodeData：超过 1KB 的消息 gzip 后以 cg_ 前缀发送。
        let outgoing: String
        if text.utf8.count > 1024,
           let compressed = Gzip.compress(Data(text.utf8)) {
            outgoing = "cg_" + compressed.base64EncodedString()
        } else {
            outgoing = text
        }
        try await socket.send(.string(outgoing))
        return finished
    }

    private func http(path: String, method: String = "GET", headers: [String: String] = [:]) async throws -> String {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        var prefix = components?.path ?? ""
        if prefix.hasSuffix("/") { prefix.removeLast() }
        components?.path = prefix + path
        guard let url = components?.url else { throw LXSyncError.message("同步地址无效") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw LXSyncError.message("同步服务器返回 HTTP \(code)")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

}

/// 轻量 Keychain 封装：同步密码优先放 Keychain；无签名模拟器等 Keychain 不可用环境回退到 UserDefaults。
enum KeychainStore {
    private static let service = "com.owen.SONORA.sync"

    private static func fallbackKey(_ key: String) -> String {
        "lx.keychain.fallback.\(key)"
    }

    static func string(forKey key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data,
           let value = String(data: data, encoding: .utf8) {
            return value
        }
        #if targetEnvironment(simulator)
        return UserDefaults.standard.string(forKey: fallbackKey(key))
        #else
        return nil
        #endif
    }

    @discardableResult
    static func set(_ value: String, forKey key: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if value.isEmpty {
            SecItemDelete(base as CFDictionary)
            UserDefaults.standard.removeObject(forKey: fallbackKey(key))
            return true
        }
        let data = Data(value.utf8)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        var stored = updateStatus == errSecSuccess
        if updateStatus == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            stored = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        if stored {
            UserDefaults.standard.removeObject(forKey: fallbackKey(key))
            return true
        }
        // 仅模拟器允许回退：无签名模拟器可能返回 errSecMissingEntitlement。
        // 真机不把密码明文写入 UserDefaults，Keychain 失败时让用户重新输入。
        #if targetEnvironment(simulator)
        UserDefaults.standard.set(value, forKey: fallbackKey(key))
        #else
        DebugLog.write("[KEYCHAIN] store failed")
        #endif
        return false
    }
}

enum SyncConflictChoice {
    case useLocal
    case useRemote
}

struct SyncConflict: Equatable {
    let localPlaylists: Int
    let localTracks: Int
    let remotePlaylists: Int
    let remoteTracks: Int
}

@MainActor
final class LXSyncManager: ObservableObject {
    @Published var serverURL: String {
        didSet { UserDefaults.standard.set(serverURL, forKey: "lx.sync.serverURL") }
    }
    @Published var password = "" {
        didSet {
            guard password != oldValue else { return }
            KeychainStore.set(password, forKey: "lx.sync.password")
        }
    }
    @Published var status = ""
    @Published var errorMessage: String?
    @Published private(set) var isSyncing = false
    @Published private(set) var pendingConflict: SyncConflict?
    private var pendingRemoteData: [String: Any]?
    private var pendingLocalData: [String: Any]?

    init() {
        serverURL = UserDefaults.standard.string(forKey: "lx.sync.serverURL") ?? ""
        password = KeychainStore.string(forKey: "lx.sync.password") ?? ""
    }

    func pull(store: PlaylistStore) async {
        await sync(store: store, mode: .pull)
    }

    func push(store: PlaylistStore) async {
        await sync(store: store, mode: .push)
    }

    /// 一键同步：先只读拉取云端数据并与本机比较；一致则直接结束，
    /// 不一致则交给用户选择“覆盖云端”或“覆盖本地”，选择后再执行对应同步。
    func startSync(store: PlaylistStore) async {
        guard !isSyncing else { return }
        guard !password.isEmpty else {
            errorMessage = "请填写同步服务器密码"
            return
        }
        pendingConflict = nil
        pendingRemoteData = nil
        pendingLocalData = nil
        isSyncing = true
        status = "连接同步服务器…"
        defer { isSyncing = false }
        do {
            let localData = localListData(store: store)
            let pullClient = try LXSyncClient(
                serverURL: serverURL,
                password: password,
                mode: .pull,
                localData: localData
            )
            let remote = try await pullClient.run()

            guard let remote else {
                if store.playlists.isEmpty {
                    status = "云端没有歌单数据，本机保持为空"
                } else {
                    status = "云端没有返回歌单数据"
                }
                return
            }

            if isSameListData(localData, remote) {
                status = "本地与云端一致，无需同步"
                return
            }

            let localTracks = store.playlists.reduce(0) { $0 + $1.tracks.count }
            let remoteCounts = counts(from: remote)
            pendingLocalData = localData
            pendingRemoteData = remote
            pendingConflict = SyncConflict(
                localPlaylists: store.playlists.count,
                localTracks: localTracks,
                remotePlaylists: remoteCounts.playlists,
                remoteTracks: remoteCounts.tracks
            )
            status = "检测到本地与云端不一致，请选择同步方式"
        } catch {
            status = ""
            errorMessage = error.localizedDescription
        }
    }

    /// 处理同步冲突：useLocal 覆盖云端，useRemote 覆盖本地。
    func resolveConflict(_ choice: SyncConflictChoice, store: PlaylistStore) async {
        guard !isSyncing else { return }
        guard let remote = pendingRemoteData else {
            pendingConflict = nil
            return
        }
        let localData = pendingLocalData ?? localListData(store: store)
        pendingConflict = nil
        pendingRemoteData = nil
        pendingLocalData = nil
        isSyncing = true
        defer { isSyncing = false }
        do {
            switch choice {
            case .useLocal:
                status = "正在用本机歌单覆盖云端…"
                let pushClient = try LXSyncClient(
                    serverURL: serverURL,
                    password: password,
                    mode: .push,
                    localData: localData
                )
                _ = try await pushClient.run()
                status = "已用本机歌单覆盖云端（\(store.playlists.count) 个）"
            case .useRemote:
                status = "正在用云端歌单覆盖本机…"
                applyRemote(remote, store: store)
                status = "已用云端歌单覆盖本机（\(store.playlists.count) 个）"
            }
        } catch {
            status = ""
            errorMessage = error.localizedDescription
        }
    }

    func cancelConflict() {
        pendingConflict = nil
        pendingRemoteData = nil
        pendingLocalData = nil
        if !isSyncing { status = "已取消同步" }
    }

    private func isSameListData(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        canonicalJSONString(lhs) == canonicalJSONString(rhs)
    }

    private func counts(from data: [String: Any]) -> (playlists: Int, tracks: Int) {
        let userList = data["userList"] as? [[String: Any]] ?? []
        let tracks = userList.reduce(0) { total, item in
            total + ((item["list"] as? [[String: Any]])?.count ?? 0)
        }
        return (userList.count, tracks)
    }

    func dismissError() { errorMessage = nil }

    private func sync(store: PlaylistStore, mode: SyncMode) async {
        guard !isSyncing else { return }
        guard !password.isEmpty else {
            errorMessage = "请填写同步服务器密码"
            return
        }
        isSyncing = true
        status = "连接同步服务器…"
        defer { isSyncing = false }
        do {
            let client = try LXSyncClient(
                serverURL: serverURL,
                password: password,
                mode: mode,
                localData: localListData(store: store)
            )
            let remote = try await client.run()
            switch mode {
            case .pull:
                if let remote {
                    applyRemote(remote, store: store)
                    status = "已从服务器同步歌单（\(store.playlists.count) 个）"
                } else {
                    status = "服务器没有歌单数据，本机保持不变"
                }
            case .push:
                status = "已上传本机歌单（\(store.playlists.count) 个）"
            case .merge:
                if let remote {
                    applyRemote(remote, store: store)
                    status = "已同步歌单（\(store.playlists.count) 个）"
                } else if store.playlists.isEmpty {
                    status = "服务器没有歌单数据，本机保持为空"
                } else {
                    status = "已上传本机歌单（\(store.playlists.count) 个）"
                }
            }
        } catch {
            status = ""
            errorMessage = error.localizedDescription
        }
    }

    private func localListData(store: PlaylistStore) -> [String: Any] {
        let defaults = storedExtras("lx.sync.defaultList")
        let love = storedExtras("lx.sync.loveList")
        var userList: [[String: Any]] = []
        for playlist in store.playlists {
            var tracks: [[String: Any]] = []
            for saved in playlist.tracks {
                let payload = saved.payloadDictionary
                var meta = payload["meta"] as? [String: Any] ?? [:]
                if meta["songId"] == nil { meta["songId"] = saved.songmid }
                if meta["albumName"] == nil { meta["albumName"] = saved.albumName }
                if meta["albumId"] == nil { meta["albumId"] = saved.albumId }
                if meta["picUrl"] == nil, let image = saved.imageURLString { meta["picUrl"] = image }
                if meta["qualitys"] == nil, let types = payload["types"] { meta["qualitys"] = types }
                if meta["_qualitys"] == nil, let types = payload["_types"] { meta["_qualitys"] = types }
                if meta["qualitys"] == nil { meta["qualitys"] = [["type": "128k", "size": ""]] }
                if meta["_qualitys"] == nil { meta["_qualitys"] = ["128k": ["size": ""]] }
                if saved.platform == .kg, meta["hash"] == nil, let hash = payload["hash"] { meta["hash"] = hash }
                if saved.platform == .tx, meta["strMediaMid"] == nil, let mediaMid = payload["strMediaMid"] { meta["strMediaMid"] = mediaMid }
                let trackID = saved.id.isEmpty ? "\(saved.platform.rawValue)_\(saved.songmid)" : saved.id
                tracks.append([
                    "id": trackID,
                    "name": saved.name,
                    "singer": saved.singer,
                    "source": saved.platform.rawValue,
                    "interval": saved.interval,
                    "meta": meta,
                ])
            }
            userList.append([
                "id": playlist.id,
                "name": playlist.name,
                "locationUpdateTime": Int(playlist.updatedAt.timeIntervalSince1970 * 1000),
                "list": tracks,
            ])
        }
        return [
            "defaultList": defaults,
            "loveList": love,
            "userList": userList,
        ]
    }

    private func applyRemote(_ data: [String: Any], store: PlaylistStore) {
        saveExtras(data["defaultList"], key: "lx.sync.defaultList")
        saveExtras(data["loveList"], key: "lx.sync.loveList")
        guard let userList = data["userList"] as? [[String: Any]] else { return }
        var playlists: [UserPlaylist] = []
        var seenIDs = Set<String>()
        var restoredTracks = 0
        for item in userList {
            guard let name = item["name"] as? String, !name.isEmpty,
                  let list = item["list"] as? [[String: Any]] else { continue }
            var id = stringValue(item["id"])
            if id.isEmpty || seenIDs.contains(id) { id = UUID().uuidString }
            seenIDs.insert(id)
            let updatedAt: Date
            if let time = item["locationUpdateTime"] as? NSNumber {
                updatedAt = Date(timeIntervalSince1970: time.doubleValue / 1000)
            } else {
                updatedAt = Date()
            }
            let tracks = list.compactMap { SavedTrack(remote: $0) }
            restoredTracks += tracks.count
            playlists.append(UserPlaylist(
                id: id.isEmpty ? UUID().uuidString : id,
                name: name,
                tracks: tracks,
                createdAt: updatedAt,
                updatedAt: updatedAt
            ))
        }
        store.replaceAll(playlists)
        DebugLog.write("[SYNC] pulled playlists=\(playlists.count) tracks=\(restoredTracks)")
    }

    private func storedExtras(_ key: String) -> [[String: Any]] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return array
    }

    private func saveExtras(_ value: Any?, key: String) {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

extension SavedTrack {
    init?(remote: [String: Any]) {
        var source = stringValue(remote["source"]).lowercased()
        if source.isEmpty {
            let rawID = stringValue(remote["id"])
            if let prefix = rawID.split(separator: "_").first { source = String(prefix).lowercased() }
        }
        guard let platform = MusicPlatform(rawValue: source) else { return nil }
        let meta = remote["meta"] as? [String: Any] ?? [:]
        var songmid = stringValue(remote["songmid"])
        if songmid.isEmpty { songmid = stringValue(meta["songId"]) }
        if songmid.isEmpty { songmid = stringValue(meta["hash"]) }
        if songmid.isEmpty {
            let rawID = stringValue(remote["id"])
            if let range = rawID.range(of: "_") { songmid = String(rawID[range.upperBound...]) }
        }
        guard !songmid.isEmpty else { return nil }
        let id = stringValue(remote["id"])
        self.id = id.isEmpty ? "\(platform.rawValue)_\(songmid)" : id
        self.platform = platform
        self.songmid = songmid
        name = stringValue(remote["name"])
        singer = stringValue(remote["singer"])
        albumName = stringValue(meta["albumName"]).isEmpty ? stringValue(remote["albumName"]) : stringValue(meta["albumName"])
        albumId = stringValue(meta["albumId"]).isEmpty ? stringValue(remote["albumId"]) : stringValue(meta["albumId"])
        interval = stringValue(remote["interval"])
        imageURLString = stringValue(meta["picUrl"]).isEmpty ? stringValue(remote["img"]) : stringValue(meta["picUrl"])
        if let data = try? JSONSerialization.data(withJSONObject: remote),
           let text = String(data: data, encoding: .utf8) {
            payloadJSON = text
        } else {
            payloadJSON = "{}"
        }
    }
}

// MARK: - Search scopes

enum SearchScope: String, CaseIterable, Identifiable {
    case songs
    case playlists

    var id: String { rawValue }

    var title: String {
        switch self {
        case .songs: return "单曲"
        case .playlists: return "歌单"
        }
    }
}

struct PlaylistResult: Identifiable, Hashable {
    let id: String
    let name: String
    let author: String
    let coverURL: URL?
    let trackCount: Int
    let platform: MusicPlatform
    let rawID: String
}

struct ArtistResult: Identifiable {
    let id: String
    let name: String
    let imageURL: URL?
    let songCount: Int
    let platform: MusicPlatform
    let rawID: String
}

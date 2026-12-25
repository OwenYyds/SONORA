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

    /// 展示用封面地址：网易云部分接口返回的是原图（实测单张可达数 MB），
    /// 追加 param 让 CDN 返回缩放后的图片，降低流量、解码内存和磁盘缓存占用。
    var displayImageURL: URL? {
        guard let imageURL else { return nil }
        guard platform == .wy,
              var components = URLComponents(url: imageURL, resolvingAgainstBaseURL: false),
              !(components.queryItems ?? []).contains(where: { $0.name == "param" }) else {
            return imageURL
        }
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "param", value: "800y800")]
        return components.url ?? imageURL
    }

    func withImageURL(_ url: URL?) -> MusicTrack {
        var copy = self
        copy.imageURL = url
        return copy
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

/// 跨音源兜底（播放 / 下载）共用的候选匹配与排序规则
enum FallbackTrackMatcher {
    /// 换源优先级：网易云 / QQ 音乐优先，其余排后
    static let platformPriority: [MusicPlatform] = [.wy, .tx, .kg, .kw, .mg]

    static func normalized(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics
        return String(text.lowercased().unicodeScalars.filter { allowed.contains($0) })
    }

    /// 只接受「同一版本」：歌名必须一致或互相包含，且歌手要能对上，
    /// 否则宁可不换源，也不要把 Cover / Live / 翻唱当成原版
    static func rank(_ tracks: [MusicTrack], original: MusicTrack) -> [MusicTrack] {
        let targetName = normalized(original.name)
        let targetSinger = normalized(original.singer)
        guard !targetName.isEmpty else { return [] }

        return tracks.compactMap { candidate -> (MusicTrack, Int)? in
            let name = normalized(candidate.name)
            guard !name.isEmpty else { return nil }

            let singer = normalized(candidate.singer)
            var singerScore = 0
            var singerMatched = false
            if !targetSinger.isEmpty, !singer.isEmpty {
                if singer == targetSinger {
                    singerScore = 30
                    singerMatched = true
                } else if singer.contains(targetSinger) || targetSinger.contains(singer) {
                    singerScore = 15
                    singerMatched = true
                }
            }

            // 原唱已知时，歌手对不上的一律不认，避免把别人的翻唱当成同一首
            if !targetSinger.isEmpty {
                guard singerMatched else { return nil }
            }

            var score = 0
            if name == targetName {
                score += 100
            } else if name.contains(targetName) || targetName.contains(name) {
                score += 40
            } else {
                return nil
            }

            score += singerScore

            let delta = abs(candidate.duration - original.duration)
            if delta > 0, delta <= 5 { score += 10 }
            else if delta > 60 { score -= 10 }

            return (candidate, score)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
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

/// Double → Int 安全转换：非有限值或超出 Int 范围时回退，避免 `Int(Double)` 运行时崩溃。
func safeInt(_ value: Double, fallback: Int = 0) -> Int {
    guard value.isFinite, value > Double(Int.min), value < Double(Int.max) else { return fallback }
    return Int(value)
}

func safeInt(_ value: Any?, fallback: Int = 0) -> Int {
    if let number = value as? NSNumber { return safeInt(number.doubleValue, fallback: fallback) }
    if let text = value as? String {
        guard let parsed = Double(text) else { return fallback }
        return safeInt(parsed, fallback: fallback)
    }
    return fallback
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
    /// 串行队列：后台任务、网络回调、主线程都可能写日志，避免并发 seek/write 互相覆盖
    private static let queue = DispatchQueue(label: "com.owen.SONORA.debuglog", qos: .utility)
    private static let maxBytes = 2 * 1024 * 1024

    static func write(_ text: String) {
        #if DEBUG
        let line = "\(Date().timeIntervalSince1970) \(text)\n"
        queue.async {
            guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let url = directory.appendingPathComponent("lx-debug.log")
            let fm = FileManager.default
            // 日志超过 2MB 时只保留后一半，避免无限增长
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value, size > Int64(maxBytes),
               let data = try? Data(contentsOf: url), data.count > maxBytes / 2 {
                try? data.suffix(maxBytes / 2).write(to: url, options: [.atomic])
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: url, options: [.atomic])
            }
        }
        #endif
    }
}

/// 损坏的持久化文件备份：解码失败时先保留原文件，避免下一次保存直接覆盖导致数据无法找回。
func backupCorruptFile(at url: URL, fileManager: FileManager = .default) {
    guard fileManager.fileExists(atPath: url.path) else { return }
    let backup = url.appendingPathExtension("corrupt")
    try? fileManager.removeItem(at: backup)
    try? fileManager.moveItem(at: url, to: backup)
}

/// 带大小上限的流式 HTTP 读取，避免异常大响应（封面 / 图片）占满内存。
enum LimitedHTTP {
    /// 不使用 URLCache 的会话：封面等图片统一由 CoverDiskCache 管理磁盘缓存，避免同一份数据在系统缓存里再存一遍
    static let ephemeral: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    static func data(_ request: URLRequest, maxBytes: Int, session: URLSession = .shared) async throws -> (Data, URLResponse) {
        var request = request
        if request.timeoutInterval <= 0 { request.timeoutInterval = 15 }
        return try await LimitedHTTPLoader.shared.load(request, maxBytes: maxBytes, session: session)
    }
}

/// 按 URLSession 原始数据块接收响应，超过上限立刻取消任务。
/// `session.bytes(for:)` 只能逐字节异步迭代，4MB~20MB 的封面 / 歌词 / 搜索响应会白白消耗大量 CPU；
/// 这里通过 delegate 直接拿数据块，同时保留 maxBytes 上限与取消语义。
private final class LimitedHTTPLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = LimitedHTTPLoader()

    private final class MirrorEntry {
        weak var original: URLSession?
        let mirror: URLSession

        init(original: URLSession, mirror: URLSession) {
            self.original = original
            self.mirror = mirror
        }
    }

    /// 用引用类型存放累积数据：struct 从字典取出再写回会触发 Data 的写时复制，
    /// 每收到一块数据都整段拷贝一次（O(n²)），引用类型可以让 append 始终原地进行。
    private final class Transfer {
        let maxBytes: Int
        var data = Data()
        var response: URLResponse?
        let continuation: CheckedContinuation<(Data, URLResponse), Error>

        init(maxBytes: Int, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            self.maxBytes = maxBytes
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    /// 以 URLSessionTask 对象地址为键：不同镜像会话的 taskIdentifier 会重复，不能用作键
    private var transfers: [ObjectIdentifier: Transfer] = [:]
    private var mirrors: [ObjectIdentifier: MirrorEntry] = [:]
    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.owen.limitedhttp"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    func load(_ request: URLRequest, maxBytes: Int, session: URLSession) async throws -> (Data, URLResponse) {
        let mirror = mirrorSession(for: session)
        let task = mirror.dataTask(with: request)
        let key = ObjectIdentifier(task)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                lock.lock()
                transfers[key] = Transfer(maxBytes: maxBytes, continuation: continuation)
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// 每个原始 session 对应一个带 delegate 的镜像会话，复用其配置（超时、缓存策略、Cookie 设置）
    private func mirrorSession(for session: URLSession) -> URLSession {
        let key = ObjectIdentifier(session)
        lock.lock()
        defer { lock.unlock() }
        if let entry = mirrors[key], entry.original === session {
            return entry.mirror
        }
        let mirror = URLSession(configuration: session.configuration, delegate: self, delegateQueue: delegateQueue)
        mirrors[key] = MirrorEntry(original: session, mirror: mirror)
        return mirror
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let key = ObjectIdentifier(dataTask)
        var tooLarge = false
        lock.lock()
        if let transfer = transfers[key] {
            if response.expectedContentLength > Int64(transfer.maxBytes) {
                tooLarge = true
            } else {
                transfer.response = response
            }
        }
        lock.unlock()
        if tooLarge {
            fail(key, error: AppError.message("响应内容过大"))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let key = ObjectIdentifier(dataTask)
        var tooLarge = false
        lock.lock()
        if let transfer = transfers[key] {
            if transfer.data.count + data.count > transfer.maxBytes {
                tooLarge = true
            } else {
                if transfer.data.isEmpty {
                    transfer.data.reserveCapacity(min(transfer.maxBytes, 256 * 1024))
                }
                transfer.data.append(data)
            }
        }
        lock.unlock()
        if tooLarge {
            fail(key, error: AppError.message("响应内容过大"))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let key = ObjectIdentifier(task)
        lock.lock()
        let transfer = transfers.removeValue(forKey: key)
        lock.unlock()
        guard let transfer else { return }
        if let error {
            // 与 AsyncBytes 的取消语义保持一致：调用方用 `catch is CancellationError` 忽略主动取消
            if let urlError = error as? URLError, urlError.code == .cancelled {
                transfer.continuation.resume(throwing: CancellationError())
            } else {
                transfer.continuation.resume(throwing: error)
            }
            return
        }
        guard let response = transfer.response else {
            transfer.continuation.resume(throwing: URLError(.badServerResponse))
            return
        }
        transfer.continuation.resume(returning: (transfer.data, response))
    }

    private func fail(_ key: ObjectIdentifier, error: Error) {
        lock.lock()
        let continuation = transfers.removeValue(forKey: key)?.continuation
        lock.unlock()
        continuation?.resume(throwing: error)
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
    /// 实际下载成功的音源平台（原平台下载失败自动换源时与 platform 不同）；旧记录为 nil。
    var sourcePlatform: String? = nil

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

/// 可序列化的曲目快照：后台下载任务随 App 被系统回收后，用于恢复收尾（封面/元数据/记录）
struct MusicTrackSnapshot: Codable {
    let platform: String
    let songmid: String
    let name: String
    let singer: String
    let albumName: String
    let albumId: String
    let interval: String
    let imageURL: String?
    let payloadJSON: Data?

    init(_ track: MusicTrack) {
        platform = track.platform.rawValue
        songmid = track.songmid
        name = track.name
        singer = track.singer
        albumName = track.albumName
        albumId = track.albumId
        interval = track.interval
        imageURL = track.imageURL?.absoluteString
        payloadJSON = try? JSONSerialization.data(withJSONObject: track.payload)
    }

    var musicTrack: MusicTrack? {
        guard let platform = MusicPlatform(rawValue: platform) else { return nil }
        var payload: [String: Any] = [:]
        if let payloadJSON,
           let object = try? JSONSerialization.jsonObject(with: payloadJSON),
           let dict = object as? [String: Any] {
            payload = dict
        }
        return MusicTrack(
            platform: platform,
            songmid: songmid,
            name: name,
            singer: singer,
            albumName: albumName,
            albumId: albumId,
            interval: interval,
            imageURL: imageURL.flatMap(URL.init(string:)),
            payload: payload
        )
    }
}

/// 后台下载任务描述：在 task.resume() 前按 taskIdentifier 落盘，
/// 这样即使 App 在后台被系统回收，重启后收到 URLSession 回调仍能完成校验、换源、封面与元数据写入。
struct BackgroundDownloadJob: Codable {
    let trackID: String
    /// 期望的最终文件名（下载中先落到 "<destinationName>.download" 临时文件）
    let destinationName: String
    let expectedBytes: Int64
    let maxBytes: Int64
    let original: MusicTrackSnapshot
    let used: MusicTrackSnapshot
    let quality: String
    let createdAt: Date
}

/// 后台 URLSession 的统一 delegate：回调在后台队列，统一切回主线程交给 DownloadManager。
/// didFinishDownloadingTo 返回前必须把系统临时文件移走，否则系统会删除它。
final class BackgroundDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    weak var manager: DownloadManager?

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let identifier = downloadTask.taskIdentifier
        Task { @MainActor [weak self] in
            self?.manager?.handleBackgroundProgress(
                taskIdentifier: identifier,
                totalBytesWritten: totalBytesWritten,
                totalBytesExpectedToWrite: totalBytesExpectedToWrite
            )
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let identifier = downloadTask.taskIdentifier
        let response = downloadTask.response
        let result: Result<URL, Error>
        if let name = downloadTask.taskDescription, !name.isEmpty {
            let fm = FileManager.default
            let dir = AppStoragePaths.directory(named: "LXMusicDownloads", fileManager: fm)
            let temp = dir.appendingPathComponent("\(name).download")
            do {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                if fm.fileExists(atPath: temp.path) {
                    try? fm.removeItem(at: temp)
                }
                try fm.moveItem(at: location, to: temp)
                result = .success(temp)
            } catch {
                result = .failure(error)
            }
        } else {
            result = .failure(AppError.message("下载任务信息丢失"))
        }
        Task { @MainActor [weak self] in
            self?.manager?.handleBackgroundFinished(taskIdentifier: identifier, result: result, response: response)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let identifier = task.taskIdentifier
        Task { @MainActor [weak self] in
            self?.manager?.handleBackgroundFailed(taskIdentifier: identifier, error: error)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor [weak self] in
            self?.manager?.handleBackgroundEventsFinished()
        }
    }
}

/// 分享文件元数据写入：MP3 使用 ID3v2.3（标题/歌手/专辑/封面/歌词），FLAC 使用 Vorbis Comment + PICTURE，
/// M4A/MP4 使用 iTunes atoms。所有格式都只重建元数据区并分块流式复制音频，
/// 避免整首音频读入内存，同时尽量保留已有其他元数据（ID3 未知帧 / 非 front 封面图片等）。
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
        switch detectFormat(source: source) {
        case .flac:
            try embedFLAC(source: source, destination: destination, title: title, artist: artist, album: album, coverData: coverData, lyrics: lyrics)
        case .mp4:
            try embedMP4(source: source, destination: destination, title: title, artist: artist, album: album, coverData: coverData, lyrics: lyrics)
        case .mp3:
            try embedMP3(source: source, destination: destination, title: title, artist: artist, album: album, coverData: coverData, lyrics: lyrics)
        }
    }

    private enum Format { case mp3, flac, mp4 }

    private static func detectFormat(source: URL) -> Format {
        let ext = source.pathExtension.lowercased()
        guard let handle = try? FileHandle(forReadingFrom: source) else {
            if ext == "flac" { return .flac }
            if ext == "m4a" || ext == "mp4" { return .mp4 }
            return .mp3
        }
        let head = (try? handle.read(upToCount: 12)) ?? Data()
        try? handle.close()
        if head.starts(with: Data("fLaC".utf8)) { return .flac }
        if hasMP4Signature(head) { return .mp4 }
        if ext == "flac" { return .flac }
        if ext == "m4a" || ext == "mp4" { return .mp4 }
        return .mp3
    }

    /// MP4/M4A 的 `ftyp` box 位于文件偏移 4，不能用 `data.starts(with: "ftyp")` 判断。
    private static func hasMP4Signature(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let start = data.startIndex
        return data[start + 4] == 0x66
            && data[start + 5] == 0x74
            && data[start + 6] == 0x79
            && data[start + 7] == 0x70
    }

    // MARK: - 流式文件工具

    private static func makeOutputFile(at url: URL) throws -> FileHandle {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw AppError.message("无法创建临时文件")
        }
        return try FileHandle(forWritingTo: url)
    }

    /// 分块复制源文件 [offset, offset+length) 区域，内存占用固定为 1MB 左右
    private static func copyBytes(from source: URL, offset: UInt64, length: UInt64?, to output: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try input.seek(toOffset: offset)
        var remaining = length ?? UInt64.max
        let chunkSize = 1024 * 1024
        while remaining > 0 {
            let want = Int(min(UInt64(chunkSize), remaining))
            let data = try input.read(upToCount: want) ?? Data()
            if data.isEmpty { break }
            try output.write(contentsOf: data)
            remaining -= UInt64(data.count)
        }
    }

    private static func finishOutput(_ output: FileHandle, destination: URL) throws {
        try output.close()
    }

    private static func abortOutput(_ output: FileHandle, destination: URL) {
        try? output.close()
        try? FileManager.default.removeItem(at: destination)
    }

    // MARK: - M4A / MP4

    private struct MP4Atom {
        let type: Data
        let payload: Data
    }

    private struct TopAtom {
        let type: Data
        let offset: UInt64
        let headerSize: UInt64
        let size: UInt64
        var payloadOffset: UInt64 { offset + headerSize }
        var payloadSize: UInt64 { size - headerSize }
    }

    private static func scanTopLevelAtoms(_ handle: FileHandle, fileSize: UInt64) throws -> [TopAtom] {
        var atoms: [TopAtom] = []
        var offset: UInt64 = 0
        while offset + 8 <= fileSize {
            try handle.seek(toOffset: offset)
            let header = try handle.read(upToCount: 8) ?? Data()
            guard header.count == 8 else { break }
            let size32 = be32Value(header, offset: 0)
            let type = header.subdata(in: 4..<8)
            var headerSize: UInt64 = 8
            var atomSize: UInt64
            if size32 == 1 {
                let ext = try handle.read(upToCount: 8) ?? Data()
                guard ext.count == 8 else { throw AppError.message("M4A atom 损坏") }
                atomSize = be64Value(ext, offset: 0)
                headerSize = 16
            } else if size32 == 0 {
                atomSize = fileSize - offset
            } else {
                atomSize = UInt64(size32)
            }
            guard atomSize >= headerSize, atomSize <= fileSize - offset else {
                throw AppError.message("M4A atom 损坏")
            }
            atoms.append(TopAtom(type: type, offset: offset, headerSize: headerSize, size: atomSize))
            offset += atomSize
        }
        return atoms
    }

    private static func embedMP4(
        source: URL,
        destination: URL,
        title: String,
        artist: String,
        album: String,
        coverData: Data?,
        lyrics: String?
    ) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let fileSize = try input.seekToEnd()
        let top = try scanTopLevelAtoms(input, fileSize: fileSize)
        let moovType = Data("moov".utf8)
        let moofType = Data("moof".utf8)
        guard !top.contains(where: { $0.type == moofType }) else {
            throw AppError.message("暂不支持分片 MP4 写入元数据")
        }
        guard let moovIndex = top.firstIndex(where: { $0.type == moovType }) else {
            throw AppError.message("M4A 文件缺少 moov")
        }
        let oldMoov = top[moovIndex]
        guard oldMoov.payloadSize <= UInt64(Int.max) else { throw AppError.message("M4A atom 过大") }
        try input.seek(toOffset: oldMoov.payloadOffset)
        let oldMoovPayload = try input.read(upToCount: Int(oldMoov.payloadSize)) ?? Data()
        guard oldMoovPayload.count == Int(oldMoov.payloadSize) else {
            throw AppError.message("M4A moov 读取失败")
        }
        var moovChildren = try parseMP4Atoms(oldMoovPayload)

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
            ilstItems.append(MP4Atom(type: titleType, payload: try mp4DataAtom(type: 1, content: Data(cleanTitle.utf8))))
        }
        if !cleanArtist.isEmpty {
            ilstItems.append(MP4Atom(type: artistType, payload: try mp4DataAtom(type: 1, content: Data(cleanArtist.utf8))))
        }
        if !cleanAlbum.isEmpty {
            ilstItems.append(MP4Atom(type: albumType, payload: try mp4DataAtom(type: 1, content: Data(cleanAlbum.utf8))))
        }
        if !cleanLyrics.isEmpty {
            ilstItems.append(MP4Atom(type: lyricsType, payload: try mp4DataAtom(type: 1, content: Data(cleanLyrics.utf8))))
        }
        if let coverData, !coverData.isEmpty {
            let type: UInt32 = imageMimeType(coverData) == "image/png" ? 14 : 13
            ilstItems.append(MP4Atom(type: coverType, payload: try mp4DataAtom(type: type, content: coverData)))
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
        let oldMoovEnd = oldMoov.offset + oldMoov.size
        let newMoovSize = UInt64(8 + newMoovPayload.count)
        let delta = Int64(newMoovSize) - Int64(oldMoov.size)
        // 只有指向旧 moov 之后区域（mdat 在 moov 后）的 chunk 偏移需要整体平移
        let finalMoovPayload = delta != 0
            ? try adjustMP4ChunkOffsets(newMoovPayload, delta: delta, oldMoovEnd: oldMoovEnd)
            : newMoovPayload
        let newMoovAtom = try mp4Atom(moovType, finalMoovPayload)

        let output = try makeOutputFile(at: destination)
        do {
            for (index, atom) in top.enumerated() {
                if index == moovIndex {
                    try output.write(contentsOf: newMoovAtom)
                } else {
                    guard atom.payloadSize <= UInt64(UInt32.max) - 8 else {
                        throw AppError.message("M4A atom 过大")
                    }
                    var header = be32(Int(atom.payloadSize + 8))
                    header.append(atom.type)
                    try output.write(contentsOf: header)
                    try copyBytes(from: source, offset: atom.payloadOffset, length: atom.payloadSize, to: output)
                }
            }
            try finishOutput(output, destination: destination)
        } catch {
            abortOutput(output, destination: destination)
            throw error
        }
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
            // 用减法比较，避免 offset + atomSize 整数溢出
            guard atomSize >= headerSize, atomSize <= data.count - offset else {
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

    private static func mp4DataAtom(type: UInt32, content: Data) throws -> Data {
        var payload = be32(Int(type))
        payload.append(Data(count: 4))
        payload.append(content)
        return try mp4Atom(Data("data".utf8), payload)
    }

    private static func mp4HandlerPayload() -> Data {
        var data = Data(count: 8)
        data.append(Data("mdir".utf8))
        data.append(Data(count: 12))
        data.append(0)
        return data
    }

    private static func adjustMP4ChunkOffsets(_ data: Data, delta: Int64, oldMoovEnd: UInt64) throws -> Data {
        let atoms = try parseMP4Atoms(data)
        return try adjustMP4AtomList(atoms, delta: delta, oldMoovEnd: oldMoovEnd)
    }

    private static func adjustMP4AtomList(_ atoms: [MP4Atom], delta: Int64, oldMoovEnd: UInt64) throws -> Data {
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
                output.append(try adjustSTCO(atom.payload, delta: delta, oldMoovEnd: oldMoovEnd))
            } else if atom.type == co64Type {
                output.append(try adjustCO64(atom.payload, delta: delta, oldMoovEnd: oldMoovEnd))
            } else if atom.type == metaType, atom.payload.count >= 4 {
                let children = try parseMP4Atoms(atom.payload.subdata(in: 4..<atom.payload.count))
                let adjusted = try adjustMP4AtomList(children, delta: delta, oldMoovEnd: oldMoovEnd)
                output.append(try mp4Atom(atom.type, atom.payload.subdata(in: 0..<4) + adjusted))
            } else if containers.contains(atom.type) {
                let children = try parseMP4Atoms(atom.payload)
                output.append(try mp4Atom(atom.type, try adjustMP4AtomList(children, delta: delta, oldMoovEnd: oldMoovEnd)))
            } else {
                output.append(try mp4Atom(atom.type, atom.payload))
            }
        }
        return output
    }

    private static func adjustSTCO(_ payload: Data, delta: Int64, oldMoovEnd: UInt64) throws -> Data {
        guard payload.count >= 8 else { throw AppError.message("M4A stco 损坏") }
        let count = Int(readBE32(payload, offset: 4))
        guard payload.count >= 8 + count * 4 else { throw AppError.message("M4A stco 损坏") }
        var output = payload.subdata(in: 0..<8)
        for index in 0..<count {
            let offset = UInt64(readBE32(payload, offset: 8 + index * 4))
            let newOffset = offset >= oldMoovEnd ? Int64(offset) + delta : Int64(offset)
            guard newOffset >= 0, newOffset <= Int64(UInt32.max) else { throw AppError.message("M4A 偏移调整失败") }
            output.append(be32(Int(newOffset)))
        }
        output.append(payload.subdata(in: (8 + count * 4)..<payload.count))
        return try mp4Atom(Data("stco".utf8), output)
    }

    private static func adjustCO64(_ payload: Data, delta: Int64, oldMoovEnd: UInt64) throws -> Data {
        guard payload.count >= 8 else { throw AppError.message("M4A co64 损坏") }
        let count = Int(readBE32(payload, offset: 4))
        guard payload.count >= 8 + count * 8 else { throw AppError.message("M4A co64 损坏") }
        var output = payload.subdata(in: 0..<8)
        for index in 0..<count {
            let offset = readBE64(payload, offset: 8 + index * 8)
            guard offset <= UInt64(Int64.max) else { throw AppError.message("M4A 偏移调整失败") }
            let newOffset = offset >= oldMoovEnd ? Int64(offset) + delta : Int64(offset)
            guard newOffset >= 0 else { throw AppError.message("M4A 偏移调整失败") }
            output.append(be64(UInt64(newOffset)))
        }
        output.append(payload.subdata(in: (8 + count * 8)..<payload.count))
        return try mp4Atom(Data("co64".utf8), output)
    }

    private static func readBE32(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }

    private static func be32Value(_ data: Data, offset: Int) -> UInt32 {
        readBE32(data, offset: offset)
    }

    private static func readBE64(_ data: Data, offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value = (value << 8) | UInt64(data[offset + index]) }
        return value
    }

    private static func be64Value(_ data: Data, offset: Int) -> UInt64 {
        readBE64(data, offset: offset)
    }

    private static func be64(_ value: UInt64) -> Data {
        var data = Data(count: 8)
        for index in 0..<8 { data[index] = UInt8((value >> UInt64((7 - index) * 8)) & 0xFF) }
        return data
    }

    // MARK: - MP3 / ID3v2.3

    /// 保留已有 ID3v2 标签中除目标字段外的帧（v2.3 原样保留；v2.4 转写为 v2.3 帧头）。
    private static func preserveID3Frames(_ tag: Data, version: Int, flags: UInt8, replacedIDs: Set<String>) -> Data {
        var offset = 0
        if flags & 0x40 != 0 {
            guard offset + 4 <= tag.count else { return Data() }
            if version == 3 {
                let size = Int(be32Value(tag, offset: offset))
                offset += 4 + size
            } else {
                let size = syncsafeValue(tag.subdata(in: offset..<(offset + 4)))
                offset += max(4, size)
            }
        }
        guard offset >= 0, offset < tag.count else { return Data() }
        var output = Data()
        while offset + 10 <= tag.count {
            let idBytes = tag.subdata(in: offset..<(offset + 4))
            if idBytes.allSatisfy({ $0 == 0 }) { break } // padding
            guard let id = String(data: idBytes, encoding: .ascii), id.count == 4,
                  idBytes.allSatisfy({ ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) }) else { break }
            let size: Int
            if version == 4 {
                size = syncsafeValue(tag.subdata(in: (offset + 4)..<(offset + 8)))
            } else {
                size = Int(be32Value(tag, offset: offset + 4))
            }
            guard size >= 0, offset + 10 + size <= tag.count else { break }
            let flag0 = tag[offset + 8]
            let flag1 = tag[offset + 9]
            let payload = tag.subdata(in: (offset + 10)..<(offset + 10 + size))
            offset += 10 + size
            if replacedIDs.contains(id) { continue }
            if version == 3 {
                var frame = Data(idBytes)
                frame.append(be32(size))
                frame.append(Data([flag0, flag1]))
                frame.append(payload)
                output.append(frame)
            } else {
                // v2.4：带压缩/加密/unsync/数据长度指示等格式标志的帧无法安全转换，跳过
                if flag1 != 0 { continue }
                var frame = Data(idBytes)
                frame.append(be32(size))
                frame.append(Data([0, 0]))
                frame.append(payload)
                output.append(frame)
            }
        }
        return output
    }

    /// 旧 ID3 标签最多保留 4MB 的帧，异常巨大的标签直接丢弃，避免一次性读入内存
    private static let maxPreservedID3TagSize = 4 * 1024 * 1024

    private static func embedMP3(
        source: URL,
        destination: URL,
        title: String,
        artist: String,
        album: String,
        coverData: Data?,
        lyrics: String?
    ) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let fileSize = try input.seekToEnd()
        try input.seek(toOffset: 0)
        let head = try input.read(upToCount: 10) ?? Data()
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLyrics = lyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasCover = !(coverData?.isEmpty ?? true)
        // 只替换本次真正有新值的字段；未提供的字段保留旧标签中的原始帧
        var replacedIDs: Set<String> = []
        if !cleanTitle.isEmpty { replacedIDs.insert("TIT2") }
        if !cleanArtist.isEmpty { replacedIDs.insert("TPE1") }
        if !cleanAlbum.isEmpty { replacedIDs.insert("TALB") }
        if hasCover { replacedIDs.insert("APIC") }
        if !cleanLyrics.isEmpty { replacedIDs.insert("USLT") }

        var audioOffset: UInt64 = 0
        var preservedFrames = Data()
        if head.count >= 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 {
            let version = Int(head[3])
            let flags = head[5]
            let tagSize = syncsafeValue(head.subdata(in: 6..<10))
            let hasFooter = version == 4 && (flags & 0x10) != 0
            let totalTag = 10 + tagSize + (hasFooter ? 10 : 0)
            audioOffset = UInt64(min(totalTag, Int(fileSize)))
            let unsync = (flags & 0x80) != 0
            if (version == 3 || version == 4), !unsync, tagSize > 0,
               tagSize <= maxPreservedID3TagSize {
                let tagData = try input.read(upToCount: tagSize) ?? Data()
                preservedFrames = preserveID3Frames(tagData, version: version, flags: flags, replacedIDs: replacedIDs)
            } else if tagSize > maxPreservedID3TagSize {
                DebugLog.write("[META] skip oversized ID3 tag \(tagSize) bytes")
            }
        }

        var frames = Data()
        if !cleanTitle.isEmpty {
            frames.append(id3Frame("TIT2", payload: Data([0x01]) + utf16(cleanTitle)))
        }
        if !cleanArtist.isEmpty {
            frames.append(id3Frame("TPE1", payload: Data([0x01]) + utf16(cleanArtist)))
        }
        if !cleanAlbum.isEmpty {
            frames.append(id3Frame("TALB", payload: Data([0x01]) + utf16(cleanAlbum)))
        }
        if let coverData, hasCover {
            let mime = imageMimeType(coverData)
            var payload = Data([0x00])
            payload.append(Data(mime.utf8))
            payload.append(0x00)
            payload.append(0x03)
            payload.append(0x00)
            payload.append(coverData)
            frames.append(id3Frame("APIC", payload: payload))
        }
        if !cleanLyrics.isEmpty {
            var payload = Data([0x01])
            payload.append(Data("chi".utf8))
            payload.append(Data([0x00, 0x00]))
            payload.append(utf16(cleanLyrics))
            frames.append(id3Frame("USLT", payload: payload))
        }
        frames.append(preservedFrames)
        guard frames.count < 0x10000000 else { throw AppError.message("歌词或封面过大") }
        var header = Data("ID3".utf8)
        header.append(Data([0x03, 0x00, 0x00]))
        header.append(syncsafe(frames.count))

        let output = try makeOutputFile(at: destination)
        do {
            try output.write(contentsOf: header)
            try output.write(contentsOf: frames)
            try copyBytes(from: source, offset: audioOffset, length: nil, to: output)
            try finishOutput(output, destination: destination)
        } catch {
            abortOutput(output, destination: destination)
            throw error
        }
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
        source: URL,
        destination: URL,
        title: String,
        artist: String,
        album: String,
        coverData: Data?,
        lyrics: String?
    ) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let magic = try input.read(upToCount: 4) ?? Data()
        guard magic == Data("fLaC".utf8) else {
            throw AppError.message("不是有效的 FLAC 文件")
        }
        var blocks: [(type: UInt8, data: Data)] = []
        var isLast = false
        while !isLast {
            let header = try input.read(upToCount: 4) ?? Data()
            guard header.count == 4 else { throw AppError.message("FLAC 元数据损坏") }
            let type = header[0] & 0x7F
            isLast = header[0] & 0x80 != 0
            let length = (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
            let payload = try input.read(upToCount: length) ?? Data()
            guard payload.count == length else { throw AppError.message("FLAC 元数据损坏") }
            blocks.append((type, payload))
        }
        let audioOffset = try input.offset()

        let originalComment = blocks.first(where: { $0.type == 4 })?.data
        var comments: [String] = []
        if let originalComment {
            if let parsed = parseVorbisComments(originalComment) {
                comments = parsed
            } else {
                // 旧评论块结构损坏：丢弃损坏块并写入新元数据，避免标题/歌手/专辑/歌词全部丢失
                DebugLog.write("[META] FLAC vorbis comment block invalid, rebuilding")
            }
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLyrics = lyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasCover = !(coverData?.isEmpty ?? true)
        // 只替换本次真正有新值的字段；未提供的字段保留原有评论/封面
        var replaced: Set<String> = []
        if !cleanTitle.isEmpty { replaced.insert("TITLE") }
        if !cleanArtist.isEmpty { replaced.insert("ARTIST") }
        if !cleanAlbum.isEmpty { replaced.insert("ALBUM") }
        if !cleanLyrics.isEmpty {
            replaced.insert("LYRICS")
            replaced.insert("UNSYNCEDLYRICS")
        }
        if hasCover { replaced.insert("METADATA_BLOCK_PICTURE") }
        var newComments = comments.filter { comment in
            guard let eq = comment.firstIndex(of: "=") else { return true }
            let key = String(comment[..<eq]).uppercased()
            return !replaced.contains(key)
        }
        if !cleanTitle.isEmpty { newComments.append("TITLE=\(cleanTitle)") }
        if !cleanArtist.isEmpty { newComments.append("ARTIST=\(cleanArtist)") }
        if !cleanAlbum.isEmpty { newComments.append("ALBUM=\(cleanAlbum)") }
        if !cleanLyrics.isEmpty {
            newComments.append("LYRICS=\(cleanLyrics)")
            newComments.append("UNSYNCEDLYRICS=\(cleanLyrics)")
        }
        let newCommentBlock = makeVorbisComments(newComments)
        guard newCommentBlock.count <= 0xFFFFFF else {
            throw AppError.message("歌词或评论过大，无法写入 FLAC")
        }

        var newBlocks: [(type: UInt8, data: Data)] = []
        for block in blocks {
            if block.type == 4 { continue }
            if block.type == 6, hasCover {
                // 仅替换 front cover（type 3），保留艺术家/封底等其他图片；没有新封面时原样保留
                let picType = block.data.count >= 4 ? Int(be32Value(block.data, offset: 0)) : 0
                if picType == 3 { continue }
            }
            newBlocks.append(block)
        }
        newBlocks.append((4, newCommentBlock))
        if let coverData, hasCover {
            let picture = makeFLACPicture(coverData)
            guard picture.count <= 0xFFFFFF else {
                throw AppError.message("封面过大，无法写入 FLAC")
            }
            newBlocks.append((6, picture))
        }

        let output = try makeOutputFile(at: destination)
        do {
            try output.write(contentsOf: Data("fLaC".utf8))
            for (index, block) in newBlocks.enumerated() {
                let length = block.data.count
                guard length <= 0xFFFFFF else { throw AppError.message("封面或歌词过大，无法写入 FLAC") }
                let lastFlag: UInt8 = index == newBlocks.count - 1 ? 0x80 : 0x00
                var header = Data([lastFlag | (block.type & 0x7F)])
                header.append(Data([
                    UInt8((length >> 16) & 0xFF),
                    UInt8((length >> 8) & 0xFF),
                    UInt8(length & 0xFF),
                ]))
                try output.write(contentsOf: header)
                try output.write(contentsOf: block.data)
            }
            try copyBytes(from: source, offset: audioOffset, length: nil, to: output)
            try finishOutput(output, destination: destination)
        } catch {
            abortOutput(output, destination: destination)
            throw error
        }
    }

    /// 返回 nil 表示评论块结构损坏（调用方丢弃损坏块并重建）
    private static func parseVorbisComments(_ data: Data) -> [String]? {
        var offset = 0
        func readLE32() -> Int? {
            guard offset + 4 <= data.count else { return nil }
            let value = Int(data[offset]) | (Int(data[offset + 1]) << 8)
                | (Int(data[offset + 2]) << 16) | (Int(data[offset + 3]) << 24)
            offset += 4
            return value
        }
        guard let vendorLength = readLE32(), vendorLength >= 0, offset + vendorLength <= data.count else { return nil }
        offset += vendorLength
        guard let count = readLE32(), count >= 0, count <= 1_000_000 else { return nil }
        var comments: [String] = []
        for _ in 0..<count {
            guard let length = readLE32(), length >= 0, offset + length <= data.count else { return nil }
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

/// 高频下载进度（0...1）：单独拆出来，避免每 0.2s 的进度刷新带动所有列表页重绘
@MainActor
final class DownloadProgressModel: ObservableObject {
    @Published var fraction: Double = 0
}

@MainActor
final class DownloadManager: ObservableObject {
    @Published private(set) var records: [DownloadRecord] = [] {
        didSet { rebuildRecordIndex() }
    }
    /// 按 track.id 索引下载记录：列表行判断“已下载/取本地封面”从 O(n) 降为 O(1)
    private var recordIndex: [String: DownloadRecord] = [:]
    /// 按 platform + songmid 索引：id 规则变化或旧记录 id 不一致时仍能 O(1) 命中
    private var recordKeyIndex: [String: DownloadRecord] = [:]
    @Published var errorMessage: String?

    private let directory: URL
    private let metadataURL: URL
    private let pendingURL: URL
    private let backgroundJobsURL: URL
    private let fileManager = FileManager.default
    /// 后台 URLSession 的固定标识：同一 App 进程内同名 session 只能存在一个
    private static let backgroundSessionIdentifier = "com.owen.SONORA.download"
    /// 供 AppDelegate 在 handleEventsForBackgroundURLSession 中找回当前实例
    static weak var shared: DownloadManager?
    /// 后台被系统唤醒继续排队下载时用来重新加载音源（由 App 注入）
    weak var sourceManager: SourceManager?

    init() {
        directory = AppStoragePaths.directory(named: "LXMusicDownloads", fileManager: fileManager)
        metadataURL = directory.appendingPathComponent("downloads.json")
        historyURL = directory.appendingPathComponent("history.json")
        pendingURL = directory.appendingPathComponent("pending.json")
        backgroundJobsURL = directory.appendingPathComponent("background-jobs.json")
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
        loadHistory()
        loadPending()
        loadBackgroundJobs()
        // 创建后台会话：App 被后台唤醒/重启时，系统会把未完成任务的回调投递到这个 session
        _ = ensureBackgroundSession()
        Self.shared = self
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await self?.pruneStaleBackgroundJobs()
        }
    }

    private func loadHistory() {
        if let data = try? Data(contentsOf: historyURL) {
            do {
                history = try JSONDecoder().decode([DownloadHistoryEntry].self, from: data)
            } catch {
                DebugLog.write("[DL] load history failed \(error.localizedDescription)")
                backupCorruptFile(at: historyURL, fileManager: fileManager)
            }
        }
    }

    private func loadPending() {
        guard let data = try? Data(contentsOf: pendingURL) else { return }
        do {
            let snapshots = try JSONDecoder().decode([MusicTrackSnapshot].self, from: data)
            pending = snapshots.compactMap(\.musicTrack)
        } catch {
            DebugLog.write("[DL] load pending failed \(error.localizedDescription)")
            backupCorruptFile(at: pendingURL, fileManager: fileManager)
        }
    }

    private func savePending() {
        do {
            let data = try JSONEncoder().encode(pending.map { MusicTrackSnapshot($0) })
            try data.write(to: pendingURL, options: [.atomic])
        } catch {
            DebugLog.write("[DL] save pending failed \(error.localizedDescription)")
        }
    }

    private func loadBackgroundJobs() {
        guard let data = try? Data(contentsOf: backgroundJobsURL) else { return }
        do {
            let stored = try JSONDecoder().decode([String: BackgroundDownloadJob].self, from: data)
            let cutoff = Date().addingTimeInterval(-3 * 24 * 3600)
            var loaded: [Int: BackgroundDownloadJob] = [:]
            for (key, job) in stored {
                guard let identifier = Int(key), job.createdAt >= cutoff else { continue }
                loaded[identifier] = job
            }
            backgroundJobs = loaded
            if loaded.count != stored.count {
                saveBackgroundJobs()
            }
        } catch {
            DebugLog.write("[DL] load background jobs failed \(error.localizedDescription)")
            backupCorruptFile(at: backgroundJobsURL, fileManager: fileManager)
        }
    }

    private func saveBackgroundJobs() {
        let stored = Dictionary(uniqueKeysWithValues: backgroundJobs.map { (String($0.key), $0.value) })
        do {
            let data = try JSONEncoder().encode(stored)
            try data.write(to: backgroundJobsURL, options: [.atomic])
        } catch {
            DebugLog.write("[DL] save background jobs failed \(error.localizedDescription)")
        }
    }

    /// 懒创建后台会话（正常情况下 init 已创建；此处兜底）
    @MainActor
    private func ensureBackgroundSession() -> URLSession {
        if let backgroundSession { return backgroundSession }
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = true
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        let delegate = BackgroundDownloadDelegate()
        delegate.manager = self
        backgroundDelegate = delegate
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        backgroundSession = session
        return session
    }

    /// 清理已被系统取消（例如用户从后台划掉 App）的遗留任务与临时文件。
    /// 只处理创建超过 5 分钟且不在系统任务列表中的任务，避免误删刚被唤醒、回调尚未投递的任务。
    private func pruneStaleBackgroundJobs() async {
        guard let session = backgroundSession else { return }
        let tasks = await session.allTasks
        let live = Set(tasks.map(\.taskIdentifier))
        let cutoff = Date().addingTimeInterval(-5 * 60)
        let stale = backgroundJobs.filter { identifier, job in
            !live.contains(identifier) && backgroundContinuations[identifier] == nil && job.createdAt < cutoff
        }
        if !stale.isEmpty {
            for (identifier, job) in stale {
                backgroundJobs.removeValue(forKey: identifier)
                try? fileManager.removeItem(at: directory.appendingPathComponent("\(job.destinationName).download"))
            }
            saveBackgroundJobs()
            DebugLog.write("[DL] pruned stale background jobs count=\(stale.count)")
        }
        // 清理没有任何后台任务引用的 .download 临时文件
        let destinations = Set(backgroundJobs.values.map(\.destinationName))
        if let names = try? fileManager.contentsOfDirectory(atPath: directory.path) {
            for name in names where name.hasSuffix(".download") {
                let base = String(name.dropLast(".download".count))
                if !destinations.contains(base) {
                    try? fileManager.removeItem(at: directory.appendingPathComponent(name))
                }
            }
        }
    }

    private func rebuildRecordIndex() {
        recordIndex.removeAll(keepingCapacity: true)
        recordKeyIndex.removeAll(keepingCapacity: true)
        for record in records {
            recordIndex[record.id] = record
            recordKeyIndex[Self.recordKey(platform: record.platform, songmid: record.songmid)] = record
        }
    }

    private static func recordKey(platform: MusicPlatform, songmid: String) -> String {
        "\(platform.rawValue)|\(songmid)"
    }

    private static func recordKey(_ track: MusicTrack) -> String {
        recordKey(platform: track.platform, songmid: track.songmid)
    }

    private func matches(_ record: DownloadRecord, _ track: MusicTrack) -> Bool {
        record.id == track.id || (record.platform == track.platform && record.songmid == track.songmid)
    }

    private func matches(_ lhs: MusicTrack, _ rhs: MusicTrack) -> Bool {
        lhs.id == rhs.id || (lhs.platform == rhs.platform && lhs.songmid == rhs.songmid)
    }

    /// O(1) 查找下载记录（id 与 平台+songmid 双索引）
    func record(for track: MusicTrack) -> DownloadRecord? {
        recordIndex[track.id] ?? recordKeyIndex[Self.recordKey(track)]
    }

    func isDownloaded(_ track: MusicTrack) -> Bool {
        record(for: track) != nil
    }

    /// 轻量判断（收藏页等只需 SavedTrack 的场景，避免构造完整 MusicTrack）
    func isDownloaded(saved: SavedTrack) -> Bool {
        recordIndex[saved.id] != nil
            || recordKeyIndex[Self.recordKey(platform: saved.platform, songmid: saved.songmid)] != nil
    }

    func isDownloading(_ track: MusicTrack) -> Bool {
        (currentTrack.map { matches($0, track) } ?? false)
            || pending.contains { matches($0, track) }
    }

    /// 批量判断是否有任意一首正在下载/排队：先构建一次活动集合，避免大列表 O(n·m)
    func isDownloading(anyOf tracks: [MusicTrack]) -> Bool {
        guard !tracks.isEmpty else { return false }
        var active: Set<String> = []
        if let current = currentTrack { active.insert(Self.recordKey(current)) }
        for track in pending { active.insert(Self.recordKey(track)) }
        guard !active.isEmpty else { return false }
        return tracks.contains { active.contains(Self.recordKey($0)) }
    }

    func isDownloading(saved: SavedTrack) -> Bool {
        if let current = currentTrack,
           current.platform == saved.platform, current.songmid == saved.songmid { return true }
        return pending.contains { $0.platform == saved.platform && $0.songmid == saved.songmid }
    }

    func fileURL(_ record: DownloadRecord) -> URL {
        directory.appendingPathComponent(record.fileName)
    }

    /// 已内嵌元数据的下载文件可直接分享，不复制、不改名。
    func shareURL(for track: MusicTrack) -> URL? {
        guard let record = record(for: track),
              record.metadataEmbedded == true else { return nil }
        let url = fileURL(record)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    /// 旧下载记录在首次分享前补写元数据；之后返回原文件即可。
    @MainActor
    func prepareShareURL(for track: MusicTrack, source: SourceManager) async -> URL? {
        guard var record = record(for: track) else { return nil }
        let sourceURL = fileURL(record)
        guard fileManager.fileExists(atPath: sourceURL.path) else {
            errorMessage = "下载文件不存在，无法分享"
            return nil
        }
        let waitDeadline = Date().addingTimeInterval(15)
        while embeddingIDs.contains(record.id) {
            if Date() >= waitDeadline {
                errorMessage = "元数据写入超时，请稍后重试"
                return nil
            }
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
        // ADTS AAC 不支持 ID3 元数据，保持原文件直接分享
        if sourceURL.pathExtension.lowercased() == "aac" { return true }
        let localCoverURL = coverURL(record)
        var remoteCoverData: Data?
        if localCoverURL == nil, let image = await CoverService.shared.image(for: track) {
            remoteCoverData = image.jpegData(compressionQuality: 0.92)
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
            let title = record.name
            let artist = record.singer
            let album = record.albumName
            // 写元数据涉及大文件读写，放到后台线程，避免阻塞主线程
            try await Task.detached(priority: .utility) {
                // 本地封面读盘放到后台线程，避免主线程 IO
                let coverData: Data?
                if let localCoverURL, let data = try? Data(contentsOf: localCoverURL), !data.isEmpty {
                    coverData = data
                } else {
                    coverData = remoteCoverData
                }
                try AudioMetadataEmbedder.write(
                    source: sourceURL,
                    destination: tempURL,
                    title: title,
                    artist: artist,
                    album: album,
                    coverData: coverData,
                    lyrics: lyrics
                )
            }.value
            // 原子替换：失败时保留原文件，避免先删后移导致下载文件丢失
            if fileManager.fileExists(atPath: sourceURL.path) {
                _ = try fileManager.replaceItemAt(sourceURL, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: sourceURL)
            }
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
            let embedded = await embedMetadata(for: record, track: record.musicTrack, source: source)
            // await 期间记录可能被删除或新下载插入到头部，必须按 id 重新定位
            guard let index = records.firstIndex(where: { $0.id == record.id }) else { continue }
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
    /// 当前下载进度 0...1（按已下载字节估算，不追求精确）。
    /// 由独立的 progressModel 承载：0.2s 一次的进度刷新只重绘真正显示进度的视图，
    /// 不会让所有观察 DownloadManager 的列表页（歌单、收藏、媒体库、搜索等）跟着重绘。
    let progressModel = DownloadProgressModel()
    /// 下载进度节流：避免 URLSession 回调过于频繁触发全局视图重绘
    private var lastProgressPublish = Date.distantPast
    /// 下载历史（成功与失败都记录）
    @Published private(set) var history: [DownloadHistoryEntry] = []

    private var workerRunning = false
    private var isBackfilling = false
    private var embeddingIDs = Set<String>()
    /// 当前队列中正在进行的下载任务（用于取消与超限中止）
    private var activeTask: URLSessionDownloadTask?
    private var cancelledTrackIDs: Set<String> = []
    private var workerSource: SourceManager?
    private let historyURL: URL
    /// 必须强引用，否则后台 session 被释放后收不到 delegate 回调
    private var backgroundSession: URLSession?
    private var backgroundDelegate: BackgroundDownloadDelegate?
    /// taskIdentifier -> 任务描述（落盘：App 在后台被系统回收后仍可恢复收尾）
    private var backgroundJobs: [Int: BackgroundDownloadJob] = [:]
    /// taskIdentifier -> downloadFile 等待中的 continuation
    private var backgroundContinuations: [Int: CheckedContinuation<(URL, URLResponse?), Error>] = [:]
    /// 系统通过 handleEventsForBackgroundURLSession 传入的 completionHandler
    private var backgroundEventCompletion: (() -> Void)?
    /// 后台收尾阶段申请的后台执行时间断言
    private var backgroundTaskAssertion: UIBackgroundTaskIdentifier = .invalid

    /// 加入下载队列；同一时间只下载一首，其余排队
    @MainActor
    func enqueue(track: MusicTrack, source: SourceManager) async {
        // 启动后音源脚本可能仍在加载：等待在途加载结束，避免误报「请先加载音源」
        await source.reloadIfNeeded()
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
        // 正在下载/排队中的同名歌曲（即使来自不同平台）也不重复入队
        if let current = currentTrack,
           Self.isSameSong(track, name: current.name, singer: current.singer, album: current.albumName) {
            return
        }
        if pending.contains(where: { Self.isSameSong(track, name: $0.name, singer: $0.singer, album: $0.albumName) }) {
            return
        }

        DebugLog.write("[DL] enqueue \(track.name) pending=\(pending.count + 1)")
        pending.append(track)
        savePending()
        errorMessage = nil
        workerSource = source
        if !workerRunning {
            Task { await runQueue() }
        }
    }

    /// 启动后恢复上次未完成的排队任务（正在下载的那一首由后台 URLSession 任务本身恢复）
    @MainActor
    func resumePendingIfNeeded(source: SourceManager) async {
        guard !pending.isEmpty, !workerRunning else { return }
        await source.reloadIfNeeded()
        guard source.info != nil else { return }
        let filtered = pending.filter { track in
            !records.contains { matches($0, track) }
        }
        if filtered.count != pending.count {
            pending = filtered
            savePending()
        }
        guard !pending.isEmpty else { return }
        workerSource = source
        DebugLog.write("[DL] resume pending count=\(pending.count)")
        Task { await runQueue() }
    }

    /// 失败记录重试：把这首歌重新放回下载队列
    @MainActor
    func retry(_ entry: DownloadHistoryEntry, source: SourceManager) async {
        await source.reloadIfNeeded()
        guard source.info != nil else {
            errorMessage = "请先在「音源」页加载音源"
            return
        }
        if let track = entry.musicTrack {
            await enqueue(track: track, source: source)
            return
        }
        // 老记录没有存 songmid，退一步按「歌名 + 歌手」在音源支持的平台里搜回来
        let nameQuery = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let keywordQuery = "\(entry.name) \(entry.singer)".trimmingCharacters(in: .whitespacesAndNewlines)
        var queries: [String] = []
        for query in [keywordQuery, nameQuery] where !query.isEmpty && !queries.contains(query) {
            queries.append(query)
        }
        let supported = FallbackTrackMatcher.platformPriority.filter {
            source.info?.sources[$0.rawValue] != nil
        }
        let platforms = supported.isEmpty ? [MusicPlatform.kw] : supported
        for platform in platforms {
            for query in queries {
                let candidates = (try? await SearchService.shared.search(
                    platform: platform, keyword: query, page: 1, limit: 10
                )) ?? []
                if let match = candidates.first(where: {
                    Self.isSameSong($0, name: entry.name, singer: entry.singer, album: entry.albumName ?? $0.albumName)
                }) {
                    await enqueue(track: match, source: source)
                    return
                }
            }
        }
        errorMessage = "没能找到《\(entry.name)》，请在搜索里重新下载"
    }

    func cancelPending() {
        pending.removeAll()
        savePending()
    }

    /// 取消一首正在下载或排队中的歌曲。
    func cancel(_ track: MusicTrack) {
        if let currentTrack, matches(currentTrack, track) {
            cancelCurrentDownload()
        } else {
            pending.removeAll { matches($0, track) }
            savePending()
        }
    }

    /// 取消当前正在进行的下载；runQueue 会跳过历史记录并继续下一首。
    func cancelCurrentDownload() {
        guard let track = currentTrack else { return }
        cancelledTrackIDs.insert(track.id)
        activeTask?.cancel()
        activeTask = nil
        progressModel.fraction = 0
        DebugLog.write("[DL] cancel requested \(track.name)")
    }

    /// 串行下载：一首下完再下一首
    @MainActor
    private func runQueue() async {
        guard !workerRunning else { return }
        workerRunning = true
        // 整个队列期间持有后台执行时间断言（每完成一首会续期），
        // 避免切后台时在「取下一首地址」的空档被挂起
        beginFinalizeAssertion()
        defer {
            workerRunning = false
            currentTrack = nil
            progressModel.fraction = 0
            endFinalizeAssertion()
        }

        while !pending.isEmpty {
            let track = pending.removeFirst()
            savePending()
            guard let source = workerSource else {
                pending.removeAll()
                savePending()
                return
            }
            if cancelledTrackIDs.remove(track.id) != nil {
                DebugLog.write("[DL] cancelled before start \(track.name)")
                continue
            }
            currentTrack = track
            progressModel.fraction = 0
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
                    let switched = records.first(where: { $0.id == track.id })?.sourcePlatform.flatMap(MusicPlatform.init(rawValue:))
                    if let switched, switched != track.platform {
                        let note = "已换用 \(switched.title) 音源"
                        DebugLog.write("[DL] done \(track.name) (\(note))")
                        appendHistory(track: track, success: true, message: note)
                        TipCenter.shared.show("《\(track.name)》下载完成（\(note)）", symbol: "arrow.down.circle.fill", tint: .green)
                    } else {
                        DebugLog.write("[DL] done \(track.name)")
                        appendHistory(track: track, success: true, message: nil)
                        TipCenter.shared.show("《\(track.name)》下载完成", symbol: "arrow.down.circle.fill", tint: .green)
                    }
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

    private struct DownloadOutcome {
        let usedTrack: MusicTrack
        let usedQuality: AudioQuality
    }

    @MainActor
    private func performDownload(track: MusicTrack, source: SourceManager) async throws {
        let preferredRaw = UserDefaults.standard.string(forKey: "lx.downloadQuality") ?? AudioQuality.k320.rawValue
        let preferred = AudioQuality(rawValue: preferredRaw) ?? .k320
        let allowed = source.supportedQualities(for: track.platform)
        let quality = track.effectiveQuality(preferred: preferred, allowed: allowed)
        if cancelledTrackIDs.contains(track.id) { throw CancellationError() }

        var urlFetched = false
        do {
            let urlString = try await source.musicURL(for: track, quality: quality)
            urlFetched = true
            if cancelledTrackIDs.contains(track.id) { throw CancellationError() }
            _ = try await downloadResolved(
                original: track,
                usedTrack: track,
                quality: quality,
                urlString: urlString,
                source: source
            )
            return
        } catch {
            if cancelledTrackIDs.contains(track.id) { throw CancellationError() }
            // 音源返回的地址通常带时效签名：失败后必须清掉缓存，
            // 否则用户点「重试」还会拿到同一个坏地址，一直失败。
            if urlFetched {
                source.invalidateMusicURL(for: track, quality: quality)
            }
            let primaryError = error
            DebugLog.write("[DL] primary failed \(track.platform.rawValue) \(track.name) [\(quality.rawValue)]: \(primaryError.localizedDescription)")

            // 原平台失败后自动换源：与播放兜底共用同一套优先级和匹配规则
            var attempts = 0
            if let outcome = try await downloadFromFallback(
                original: track,
                preferred: preferred,
                source: source,
                attempts: &attempts
            ) {
                DebugLog.write("[DL] fallback done \(track.name): \(track.platform.rawValue) -> \(outcome.usedTrack.platform.rawValue) [\(outcome.usedQuality.rawValue)]")
                return
            }
            if attempts == 0 {
                throw primaryError
            }
            throw AppError.message("原音源下载失败（\(primaryError.localizedDescription)），其他音源也没能找到可下载的版本")
        }
    }

    /// 原平台下载失败后，按与播放一致的优先级到其他音源里找同一首歌重新下载。
    /// 所有候选都失败时返回 nil；attempts 记录实际尝试下载的候选数量。
    @MainActor
    private func downloadFromFallback(
        original: MusicTrack,
        preferred: AudioQuality,
        source: SourceManager,
        attempts: inout Int
    ) async throws -> DownloadOutcome? {
        guard let info = source.info else { return nil }
        let platforms = FallbackTrackMatcher.platformPriority.filter {
            $0 != original.platform && info.sources[$0.rawValue] != nil
        }
        guard !platforms.isEmpty else { return nil }

        let keywordQuery = "\(original.name) \(original.singer)".trimmingCharacters(in: .whitespacesAndNewlines)
        let nameQuery = original.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var queries: [String] = []
        for query in [keywordQuery, nameQuery] where !query.isEmpty && !queries.contains(query) {
            queries.append(query)
        }

        // 限制换源尝试次数：避免多个平台、多个候选轮流超时把一首歌卡住十几分钟
        let maxAttempts = 8
        for platform in platforms {
            if cancelledTrackIDs.contains(original.id) { throw CancellationError() }
            let allowed = source.supportedQualities(for: platform)
            var ranked: [MusicTrack] = []
            for query in queries {
                if cancelledTrackIDs.contains(original.id) { throw CancellationError() }
                let candidates = (try? await SearchService.shared.search(
                    platform: platform, keyword: query, page: 1, limit: 10
                )) ?? []
                if cancelledTrackIDs.contains(original.id) { throw CancellationError() }
                ranked = FallbackTrackMatcher.rank(candidates, original: original)
                if !ranked.isEmpty { break }
            }
            for candidate in ranked.prefix(3) {
                if attempts >= maxAttempts { return nil }
                attempts += 1
                if cancelledTrackIDs.contains(original.id) { throw CancellationError() }
                let candidateQuality = candidate.effectiveQuality(preferred: preferred, allowed: allowed)
                do {
                    // 换源地址不走缓存，确保拿到的是最新可用地址
                    let urlString = try await source.musicURL(for: candidate, quality: candidateQuality, bypassCache: true)
                    if cancelledTrackIDs.contains(original.id) { throw CancellationError() }
                    _ = try await downloadResolved(
                        original: original,
                        usedTrack: candidate,
                        quality: candidateQuality,
                        urlString: urlString,
                        source: source
                    )
                    return DownloadOutcome(usedTrack: candidate, usedQuality: candidateQuality)
                } catch {
                    if cancelledTrackIDs.contains(original.id) { throw CancellationError() }
                    source.invalidateMusicURL(for: candidate, quality: candidateQuality)
                    DebugLog.write("[DL] fallback candidate failed \(platform.rawValue) \(candidate.name)/\(candidate.singer): \(error.localizedDescription)")
                }
            }
        }
        return nil
    }

    /// 拿到可用地址后的实际下载、封面、元数据与记录落盘。
    /// original 决定记录身份（歌单/已下载列表按原曲匹配），usedTrack 是实际提供音频的音源曲目。
    @MainActor
    @discardableResult
    private func downloadResolved(
        original: MusicTrack,
        usedTrack: MusicTrack,
        quality: AudioQuality,
        urlString: String,
        source: SourceManager
    ) async throws -> DownloadRecord {
        guard let remoteURL = URL(string: urlString) else {
            throw AppError.message("音源返回的下载地址无效")
        }

        let fileExtension = Self.fileExtension(for: remoteURL, mimeType: nil)
        let safeID = Self.safeFileComponent(original.id)
        let fileName = "\(safeID).\(fileExtension)"
        let destination = directory.appendingPathComponent(fileName)

        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 60
        let expected = Self.expectedBytes(interval: original.interval, quality: quality)
        let maxBytes = max(expected * 3, 50 * 1024 * 1024)
        let job = BackgroundDownloadJob(
            trackID: original.id,
            destinationName: fileName,
            expectedBytes: expected,
            maxBytes: maxBytes,
            original: MusicTrackSnapshot(original),
            used: MusicTrackSnapshot(usedTrack),
            quality: quality.rawValue,
            createdAt: Date()
        )
        let (downloadedURL, response) = try await downloadFile(
            request: request,
            to: destination,
            expectedBytes: expected,
            maxBytes: maxBytes,
            trackID: original.id,
            job: job
        )
        return try await finalizeDownloadedFile(
            original: original,
            usedTrack: usedTrack,
            quality: quality,
            downloadedURL: downloadedURL,
            fileName: fileName,
            response: response,
            source: source
        )
    }

    /// 下载完成后的统一收尾：校验、扩展名修正、封面、记录与元数据写入。
    /// source 为 nil 时（后台被系统回收后恢复的任务）跳过元数据内嵌，留给下次启动 backfill 补齐。
    @MainActor
    @discardableResult
    private func finalizeDownloadedFile(
        original: MusicTrack,
        usedTrack: MusicTrack,
        quality: AudioQuality,
        downloadedURL: URL,
        fileName: String,
        response: URLResponse?,
        source: SourceManager?
    ) async throws -> DownloadRecord {
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            try? fileManager.removeItem(at: downloadedURL)
            throw AppError.message("下载失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）")
        }
        // 先校验临时文件，确认是有效音频后再覆盖目标文件，避免坏响应把旧文件删掉
        let downloadedAttributes = try? fileManager.attributesOfItem(atPath: downloadedURL.path)
        let size = (downloadedAttributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 100_000 else {
            try? fileManager.removeItem(at: downloadedURL)
            throw AppError.message("下载内容异常，请稍后重试")
        }
        let destination = directory.appendingPathComponent(fileName)
        if downloadedURL != destination {
            try? fileManager.removeItem(at: destination)
            do {
                try fileManager.moveItem(at: downloadedURL, to: destination)
            } catch {
                try? fileManager.removeItem(at: downloadedURL)
                throw error
            }
        }

        // URL 扩展名可能缺失或不准：按文件头修正扩展名，避免 M4A/FLAC 被当成 MP3 写入 ID3
        var finalFileName = fileName
        let safeID = Self.safeFileComponent(original.id)
        let fileExtension = (fileName as NSString).pathExtension.lowercased()
        let sniffedExtension = Self.detectAudioExtension(at: destination)
        if let sniffedExtension, sniffedExtension != fileExtension {
            let renamedName = "\(safeID).\(sniffedExtension)"
            let renamedURL = directory.appendingPathComponent(renamedName)
            try? fileManager.removeItem(at: renamedURL)
            if (try? fileManager.moveItem(at: destination, to: renamedURL)) != nil {
                finalFileName = renamedName
            }
        }

        var coverFileName: String?
        let coverSource: URL?
        if let imageURL = usedTrack.displayImageURL {
            coverSource = imageURL
        } else {
            coverSource = await CoverService.shared.coverURL(for: usedTrack)
        }
        if let coverURL = coverSource {
            var coverRequest = URLRequest(url: coverURL)
            coverRequest.timeoutInterval = 15
            if let (data, response) = try? await LimitedHTTP.data(coverRequest, maxBytes: 10 * 1024 * 1024, session: LimitedHTTP.ephemeral),
               let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty {
                let name = "\(safeID).jpg"
                try? data.write(to: directory.appendingPathComponent(name), options: [.atomic])
                coverFileName = name
            }
        }

        for old in records where matches(old, original) {
            // 同名文件就是刚下载的新文件，不能删
            if old.fileName != finalFileName {
                try? fileManager.removeItem(at: fileURL(old))
            }
            if old.coverFileName != coverFileName, let oldCover = old.coverFileName {
                try? fileManager.removeItem(at: directory.appendingPathComponent(oldCover))
            }
        }
        var record = DownloadRecord(
            id: original.id,
            platform: original.platform,
            songmid: original.songmid,
            name: original.name,
            singer: original.singer,
            albumName: original.albumName,
            albumId: original.albumId,
            interval: original.interval,
            quality: quality.rawValue,
            fileName: finalFileName,
            coverFileName: coverFileName,
            fileSize: size,
            downloadedAt: Date(),
            metadataEmbedded: false,
            sourcePlatform: usedTrack.platform == original.platform ? nil : usedTrack.platform.rawValue
        )
        if let source {
            record.metadataEmbedded = await embedMetadata(for: record, track: original, source: source)
        }
        if record.metadataEmbedded == true,
           let attributes = try? fileManager.attributesOfItem(atPath: fileURL(record).path),
           let newSize = (attributes[.size] as? NSNumber)?.int64Value {
            record.fileSize = newSize
        }
        records.removeAll { matches($0, original) }
        records.insert(record, at: 0)
        save()
        return record
    }

    /// 用后台 URLSession 下载：App 切后台/被挂起时由系统守护进程继续下载，返回临时落盘位置与响应
    @MainActor
    private func downloadFile(
        request: URLRequest,
        to destination: URL,
        expectedBytes: Int64,
        maxBytes: Int64,
        trackID: String,
        job: BackgroundDownloadJob
    ) async throws -> (URL, URLResponse?) {
        let session = ensureBackgroundSession()
        return try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: request)
            // 后台 delegate 在 didFinishDownloadingTo 里按 taskDescription 命名临时文件
            task.taskDescription = destination.lastPathComponent
            self.backgroundContinuations[task.taskIdentifier] = continuation
            self.backgroundJobs[task.taskIdentifier] = job
            self.saveBackgroundJobs()
            self.activeTask = task
            task.resume()
        }
    }

    // MARK: - 后台 URLSession 回调（BackgroundDownloadDelegate 切回主线程后调用）

    @MainActor
    func handleBackgroundURLSessionEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.backgroundSessionIdentifier else {
            completionHandler()
            return
        }
        // 极端情况下系统连续投递两次事件：先结束旧的 completionHandler，避免系统一直等不到回调
        if let previous = backgroundEventCompletion {
            backgroundEventCompletion = nil
            previous()
        }
        backgroundEventCompletion = completionHandler
        _ = ensureBackgroundSession()
    }

    @MainActor
    func handleBackgroundEventsFinished() {
        let completion = backgroundEventCompletion
        backgroundEventCompletion = nil
        completion?()
    }

    @MainActor
    func handleBackgroundProgress(
        taskIdentifier: Int,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let job = backgroundJobs[taskIdentifier] else { return }
        if job.maxBytes > 0, totalBytesWritten > job.maxBytes {
            if activeTask?.taskIdentifier == taskIdentifier {
                activeTask?.cancel()
            } else if let session = backgroundSession {
                // 后台被系统唤醒恢复的任务没有 activeTask，需要从 session 里找到它再取消
                Task {
                    let tasks = await session.allTasks
                    if let task = tasks.first(where: { $0.taskIdentifier == taskIdentifier }) {
                        DebugLog.write("[DL] cancel oversized background task \(job.trackID)")
                        task.cancel()
                    }
                }
            }
            return
        }
        guard currentTrack?.id == job.trackID else { return }
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : job.expectedBytes
        guard total > 0 else { return }
        let value = min(max(Double(totalBytesWritten) / Double(total), 0), 0.99)
        let now = Date()
        if value < 1, now.timeIntervalSince(lastProgressPublish) < 0.2 { return }
        lastProgressPublish = now
        progressModel.fraction = value
    }

    @MainActor
    func handleBackgroundFinished(taskIdentifier: Int, result: Result<URL, Error>, response: URLResponse?) {
        if activeTask?.taskIdentifier == taskIdentifier {
            activeTask = nil
        }
        guard let job = backgroundJobs.removeValue(forKey: taskIdentifier) else {
            if case .success(let url) = result {
                try? fileManager.removeItem(at: url)
            }
            return
        }
        saveBackgroundJobs()
        beginFinalizeAssertion()
        if let continuation = backgroundContinuations.removeValue(forKey: taskIdentifier) {
            switch result {
            case .success(let url):
                continuation.resume(returning: (url, response))
            case .failure(let error):
                continuation.resume(throwing: error)
            }
            return
        }
        // App 曾在后台被系统回收：没有等待中的 continuation，独立完成校验、封面与记录落盘
        DebugLog.write("[DL] recover background job \(job.trackID)")
        Task { [weak self] in
            guard let self else { return }
            await self.finishRecoveredBackgroundDownload(job: job, result: result, response: response)
            self.endFinalizeAssertion()
        }
    }

    @MainActor
    func handleBackgroundFailed(taskIdentifier: Int, error: Error) {
        if activeTask?.taskIdentifier == taskIdentifier {
            activeTask = nil
        }
        let job = backgroundJobs.removeValue(forKey: taskIdentifier)
        if job != nil {
            saveBackgroundJobs()
            if let job {
                try? fileManager.removeItem(at: directory.appendingPathComponent("\(job.destinationName).download"))
            }
        }
        if let continuation = backgroundContinuations.removeValue(forKey: taskIdentifier) {
            continuation.resume(throwing: error)
            return
        }
        guard let job, let original = job.original.musicTrack else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        DebugLog.write("[DL] recovered task failed \(original.name) \(error.localizedDescription)")
        errorMessage = "《\(original.name)》下载失败：\(error.localizedDescription)"
        appendHistory(track: original, success: false, message: error.localizedDescription)
    }

    /// App 被系统回收后重新唤醒时，没有 runQueue 等待中的任务：独立完成收尾
    @MainActor
    private func finishRecoveredBackgroundDownload(
        job: BackgroundDownloadJob,
        result: Result<URL, Error>,
        response: URLResponse?
    ) async {
        guard let original = job.original.musicTrack, let used = job.used.musicTrack else {
            DebugLog.write("[DL] recover failed: invalid snapshot \(job.trackID)")
            errorMessage = "有下载任务信息异常，请重新下载"
            await resumePendingInBackgroundIfNeeded()
            return
        }
        guard case .success(let downloadedURL) = result else {
            if case .failure(let error) = result {
                DebugLog.write("[DL] recover fail \(original.name) \(error.localizedDescription)")
                errorMessage = "《\(original.name)》下载失败：\(error.localizedDescription)"
                appendHistory(track: original, success: false, message: error.localizedDescription)
            }
            await resumePendingInBackgroundIfNeeded()
            return
        }
        do {
            let quality = AudioQuality(rawValue: job.quality) ?? .k320
            _ = try await finalizeDownloadedFile(
                original: original,
                usedTrack: used,
                quality: quality,
                downloadedURL: downloadedURL,
                fileName: job.destinationName,
                response: response,
                source: nil
            )
            if used.platform != original.platform {
                let note = "已换用 \(used.platform.title) 音源"
                DebugLog.write("[DL] recovered \(original.name) (\(note))")
                appendHistory(track: original, success: true, message: note)
                TipCenter.shared.show("《\(original.name)》下载完成（\(note)）", symbol: "arrow.down.circle.fill", tint: .green)
            } else {
                DebugLog.write("[DL] recovered \(original.name)")
                appendHistory(track: original, success: true, message: nil)
                TipCenter.shared.show("《\(original.name)》下载完成", symbol: "arrow.down.circle.fill", tint: .green)
            }
        } catch {
            try? fileManager.removeItem(at: downloadedURL)
            DebugLog.write("[DL] recover fail \(original.name) \(error.localizedDescription)")
            errorMessage = "《\(original.name)》下载失败：\(error.localizedDescription)"
            appendHistory(track: original, success: false, message: error.localizedDescription)
        }
        // 系统唤醒后如果队列里还有待下载歌曲，趁后台执行时间继续处理
        await resumePendingInBackgroundIfNeeded()
    }

    /// 后台被系统唤醒收尾后继续处理 pending 队列（与前台 resumePendingIfNeeded 的区别：直接在当前任务里跑完，保持后台断言有效）
    @MainActor
    private func resumePendingInBackgroundIfNeeded() async {
        guard !pending.isEmpty, !workerRunning, let source = workerSource ?? sourceManager else { return }
        await source.reloadIfNeeded()
        guard source.info != nil else { return }
        let filtered = pending.filter { track in
            !records.contains { matches($0, track) }
        }
        if filtered.count != pending.count {
            pending = filtered
            savePending()
        }
        guard !pending.isEmpty else { return }
        workerSource = source
        DebugLog.write("[DL] resume pending in background count=\(pending.count)")
        await runQueue()
    }

    /// 下载完成后申请一小段后台执行时间，用于封面下载、元数据写入与启动下一首
    private func beginFinalizeAssertion() {
        // 已有断言时先结束旧的再重新申请，相当于续期，避免长队列被 30 秒限制挂起
        if backgroundTaskAssertion != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskAssertion)
            backgroundTaskAssertion = .invalid
        }
        var identifier: UIBackgroundTaskIdentifier = .invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: "SONORA.DownloadFinalize") { [weak self] in
            Task { @MainActor in
                guard let self, self.backgroundTaskAssertion == identifier else { return }
                self.endFinalizeAssertion()
            }
        }
        backgroundTaskAssertion = identifier
    }

    private func endFinalizeAssertion() {
        guard backgroundTaskAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskAssertion)
        backgroundTaskAssertion = .invalid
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
        remove(ids: [record.id])
    }

    func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let targets = records.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        targets.forEach { deleteFiles(for: $0) }
        records.removeAll { ids.contains($0.id) }
        save()
        removeSuccessHistory(for: targets)
    }

    func removeAll() {
        let targets = records
        targets.forEach { deleteFiles(for: $0) }
        records.removeAll()
        save()
        removeSuccessHistory(for: targets)
    }

    /// 删除下载记录后同步移除对应的成功历史，否则 enqueue 的“已下载过”拦截会让用户无法重新下载
    private func removeSuccessHistory(for targets: [DownloadRecord]) {
        guard !targets.isEmpty, !history.isEmpty else { return }
        let targetIDs = Set(targets.map(\.id))
        let before = history.count
        history.removeAll { entry in
            guard entry.success else { return false }
            if targetIDs.contains(entry.trackID) { return true }
            return targets.contains { record in
                Self.isSameSong(
                    record.musicTrack,
                    name: entry.name,
                    singer: entry.singer,
                    album: entry.albumName ?? record.albumName
                )
            }
        }
        if history.count != before { saveHistory() }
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
            let existing = decoded.filter { fileManager.fileExists(atPath: fileURL($0).path) }
            records = existing
            // 记录可能被外部删除/过滤，顺手清理不再被引用的封面文件
            cleanOrphanCovers(keeping: existing)
        } catch {
            DebugLog.write("[DL] load metadata failed \(error.localizedDescription)")
            backupCorruptFile(at: metadataURL, fileManager: fileManager)
        }
    }

    /// 清理不再被任何下载记录引用的封面文件（仅限图片扩展名；元数据损坏时不会走到这里）
    private func cleanOrphanCovers(keeping records: [DownloadRecord]) {
        let keep = Set(records.compactMap(\.coverFileName) + records.map(\.fileName))
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where !keep.contains(name) {
            let ext = (name as NSString).pathExtension.lowercased()
            guard ext == "jpg" || ext == "jpeg" || ext == "png" else { continue }
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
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

    /// 按文件头识别真实音频格式（下载地址扩展名缺失时用于修正）
    private static func detectAudioExtension(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count >= 8 else { return nil }
        let bytes = [UInt8](head)
        if bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 { return "flac" }
        if bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 { return "mp3" }
        if bytes[0] == 0xFF, (bytes[1] & 0xE0) == 0xE0 {
            // MPEG layer bits 为 00 表示 ADTS AAC，其余为 MPEG Audio（MP3）
            let layer = (bytes[1] >> 1) & 0x03
            return layer == 0 ? "aac" : "mp3"
        }
        if bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 { return "m4a" }
        return nil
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

    private var storage: [String: (value: String, storedAt: Date)] = [:]
    private var order: [String] = []
    private let limit = 200
    /// 音源返回的播放地址通常带时效签名，超过 10 分钟视为过期，重新向音源请求
    private let ttl: TimeInterval = 600

    var count: Int { storage.count }

    func value(for key: String) -> String? {
        guard let entry = storage[key] else { return nil }
        if Date().timeIntervalSince(entry.storedAt) > ttl {
            storage.removeValue(forKey: key)
            order.removeAll { $0 == key }
            return nil
        }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
        return entry.value
    }

    func set(_ value: String, for key: String) {
        storage[key] = (value, Date())
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
        order.append(key)
        while order.count > limit {
            let old = order.removeFirst()
            storage.removeValue(forKey: old)
        }
    }

    /// 地址失效（下载/播放失败）时移除对应缓存，避免重试时继续拿到同一个坏地址
    func remove(_ key: String) {
        storage.removeValue(forKey: key)
        order.removeAll { $0 == key }
    }

    func clear() {
        storage.removeAll()
        order.removeAll()
    }
}

// MARK: - Cover disk cache

/// 封面磁盘缓存：与内存 NSCache 组成两级缓存。
/// 按图片 URL 的 SHA256 落盘，总量上限 200MB，超出时按最近使用时间淘汰。
actor CoverDiskCache {
    static let shared = CoverDiskCache()

    private let directory: URL
    private let maxBytes: Int64
    private var totalBytes: Int64 = 0
    private var indexed = false

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        directory = base.appendingPathComponent("CoverImages", isDirectory: true)
        maxBytes = 200 * 1024 * 1024
    }

    static func key(for url: URL) -> String {
        SHA256.hash(data: Data(normalizedURLString(url).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 归一化缓存键：网易云图片 CDN 会在 p1/p2 等节点间轮换，同一张图的路径完全相同，
    /// 只按路径 + 查询参数取键，避免同一张封面因域名不同在磁盘上重复存多份，
    /// 同时区分不同 param 尺寸（300y300 / 800y800）的缩略图
    private static func normalizedURLString(_ url: URL) -> String {
        guard let host = url.host?.lowercased() else { return url.absoluteString }
        if host.hasSuffix(".music.126.net") {
            let query = url.query.map { "?" + $0 } ?? ""
            return "wy:" + url.path + query
        }
        return url.absoluteString
    }

    private func fileURL(for key: String) -> URL {
        directory.appendingPathComponent(key)
    }

    private func ensureIndexed() {
        guard !indexed else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return
        }
        indexed = true
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [])) ?? []
        totalBytes = files.reduce(Int64(0)) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    func data(for key: String) -> Data? {
        ensureIndexed()
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        // 更新访问时间，供 LRU 淘汰使用
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func store(_ data: Data, for key: String) {
        ensureIndexed()
        let fm = FileManager.default
        let url = fileURL(for: key)
        let oldSize = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            return
        }
        totalBytes += Int64(data.count) - oldSize
        trimIfNeeded()
    }

    private func trimIfNeeded() {
        guard totalBytes > maxBytes else { return }
        let before = totalBytes
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [])) ?? []
        let entries = files.compactMap { url -> (url: URL, date: Date, size: Int64)? in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, Int64(values.fileSize ?? 0))
        }.sorted { $0.date < $1.date }
        // 一次淘汰到上限的 80%，避免每次写入都触发扫描
        let target = Int64(Double(maxBytes) * 0.8)
        for entry in entries {
            if totalBytes <= target { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
            }
        }
        if totalBytes < 0 { totalBytes = 0 }
        DebugLog.write("[CACHE] cover disk trim \(before) -> \(totalBytes) bytes (limit \(maxBytes))")
    }

    func removeAll() {
        ensureIndexed()
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files {
                try? fm.removeItem(at: file)
            }
        }
        totalBytes = 0
    }

    func size() -> Int64 {
        ensureIndexed()
        return totalBytes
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

    /// payloadJSON 解析结果缓存：列表/歌单页会高频读取 musicTrack，避免每次重复 JSON 反序列化
    private static let payloadCache: NSCache<NSString, NSDictionary> = {
        let cache = NSCache<NSString, NSDictionary>()
        cache.countLimit = 500
        return cache
    }()

    static func clearPayloadCache() {
        payloadCache.removeAllObjects()
    }

    var payloadDictionary: [String: Any] {
        let key = payloadJSON as NSString
        if let cached = Self.payloadCache.object(forKey: key) as? [String: Any] {
            return cached
        }
        let dict = (try? JSONSerialization.jsonObject(with: Data(payloadJSON.utf8))) as? [String: Any] ?? [:]
        if !dict.isEmpty {
            Self.payloadCache.setObject(dict as NSDictionary, forKey: key, cost: payloadJSON.utf8.count)
        }
        return dict
    }

    /// 时长（秒）：优先 payload 里的 _interval，其次解析 interval 字符串；用于列表排序，避免构造 MusicTrack
    var duration: TimeInterval {
        if let value = payloadDictionary["_interval"] as? NSNumber, value.doubleValue > 0 {
            return value.doubleValue
        }
        let parts = interval.split(separator: ":").compactMap { Double($0) }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        return 0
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
                backupCorruptFile(at: fileURL, fileManager: fileManager)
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

    /// 批量删除（搜索过滤后一次删除）：只写一次磁盘
    func delete(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let before = playlists.count
        playlists.removeAll { ids.contains($0.id) }
        if playlists.count != before { save() }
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
                backupCorruptFile(at: fileURL, fileManager: fileManager)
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

    var clientMode: String {
        switch self {
        // LX 客户端视角：remote 是云端/服务端，local 是本机。
        // 云端完整数据覆盖本机，服务端回传云端歌单。
        case .pull: return "overwrite_remote_local_full"
        // 本机完整数据覆盖云端，服务端不返回列表数据。
        case .push: return "overwrite_local_remote_full"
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

    /// 解压上限：防止同步服务器返回 gzip 炸弹撑爆内存
    static func decompress(_ data: Data, maxOutput: Int = 32 * 1024 * 1024) -> Data? {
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
                if written > 0 {
                    output.append(buffer, count: written)
                    if output.count > maxOutput {
                        status = Z_DATA_ERROR
                        break
                    }
                }
            } while status == Z_OK
        }
        return status == Z_STREAM_END && output.count <= maxOutput ? output : nil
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
        // 大歌单经 gzip 后可能超过系统默认消息上限（约 1MB）
        socket.maximumMessageSize = 64 * 1024 * 1024
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }

        // receive() 本身没有超时：整个同步流程共用一个 60s 超时任务，到期 cancel socket 让 receive 立即返回。
        // 注意：任务被取消时必须直接返回，不能在取消后继续执行 socket.cancel —— 否则每处理完一条消息，
        // defer 取消超时任务后仍会误关 socket，导致后续 receive 报“Socket未连接”。
        let deadline = Date().addingTimeInterval(60)
        let deadlineTask = Task {
            do {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { deadlineTask.cancel() }
        while !finished && Date() < deadline {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                if Date() >= deadline {
                    throw LXSyncError.message("同步超时")
                }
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

    init() {
        serverURL = UserDefaults.standard.string(forKey: "lx.sync.serverURL") ?? ""
        password = KeychainStore.string(forKey: "lx.sync.password") ?? ""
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
        // 冲突弹窗期间本地可能又有改动：覆盖云端时以当前最新本地数据为准
        let localData = localListData(store: store)
        pendingConflict = nil
        pendingRemoteData = nil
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
                guard applyRemote(remote, store: store) else {
                    status = ""
                    errorMessage = "云端歌单数据格式不完整，未能覆盖本机"
                    return
                }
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

    /// 返回 false 表示云端数据结构不完整，未写入任何本地状态
    @discardableResult
    private func applyRemote(_ data: [String: Any], store: PlaylistStore) -> Bool {
        // 先校验必需字段：格式不完整时不写入任何本地状态，避免 extras 与歌单半更新
        guard let userList = data["userList"] as? [[String: Any]] else {
            DebugLog.write("[SYNC] applyRemote skipped: invalid userList")
            return false
        }
        saveExtras(data["defaultList"], key: "lx.sync.defaultList")
        saveExtras(data["loveList"], key: "lx.sync.loveList")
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
        return true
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

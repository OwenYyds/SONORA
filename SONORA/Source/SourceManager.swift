import Foundation

@MainActor
final class SourceManager: ObservableObject {
    @Published private(set) var stored: StoredSource?
    @Published private(set) var info: LXSourceInfo?
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?

    private var runtime: LXSourceRuntime?
    private let storageKey = "lxmusic.storedSource"

    init() {
        #if DEBUG
        if let remote = ProcessInfo.processInfo.environment["LX_AUTO_SOURCE_URL"],
           !remote.isEmpty {
            Task { await importScript(fromRemote: remote) }
            return
        }
        #endif
        if let data = UserDefaults.standard.data(forKey: storageKey) {
            do {
                let saved = try JSONDecoder().decode(StoredSource.self, from: data)
                stored = saved
                Task { await reloadIfNeeded() }
            } catch {
                DebugLog.write("[SOURCE] load stored source failed \(error.localizedDescription)")
            }
        }
    }

    var hasSource: Bool { stored != nil }
    var supportedPlatforms: [MusicPlatform] { info?.supportedPlatforms ?? [] }

    func supportedQualities(for platform: MusicPlatform) -> Set<AudioQuality> {
        guard let capability = info?.sources[platform.rawValue] else { return [] }
        return Set(capability.qualities.compactMap(AudioQuality.init(rawValue:)))
    }

    func reloadIfNeeded() async {
        guard stored != nil, info == nil, !isLoading else { return }
        await reload()
    }

    func importScript(from url: URL) async {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            try await install(data: data, suggestedName: url.lastPathComponent)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 通过链接导入。只把脚本保存到 App 容器，不写入工程。
    func importScript(fromRemote text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            errorMessage = "请填写 http(s) 开头的音源链接"
            return
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw AppError.message("音源链接请求失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）")
            }
            try await install(
                data: data,
                suggestedName: url.lastPathComponent.isEmpty ? "remote.js" : url.lastPathComponent,
                remoteURL: trimmed
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func install(data: Data, suggestedName: String, remoteURL: String? = nil) async throws {
        guard data.count <= 2_000_000, let text = String(data: data, encoding: .utf8) else {
            throw AppError.message("音源文件过大或不是 UTF-8 文本")
        }
        let previous = stored
        let fileName = try ScriptStore.importScript(data: data, originalName: suggestedName)
        let fallbackName = URL(fileURLWithPath: suggestedName).deletingPathExtension().lastPathComponent
        let metadata = Self.metadata(from: text, fallback: fallbackName.isEmpty ? "LX 音源" : fallbackName)
        var record = StoredSource(
            name: metadata.name,
            version: metadata.version,
            author: metadata.author,
            fileName: fileName
        )
        record.remoteURL = remoteURL ?? previous?.remoteURL
        record.updatedAt = Date()
        stored = record
        save()
        MusicURLCache.shared.clear()
        LyricCache.shared.clear()
        info = nil
        runtime = nil
        if let previous, previous.fileName != fileName {
            ScriptStore.delete(named: previous.fileName)
        }
        ScriptStore.removeAllExcept(named: fileName)
        await reload()
    }

    // MARK: - 自动更新

    var canAutoUpdate: Bool { stored?.remoteURL != nil }

    /// 音源更新结果，用于给用户一个明确的 tips
    enum UpdateResult {
        case skipped            // 没有链接来源，无法更新
        case upToDate
        case updated
        case failed(String)
    }

    /// 每次启动检查：用音源地址重新下载脚本，内容有变化就替换并重新加载
    @discardableResult
    func checkUpdateOnLaunch() async -> UpdateResult {
        guard let stored,
              let remote = stored.remoteURL,
              let url = URL(string: remote) else { return .skipped }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                DebugLog.write("[SOURCE] update skipped http=\(code)")
                return .failed("音源更新检查失败（HTTP \(code)）")
            }
            guard let newText = String(data: data, encoding: .utf8), !newText.isEmpty else {
                return .failed("音源更新内容为空")
            }
            let currentText = (try? ScriptStore.text(named: stored.fileName)) ?? ""
            guard newText != currentText else {
                DebugLog.write("[SOURCE] update checked, already latest")
                return .upToDate
            }
            let name = url.lastPathComponent.isEmpty ? "remote.js" : url.lastPathComponent
            try await install(data: data, suggestedName: name, remoteURL: remote)
            DebugLog.write("[SOURCE] updated from remote")
            return .updated
        } catch {
            DebugLog.write("[SOURCE] update failed \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    func reload() async {
        guard let stored else { return }
        isLoading = true
        errorMessage = nil
        info = nil
        runtime = nil
        do {
            let text = try ScriptStore.text(named: stored.fileName)
            let runtime = LXSourceRuntime(stored: stored, scriptText: text)
            let info = try await runtime.load()
            self.runtime = runtime
            self.info = info
            DebugLog.write("[SOURCE] loaded \(info.sources.keys.sorted())")
            for (key, cap) in info.sources.sorted(by: { $0.key < $1.key }) {
                DebugLog.write("[SOURCE] \(key) actions=\(cap.actions) qualities=\(cap.qualities)")
            }
            if info.sources.isEmpty {
                errorMessage = "音源没有声明任何可用平台"
            }
        } catch {
            errorMessage = error.localizedDescription
            DebugLog.write("[SOURCE] error \(error.localizedDescription)")
        }
        isLoading = false
    }

    func remove() {
        if let stored {
            ScriptStore.delete(named: stored.fileName)
        }
        stored = nil
        info = nil
        runtime = nil
        errorMessage = nil
        MusicURLCache.shared.clear()
        LyricCache.shared.clear()
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    func musicURL(for track: MusicTrack, quality: AudioQuality) async throws -> String {
        guard let runtime, let info, let stored else {
            throw AppError.message("请先在「音源」页导入 LX 音源")
        }
        guard info.sources[track.platform.rawValue] != nil else {
            throw AppError.message("当前音源不支持 \(track.platform.title)")
        }
        // 缓存键带上歌名与歌手：万一不同版本拿到同一个 songmid，也不会互相串用
        let cacheKey = [
            stored.id.uuidString,
            track.platform.rawValue,
            track.songmid,
            track.name,
            track.singer,
            quality.rawValue,
        ].joined(separator: "|")
        if let cached = MusicURLCache.shared.value(for: cacheKey) {
            return cached
        }
        let url = try await runtime.musicURL(
            source: track.platform.rawValue,
            musicInfo: track.payload,
            quality: quality.rawValue
        )
        MusicURLCache.shared.set(url, for: cacheKey)
        return url
    }

    func supportsLyric(for platform: MusicPlatform) -> Bool {
        info?.sources[platform.rawValue]?.actions.contains("lyric") ?? false
    }

    /// 请求歌词。返回 lyric / tlyric / rlyric / lxlyric 字段。
    func lyric(for track: MusicTrack) async throws -> [String: Any] {
        guard let runtime, let info, let stored else {
            throw AppError.message("请先在「音源」页导入 LX 音源")
        }
        guard let capability = info.sources[track.platform.rawValue] else {
            throw AppError.message("当前音源不支持 \(track.platform.title)")
        }
        guard capability.actions.contains("lyric") else {
            throw AppError.message("当前音源不支持歌词")
        }
        let cacheKey = [
            stored.id.uuidString,
            track.platform.rawValue,
            track.songmid,
            track.name,
            track.singer,
        ].joined(separator: "|")
        if let cached = LyricCache.shared.value(for: cacheKey) {
            return cached
        }
        let payload = try await runtime.lyric(
            source: track.platform.rawValue,
            musicInfo: track.payload
        )
        LyricCache.shared.set(payload, for: cacheKey)
        return payload
    }

    func dismissError() { errorMessage = nil }

    private func save() {
        guard let stored else { return }
        do {
            let data = try JSONEncoder().encode(stored)
            UserDefaults.standard.set(data, forKey: storageKey)
        } catch {
            DebugLog.write("[SOURCE] save stored source failed \(error.localizedDescription)")
        }
    }

    private static func metadata(from text: String, fallback: String) -> (name: String, version: String, author: String) {
        func value(_ key: String) -> String? {
            let pattern = "@\(key)[ \\t]+([^\\n\\r*]+)"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            let range = NSRange(text.startIndex..., in: text)
            guard let match = regex.firstMatch(in: text, range: range),
                  let resultRange = Range(match.range(at: 1), in: text) else { return nil }
            return text[resultRange].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (value("name") ?? fallback, value("version") ?? "", value("author") ?? "")
    }
}

enum ScriptStore {
    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("LXMusicSources", isDirectory: true)
    }

    static func importScript(data: Data, originalName: String) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileName = UUID().uuidString + ".js"
        let target = directory.appendingPathComponent(fileName)
        try data.write(to: target, options: [.atomic, .completeFileProtection])
        return fileName
    }

    static func text(named name: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func delete(named name: String) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }

    /// 清理除当前脚本外的历史文件，避免自动更新不断堆积
    static func removeAllExcept(named keep: String) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent != keep {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

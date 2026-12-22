import Foundation

@MainActor
final class SourceManager: ObservableObject {
    @Published private(set) var stored: StoredSource?
    @Published private(set) var info: LXSourceInfo?
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?

    private var runtime: LXSourceRuntime?
    private var pendingUpdateAlert: LXSourceUpdateAlert?
    private var isUpdatingSource = false
    private var updateTask: Task<Void, Never>?
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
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
        guard stored != nil, info == nil else { return }
        // 已有加载在进行中：等它结束后再判断，避免并发调用方（如下载入队）在加载期间
        // 看到 info == nil 就误判为「未加载音源」而直接失败。
        var waited = false
        while isLoading {
            waited = true
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                loadWaiters.append(continuation)
            }
        }
        guard stored != nil, info == nil else { return }
        // 刚等完一次失败的加载就不再立刻重试，避免多个等待者连续触发重复加载
        if waited, errorMessage != nil { return }
        await reload()
    }

    func importScript(from url: URL) async {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            // 读取前先检查文件大小，避免超大文件一次性读入内存
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            if let size = values?.fileSize, size > 2_000_000 {
                throw AppError.message("音源文件过大（超过 2MB）")
            }
            let data = try Data(contentsOf: url)
            try await install(data: data, suggestedName: url.lastPathComponent)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 通过链接导入。只把脚本保存到 App 容器，不写入工程。返回是否导入成功。
    @discardableResult
    func importScript(fromRemote text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            errorMessage = "请填写 http(s) 开头的音源链接"
            return false
        }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await fetchLimitedData(request, maxBytes: 2_000_000)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw AppError.message("音源链接请求失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）")
            }
            try await install(
                data: data,
                suggestedName: url.lastPathComponent.isEmpty ? "remote.js" : url.lastPathComponent,
                remoteURL: trimmed
            )
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// 复用 LimitedHTTP 的流式上限读取，并把超限错误转换成音源文件语境
    private func fetchLimitedData(_ request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
        do {
            return try await LimitedHTTP.data(request, maxBytes: maxBytes, session: LimitedHTTP.ephemeral)
        } catch AppError.message(let text) where text == "响应内容过大" {
            throw AppError.message("音源文件过大（超过 2MB）")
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

    // MARK: - 音源脚本自更新

    /// 脚本通过 LX `lx.send('updateAlert', ...)` 主动上报更新；不依赖 App 启动时抓取 remoteURL。
    private func receiveUpdateAlert(_ alert: LXSourceUpdateAlert) {
        guard !isUpdatingSource else { return }
        if isLoading {
            pendingUpdateAlert = alert
            return
        }
        handleUpdateAlert(alert)
    }

    private func consumePendingUpdateAlert() {
        guard let alert = pendingUpdateAlert else { return }
        pendingUpdateAlert = nil
        guard !isUpdatingSource else { return }
        handleUpdateAlert(alert)
    }

    private func handleUpdateAlert(_ alert: LXSourceUpdateAlert) {
        guard !isUpdatingSource else { return }
        isUpdatingSource = true
        updateTask?.cancel()
        updateTask = Task { @MainActor in
            await performScriptUpdate(alert)
            self.isUpdatingSource = false
            self.updateTask = nil
        }
    }

    private func performScriptUpdate(_ alert: LXSourceUpdateAlert) async {
        guard let stored else { return }
        let sourceID = stored.id
        DebugLog.write("[SOURCE] update alert name=\(stored.name) url=\(alert.updateUrl ?? "-") log=\(alert.log)")
        TipCenter.shared.show("检测到音源更新", symbol: "arrow.triangle.2.circlepath", tint: .blue)
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard !Task.isCancelled else { return }
        TipCenter.shared.show("音源正在更新", symbol: "arrow.down.circle", tint: .orange)

        do {
            let (data, downloadURL) = try await downloadUpdateScript(alert: alert, stored: stored)
            // 下载期间用户可能移除了音源或导入了新音源，旧更新不能覆盖新状态
            guard !Task.isCancelled, self.stored?.id == sourceID else {
                DebugLog.write("[SOURCE] update discarded: source changed")
                return
            }
            let suggestedName = downloadURL.lastPathComponent.isEmpty ? "remote.js" : downloadURL.lastPathComponent
            let remoteURL = stored.remoteURL ?? downloadURL.absoluteString
            try await install(data: data, suggestedName: suggestedName, remoteURL: remoteURL)
            TipCenter.shared.show("音源已更新", symbol: "checkmark.circle.fill", tint: .green)
            DebugLog.write("[SOURCE] script updated from \(downloadURL.absoluteString)")
        } catch {
            guard !Task.isCancelled else { return }
            TipCenter.shared.error("音源更新失败：\(error.localizedDescription)")
            DebugLog.write("[SOURCE] script update failed \(error.localizedDescription)")
        }
    }

    private func downloadUpdateScript(
        alert: LXSourceUpdateAlert,
        stored: StoredSource
    ) async throws -> (Data, URL) {
        var candidates: [URL] = []
        if let raw = alert.updateUrl, let url = URL(string: raw), isHTTPURL(url) {
            candidates.append(url)
        }
        if let raw = stored.remoteURL, let url = URL(string: raw), isHTTPURL(url),
           !candidates.contains(url) {
            candidates.append(url)
        }
        guard !candidates.isEmpty else {
            throw AppError.message("音源没有提供可下载的更新地址")
        }

        var lastError: Error?
        for url in candidates {
            do {
                let data = try await fetchSourceScript(url)
                return (data, url)
            } catch {
                lastError = error
                DebugLog.write("[SOURCE] update candidate failed \(url.absoluteString): \(error.localizedDescription)")
            }
        }
        throw lastError ?? AppError.message("音源更新失败")
    }

    private func fetchSourceScript(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await fetchLimitedData(request, maxBytes: 2_000_000)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AppError.message("音源更新请求失败（HTTP \(code)）")
        }
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw AppError.message("音源更新内容为空或不是 UTF-8 文本")
        }
        guard Self.looksLikeSourceScript(text) else {
            throw AppError.message("更新地址不是有效的音源脚本")
        }
        return data
    }

    private func isHTTPURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    private static func looksLikeSourceScript(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/*"),
              let end = trimmed.range(of: "*/") else { return false }
        let header = String(trimmed[..<end.lowerBound])
        return header.contains("@name")
    }

    func reload() async {
        // 已有加载进行中：等它结束后再按最新 stored 重新加载，避免导入新音源时 reload 被跳过
        while isLoading {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                loadWaiters.append(continuation)
            }
        }
        guard let stored else { return }
        let sourceID = stored.id
        isLoading = true
        defer {
            isLoading = false
            let waiters = loadWaiters
            loadWaiters.removeAll()
            waiters.forEach { $0.resume() }
            consumePendingUpdateAlert()
        }
        errorMessage = nil
        info = nil
        runtime = nil
        do {
            let text = try ScriptStore.text(named: stored.fileName)
            let runtime = LXSourceRuntime(stored: stored, scriptText: text) { [weak self] alert in
                Task { @MainActor in
                    self?.receiveUpdateAlert(alert)
                }
            }
            let info = try await runtime.load()
            guard self.stored?.id == sourceID else { return }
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
            guard self.stored?.id == sourceID else { return }
            errorMessage = error.localizedDescription
            DebugLog.write("[SOURCE] error \(error.localizedDescription)")
        }
    }

    func remove() {
        updateTask?.cancel()
        updateTask = nil
        isUpdatingSource = false
        pendingUpdateAlert = nil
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

    func musicURL(for track: MusicTrack, quality: AudioQuality, bypassCache: Bool = false) async throws -> String {
        guard let runtime, let info, let stored else {
            throw AppError.message("请先在「音源」页导入 LX 音源")
        }
        guard runtime.isUsable else {
            throw AppError.message("音源无响应，请在「音源」页重新加载音源")
        }
        guard info.sources[track.platform.rawValue] != nil else {
            throw AppError.message("当前音源不支持 \(track.platform.title)")
        }
        let cacheKey = musicURLCacheKey(for: track, quality: quality, sourceID: stored.id)
        if !bypassCache, let cached = MusicURLCache.shared.value(for: cacheKey) {
            DebugLog.write("[URL] cache hit \(track.platform.rawValue) \(track.name) [\(quality.rawValue)]")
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

    /// 播放/下载失败后清掉对应地址缓存，下一次请求会重新向音源获取，避免一直复用失效地址
    func invalidateMusicURL(for track: MusicTrack, quality: AudioQuality) {
        guard let stored else { return }
        MusicURLCache.shared.remove(musicURLCacheKey(for: track, quality: quality, sourceID: stored.id))
        DebugLog.write("[URL] invalidate \(track.platform.rawValue) \(track.name) [\(quality.rawValue)]")
    }

    // 缓存键带上歌名与歌手：万一不同版本拿到同一个 songmid，也不会互相串用
    private func musicURLCacheKey(for track: MusicTrack, quality: AudioQuality, sourceID: UUID) -> String {
        [
            sourceID.uuidString,
            track.platform.rawValue,
            track.songmid,
            track.name,
            track.singer,
            quality.rawValue,
        ].joined(separator: "|")
    }

    func supportsLyric(for platform: MusicPlatform) -> Bool {
        info?.sources[platform.rawValue]?.actions.contains("lyric") ?? false
    }

    /// 请求歌词。返回 lyric / tlyric / rlyric / lxlyric 字段。
    func lyric(for track: MusicTrack) async throws -> [String: Any] {
        guard let runtime, let info, let stored else {
            throw AppError.message("请先在「音源」页导入 LX 音源")
        }
        guard runtime.isUsable else {
            throw AppError.message("音源无响应，请在「音源」页重新加载音源")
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
        AppStoragePaths.directory(named: "LXMusicSources")
    }

    static func importScript(data: Data, originalName: String) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileName = UUID().uuidString + ".js"
        let target = directory.appendingPathComponent(fileName)
        try data.write(to: target, options: [.atomic, .completeFileProtection])
        return fileName
    }

    private static func safeName(_ name: String) -> String? {
        let last = URL(fileURLWithPath: name).lastPathComponent
        guard !last.isEmpty, last != ".", last != ".." else { return nil }
        return last
    }

    static func text(named name: String) throws -> String {
        guard let safe = safeName(name) else { throw AppError.message("音源文件名无效") }
        let url = directory.appendingPathComponent(safe)
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func delete(named name: String) {
        guard let safe = safeName(name) else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(safe))
    }

    /// 清理除当前脚本外的历史文件，避免自动更新不断堆积
    static func removeAllExcept(named keep: String) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent != keep {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

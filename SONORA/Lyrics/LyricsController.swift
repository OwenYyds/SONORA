import Foundation
import Combine

/// 歌词加载与缓存状态。高频播放时间不放在这里，避免驱动整个播放页重绘。
@MainActor
final class LyricsController: ObservableObject {
    @Published private(set) var document: LyricsDocument?
    @Published private(set) var status: LyricsStatus = .idle

    private(set) var loadedTrackID: String?
    private var loadedKey: String?
    private var loadToken = UUID()

    var hasLyrics: Bool {
        guard let document else { return false }
        return !document.isEmpty
    }

    private func cacheKey(for track: MusicTrack, source: SourceManager) -> String {
        let duration = track.duration
        let durationText = duration.isFinite && duration > 0
            ? String(Int(min(duration, 86_400).rounded()))
            : "0"
        return [
            // 解析结果也按音源隔离，切换音源后不会命中旧音源解析出的歌词
            source.stored?.id.uuidString ?? "none",
            track.platform.rawValue,
            track.songmid,
            track.name,
            track.singer,
            durationText,
        ].joined(separator: "|")
    }

    func clear() {
        loadToken = UUID()
        document = nil
        status = .idle
        loadedTrackID = nil
        loadedKey = nil
    }

    /// 加载歌词。同一首歌只请求一次，force 用于手动重试。
    func load(track: MusicTrack, source: SourceManager, force: Bool = false) async {
        let key = cacheKey(for: track, source: source)
        if !force, loadedKey == key, status == .loaded { return }
        if !force, loadedKey == key, case .loading = status { return }

        if !force, let cached = LyricCache.shared.document(for: key) {
            loadToken = UUID()
            loadedTrackID = track.id
            loadedKey = key
            document = cached
            status = .loaded
            return
        }

        let token = UUID()
        loadToken = token
        loadedTrackID = track.id
        loadedKey = key
        document = nil
        status = .loading

        do {
            let payload = try await LyricProvider.fetch(track: track, source: source)
            guard loadToken == token else { return }

            let lyric = (payload["lyric"] as? String) ?? ""
            let translation = (payload["tlyric"] as? String) ?? ""
            let wordLyric = (payload["lxlyric"] as? String) ?? ""
            let romanization = (payload["rlyric"] as? String) ?? (payload["romalrc"] as? String) ?? ""

            // 解析放后台线程：长歌词/大量逐字时间在主线程解析会卡播放页转场与滚动
            let parsed = await Task.detached(priority: .userInitiated) {
                LyricsParser.parse(
                    lyric: lyric,
                    translation: translation,
                    wordLyric: wordLyric,
                    romanization: romanization,
                    duration: track.duration > 0 ? track.duration : nil
                )
            }.value
            guard loadToken == token else { return }
            guard let parsed else {
                document = nil
                status = .unavailable("暂无歌词")
                DebugLog.write("[LYRIC] empty \(track.name)")
                return
            }

            LyricCache.shared.setDocument(parsed, for: key)
            document = parsed
            status = .loaded
            DebugLog.write("[LYRIC] loaded \(track.name) lines=\(parsed.lines.count) source=\(parsed.source)")
        } catch is CancellationError {
            // 切歌/页面消失导致的取消不应显示成“暂无歌词”；重置 loading 状态，避免同一首歌后续被跳过
            if loadToken == token, case .loading = status {
                status = .idle
            }
            return
        } catch {
            guard loadToken == token else { return }
            document = nil
            status = .unavailable((error as? LocalizedError)?.errorDescription ?? "暂无歌词")
            DebugLog.write("[LYRIC] failed \(track.name) \(error.localizedDescription)")
        }
    }
}

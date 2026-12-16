import Foundation
import Combine

/// 歌词加载与缓存状态。高频播放时间不放在这里，避免驱动整个播放页重绘。
@MainActor
final class LyricsController: ObservableObject {
    @Published private(set) var document: LyricsDocument?
    @Published private(set) var status: LyricsStatus = .idle

    private(set) var loadedTrackID: String?
    private var loadToken = UUID()

    var hasLyrics: Bool {
        guard let document else { return false }
        return !document.isEmpty
    }

    private func cacheKey(for track: MusicTrack) -> String {
        [
            track.platform.rawValue,
            track.songmid,
            track.name,
            track.singer,
            String(Int(track.duration.rounded())),
        ].joined(separator: "|")
    }

    func clear() {
        loadToken = UUID()
        document = nil
        status = .idle
        loadedTrackID = nil
    }

    /// 加载歌词。同一首歌只请求一次，force 用于手动重试。
    func load(track: MusicTrack, source: SourceManager, force: Bool = false) async {
        if !force, loadedTrackID == track.id, status == .loaded { return }
        if !force, loadedTrackID == track.id, case .loading = status { return }

        let key = cacheKey(for: track)
        if !force, let cached = LyricCache.shared.document(for: key) {
            loadToken = UUID()
            loadedTrackID = track.id
            document = cached
            status = .loaded
            return
        }

        let token = UUID()
        loadToken = token
        loadedTrackID = track.id
        document = nil
        status = .loading

        do {
            let payload = try await LyricProvider.fetch(track: track, source: source)
            guard loadToken == token else { return }

            let lyric = (payload["lyric"] as? String) ?? ""
            let translation = (payload["tlyric"] as? String) ?? ""
            let wordLyric = (payload["lxlyric"] as? String) ?? ""
            let romanization = (payload["rlyric"] as? String) ?? (payload["romalrc"] as? String) ?? ""

            guard let parsed = LyricsParser.parse(
                lyric: lyric,
                translation: translation,
                wordLyric: wordLyric,
                romanization: romanization,
                duration: track.duration > 0 ? track.duration : nil
            ) else {
                document = nil
                status = .unavailable("暂无歌词")
                DebugLog.write("[LYRIC] empty \(track.name)")
                return
            }

            LyricCache.shared.setDocument(parsed, for: key)
            document = parsed
            status = .loaded
            DebugLog.write("[LYRIC] loaded \(track.name) lines=\(parsed.lines.count) source=\(parsed.source)")
        } catch {
            guard loadToken == token else { return }
            document = nil
            status = .unavailable((error as? LocalizedError)?.errorDescription ?? "暂无歌词")
            DebugLog.write("[LYRIC] failed \(track.name) \(error.localizedDescription)")
        }
    }
}

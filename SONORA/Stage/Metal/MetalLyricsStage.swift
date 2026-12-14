import SwiftUI
import UIKit

/// Metal 歌词舞台（移植自 GlowMusic）：
/// - 120Hz 逐字扫光、长音辉光、滚屏弹簧物理
/// - 数据来自 LX 音源返回的 LRC / 逐字歌词
struct MetalLyricsView: View {
    @ObservedObject var lyrics: LyricsController
    @ObservedObject var player: PlayerEngine
    let track: MusicTrack?
    let coverImage: UIImage?

    @State private var controller = MetalLyricStageController()
    @State private var timelineSeq = 0
    @State private var loadedTrackID = ""

    var body: some View {
        MetalLyricStageView(controller: controller)
            .background(Color.clear)
            .task(id: track?.id) {
                await prepare()
            }
            .onChange(of: player.progress) { _, _ in
                pushClock()
            }
            // 60Hz 细粒度时钟：让逐字扫光跟得上实际演唱
            .onReceive(Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()) { _ in
                pushClock()
            }
            .onAppear {
                controller.onSeek = { time, _ in
                    guard player.duration > 0 else { return }
                    player.seek(to: min(max(time / player.duration, 0), 1))
                }
                controller.applyRenderProfile(.balanced)
                controller.setLyricsLayerVisible(true)
                pushClock()
            }
            .onDisappear {
                controller.setLyricsLayerVisible(false)
            }
    }

    private func prepare() async {
        guard let track else { return }
        // 等歌词加载完成
        for _ in 0..<40 where lyrics.rawLyric.isEmpty {
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let content = lyrics.rawLyric.isEmpty ? lyrics.rawWordLyric : lyrics.rawLyric
        guard !content.isEmpty else { return }

        let palette = coverImage.map { ArtworkCacheActor.extractPalette(from: $0) } ?? .defaultDarkVelvet
        controller.loadTrack(
            id: track.id,
            durationSec: max(1, player.duration),
            coverDataUrl: nil,
            lyricFormat: .lrc,
            lyricContent: content,
            translationLrc: lyrics.rawTranslation.isEmpty ? nil : lyrics.rawTranslation,
            manualGlowTrackKey: track.id,
            albumPalette: palette
        )
        loadedTrackID = track.id
        timelineSeq += 1
        controller.syncClock(
            trackKey: track.id,
            positionSec: player.preciseTime,
            durationSec: max(1, player.duration),
            isPlaying: player.isPlaying,
            timelineSeq: timelineSeq,
            discontinuity: true
        )
        controller.updateOptions(
            pausedVisual: !player.isPlaying,
            topInsetPx: 150,
            bottomInsetPx: 320
        )
    }

    private func pushClock() {
        guard let track, loadedTrackID == track.id else { return }
        timelineSeq += 1
        controller.syncClock(
            trackKey: track.id,
            positionSec: player.preciseTime,
            durationSec: max(1, player.duration),
            isPlaying: player.isPlaying,
            timelineSeq: timelineSeq
        )
        controller.updateOptions(
            pausedVisual: !player.isPlaying,
            topInsetPx: 150,
            bottomInsetPx: 320
        )
    }
}

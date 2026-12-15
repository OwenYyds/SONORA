import SwiftUI
import UIKit

/// Metal 歌词舞台（移植自 GlowMusic）：
/// - 120Hz 逐字扫光、长音辉光、滚屏弹簧物理
/// - 数据来自 LX 音源返回的 LRC / 逐字歌词
/// - controller 由外部持有（播放页常驻），切换 歌词/封面/播放列表 时只改可见性，
///   不再销毁重建 MTKView 与 Metal 渲染管线
struct MetalLyricsView: View {
    let controller: MetalLyricStageController
    @ObservedObject var lyrics: LyricsController
    @ObservedObject var player: PlayerEngine
    let track: MusicTrack?
    let coverImage: UIImage?
    /// 歌词层当前是否可见（播放页切到封面/待播清单时为 false）
    let isActive: Bool
    /// 播放页正在做展开/收起动画：暂停 Metal 渲染，避免和过渡动画抢 GPU
    var pauseRendering: Bool = false

    /// 用引用类型计数：60Hz 时钟推进不再触发 SwiftUI 重绘
    @State private var clock = MetalLyricsClock()

    var body: some View {
        MetalLyricStageView(controller: controller)
            .background(Color.clear)
            .opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .task(id: track?.id) {
                await prepare()
            }
            .onChange(of: isActive) { _, active in
                controller.setLyricsLayerVisible(active)
                controller.updateOptions(pausedVisual: !active || pauseRendering)
                if active, controller.loadedTrackID != (track?.id ?? "") {
                    Task { await prepare() }
                }
                pushClock()
            }
            .onChange(of: pauseRendering) { _, paused in
                controller.updateOptions(pausedVisual: !isActive || paused)
                if !paused { pushClock() }
            }
            // 60Hz 细粒度时钟：让逐字扫光跟得上实际演唱
            .onReceive(Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()) { _ in
                guard isActive else { return }
                pushClock()
            }
            .onAppear {
                controller.onSeek = { time, _ in
                    guard player.duration > 0 else { return }
                    player.seek(to: min(max(time / player.duration, 0), 1))
                }
                controller.applyRenderProfile(.balanced)
                controller.setLyricsLayerVisible(isActive)
                if controller.loadedTrackID != (track?.id ?? "") { Task { await prepare() } }
                pushClock()
            }
            .onDisappear {
                controller.setLyricsLayerVisible(false)
                controller.updateOptions(pausedVisual: true)
            }
    }

    /// 把当前曲目的歌词装进 Metal 舞台。
    /// 不要求歌词层可见：播放页收起时也预加载（渲染保持暂停），这样打开播放页时不再现建字形图集
    private func prepare() async {
        guard let track else { return }
        if controller.loadedTrackID != track.id {
            // 切歌：先清空舞台，避免继续显示上一首的歌词
            controller.loadTrack(
                id: track.id,
                durationSec: max(1, player.duration),
                coverDataUrl: nil,
                lyricFormat: .lrc,
                lyricContent: "",
                translationLrc: nil,
                manualGlowTrackKey: track.id,
                albumPalette: nil
            )
            // 等歌词控制器切换到当前曲目（避免拿到上一首残留的歌词文本）
            var waited = 0
            while lyrics.trackID != track.id
                    || lyrics.status == .loading
                    || lyrics.status == .idle {
                if waited >= 40 { break }
                try? await Task.sleep(nanoseconds: 150_000_000)
                waited += 1
            }
            guard controller.loadedTrackID == track.id else { return }
            let content = lyrics.rawLyric.isEmpty ? lyrics.rawWordLyric : lyrics.rawLyric
            // 无歌词：保持空白舞台（不显示上一首歌词）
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
        }
        clock.seq += 1
        controller.syncClock(
            trackKey: track.id,
            positionSec: player.preciseTime,
            durationSec: max(1, player.duration),
            isPlaying: player.isPlaying,
            timelineSeq: clock.seq,
            discontinuity: true
        )
        controller.updateOptions(
            pausedVisual: !isActive || pauseRendering,
            topInsetPx: 150,
            bottomInsetPx: 320
        )
    }

    private func pushClock() {
        guard isActive, let track, controller.loadedTrackID == track.id else { return }
        // 暂停时进度不变：跳过重复同步，避免 60Hz 空转
        let now = player.preciseTime
        let playing = player.isPlaying
        if !playing, !clock.wasPlaying, abs(now - clock.lastTime) < 0.001 { return }
        clock.wasPlaying = playing
        clock.lastTime = now
        clock.seq += 1
        controller.syncClock(
            trackKey: track.id,
            positionSec: now,
            durationSec: max(1, player.duration),
            isPlaying: playing,
            timelineSeq: clock.seq
        )
        controller.updateOptions(
            pausedVisual: !isActive || pauseRendering,
            topInsetPx: 150,
            bottomInsetPx: 320
        )
    }
}

/// 60Hz 歌词时钟序号（非 ObservableObject，不触发 SwiftUI 重绘）
final class MetalLyricsClock {
    var seq = 0
    var lastTime: Double = -1
    var wasPlaying = false
}

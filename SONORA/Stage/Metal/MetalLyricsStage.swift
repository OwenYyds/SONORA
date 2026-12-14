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
                if active {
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
                if isActive { Task { await prepare() } }
                pushClock()
            }
            .onDisappear {
                controller.setLyricsLayerVisible(false)
                controller.updateOptions(pausedVisual: true)
            }
    }

    private func prepare() async {
        guard isActive, let track else { return }
        if controller.loadedTrackID != track.id {
            // 等歌词加载完成
            for _ in 0..<40 where lyrics.rawLyric.isEmpty && lyrics.rawWordLyric.isEmpty {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard isActive else { return }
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
        // pausedVisual 表示「舞台不可见」而非「音乐暂停」：暂停播放时仍需静态显示歌词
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

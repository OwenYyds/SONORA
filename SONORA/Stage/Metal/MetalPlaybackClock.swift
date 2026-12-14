import Foundation
import QuartzCore

// MARK: - 严格单调锁相时钟（1:1 翻译自 src/core/clock.ts external 模式，原生支持 120Hz 零回跳插值与拖动实时对齐）

final class MetalPlaybackClock {
    /// 原版 Apple Music 逐字歌词视觉提前量（+0.10s，对齐原生 LyricsX 听感与扫光起唱提前，不改动进度条原始音频秒数）
    static let nativeLyricLeadSec: Double = 0.10

    private var duration: Double = 180
    private var playing: Bool = false
    private var timeOffsetSec: Double = 0

    private var lastTickSec: Double = CACurrentMediaTime()
    private var currentSec: Double = 0

    private var externalTargetAnchorSec: Double = 0
    private var externalTargetAnchorTime: Double = CACurrentMediaTime()
    private var hasExternalTarget: Bool = false
    private var lastExternalSeq: Int = -1
    private var lastExternalTrackKey: String = ""
    private var externalCalibrated: Bool = false

    func setTimeOffset(_ offsetSec: Double) {
        timeOffsetSec = offsetSec.isFinite ? offsetSec : 0
    }

    func loadExternal(durationSec: Double, initialPositionSec: Double = 0, isPlaying: Bool = false) {
        let now = CACurrentMediaTime()
        duration = max(1.0, durationSec > 0 ? durationSec : 180.0)
        playing = isPlaying
        currentSec = max(0, min(duration, initialPositionSec))
        lastTickSec = now
        externalTargetAnchorSec = currentSec
        externalTargetAnchorTime = now
        hasExternalTarget = false
        lastExternalSeq = -1
        externalCalibrated = false
    }

    private func hardSnapExternal(positionSec: Double, now: Double, calibrated: Bool) {
        let pos = max(0, min(duration, positionSec))
        currentSec = pos
        lastTickSec = now
        externalTargetAnchorSec = pos
        externalTargetAnchorTime = now
        hasExternalTarget = true
        externalCalibrated = calibrated
    }

    func syncExternal(
        positionSec: Double,
        isPlaying: Bool,
        durationSec: Double,
        timelineSeq: Int,
        positionCalibrated: Bool,
        trackKey: String
    ) {
        let now = CACurrentMediaTime()
        if durationSec > 1 {
            duration = durationSec
        }

        if playing {
            _ = getRawTime(nowSec: now)
        }

        if !trackKey.isEmpty && trackKey != lastExternalTrackKey {
            lastExternalTrackKey = trackKey
            lastExternalSeq = timelineSeq
            hardSnapExternal(positionSec: positionSec, now: now, calibrated: positionCalibrated)
            playing = isPlaying
            return
        }

        if isPlaying && playing && timelineSeq >= 0 && timelineSeq == lastExternalSeq && hasExternalTarget {
            return
        }

        let drift = positionSec - currentSec
        if !isPlaying || !playing {
            // 暂停/拖动预览/状态翻转立即精确对齐（双向支持，零延迟）
            hardSnapExternal(positionSec: positionSec, now: now, calibrated: positionCalibrated)
        } else if abs(drift) > 0.45 {
            // 超过 450ms 明显漂移（如起播缓冲、后台切回、系统音乐延时）直接硬锁相，杜绝逐字持续偏慢直到手动点句
            hardSnapExternal(positionSec: positionSec, now: now, calibrated: positionCalibrated)
        } else if positionCalibrated {
            externalTargetAnchorSec = max(0, positionSec)
            externalTargetAnchorTime = now
            hasExternalTarget = true
            externalCalibrated = true
        } else if !externalCalibrated {
            externalTargetAnchorSec = max(0, positionSec)
            externalTargetAnchorTime = now
            hasExternalTarget = true
        }

        if timelineSeq >= 0 {
            lastExternalSeq = timelineSeq
        }
        playing = isPlaying
    }

    var isPlaying: Bool { playing }

    func getRawTime(nowSec: Double = CACurrentMediaTime()) -> Double {
        if !playing {
            lastTickSec = nowSec
            return currentSec
        }

        let elapsed = max(0, nowSec - lastTickSec)
        lastTickSec = nowSec

        // 遇到切页/下拉控制中心/图集重绘等短暂掉帧（>0.25s）时，不再硬截断为 0.12s 导致永久落拍，
        // 直接按权威外部锚点或真实耗时追齐
        if elapsed > 0.25 {
            if hasExternalTarget {
                let targetNow = externalTargetAnchorSec + (nowSec - externalTargetAnchorTime)
                let snapped = max(currentSec, min(duration, targetNow))
                currentSec = snapped
                return snapped
            }
            let stepped = max(currentSec, min(duration, currentSec + min(2.0, elapsed)))
            currentSec = stepped
            return stepped
        }

        let dtSec = elapsed
        var rate = 1.0
        if hasExternalTarget {
            let targetNow = externalTargetAnchorSec + (nowSec - externalTargetAnchorTime)
            let err = targetNow - currentSec
            if abs(err) > 0.008 {
                // 更紧致的无感锁相环：8ms 死区 + 2.4× 比例增益，100~400ms 轻微落拍约 0.3~0.5s 内平滑追平
                rate = max(0.78, min(1.35, 1.0 + err * 2.4))
            }
        }
        let next = max(currentSec, min(duration, currentSec + dtSec * rate))
        currentSec = next
        return next
    }

    func getTime(nowSec: Double = CACurrentMediaTime()) -> Double {
        let raw = getRawTime(nowSec: nowSec)
        let lead = (playing || raw > 0.001) ? Self.nativeLyricLeadSec : 0.0
        return max(0, raw + lead + timeOffsetSec)
    }
}

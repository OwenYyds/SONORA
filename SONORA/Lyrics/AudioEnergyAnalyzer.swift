import Foundation
import AVFoundation
import MediaToolbox
import Accelerate

/// 通过 MTAudioProcessingTap 读取 AVPlayer 解码后的 PCM，用 vDSP 做 1024 点 FFT，
/// 输出低频 / 中低频 / 中高频 / 高频四段能量，供背景律动使用。
final class AudioEnergyAnalyzer: @unchecked Sendable {
    struct Energy: Equatable {
        var bass: Float = 0
        var lowMid: Float = 0
        var highMid: Float = 0
        var treble: Float = 0
        var overall: Float = 0

        static let zero = Energy()
    }

    private let lock = NSLock()
    private var latest = Energy()

    var energy: Energy {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    private var sampleRate: Double = 44_100
    private var channelCount: Int = 2
    private var isFloat = true
    private var isNonInterleaved = true
    private let fftSize = 1024
    private let log2n: vDSP_Length = 10
    private var fftSetup: FFTSetup?
    private var window: [Float] = []
    private var realp: [Float] = []
    private var imagp: [Float] = []
    private var magnitudes: [Float] = []
    private var samples: [Float] = []

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    func makeTap() -> MTAudioProcessingTap? {
        // tap 的生命周期由 AVPlayerItem 持有；让 tap 自己也强引用 analyzer，
        // 避免快速切歌/释放 item 时音频线程仍在使用已释放的 analyzer。
        let clientInfo = Unmanaged.passRetained(self).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: clientInfo,
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<AudioEnergyAnalyzer>.fromOpaque(storage).release()
            },
            prepare: { tap, _, processingFormat in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let analyzer = Unmanaged<AudioEnergyAnalyzer>.fromOpaque(storage).takeUnretainedValue()
                analyzer.prepare(format: processingFormat.pointee)
            },
            unprepare: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let analyzer = Unmanaged<AudioEnergyAnalyzer>.fromOpaque(storage).takeUnretainedValue()
                analyzer.unprepare()
            },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let analyzer = Unmanaged<AudioEnergyAnalyzer>.fromOpaque(storage).takeUnretainedValue()
                var sourceFlags: MTAudioProcessingTapFlags = 0
                var sourceFrames: CMItemCount = 0
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap,
                    numberFrames,
                    bufferListInOut,
                    &sourceFlags,
                    nil,
                    &sourceFrames
                )
                flagsOut.pointee = sourceFlags
                numberFramesOut.pointee = sourceFrames
                guard status == noErr, sourceFrames > 0 else { return }
                analyzer.process(bufferList: bufferListInOut, frames: Int(sourceFrames))
            }
        )

        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tap
        )
        guard status == noErr, let tap else {
            Unmanaged<AudioEnergyAnalyzer>.fromOpaque(clientInfo).release()
            return nil
        }
        return tap
    }

    private func prepare(format: AudioStreamBasicDescription) {
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 44_100
        channelCount = max(1, Int(format.mChannelsPerFrame))
        isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        isNonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        // 重复 prepare 时先释放旧 FFT setup，避免泄漏
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
            self.fftSetup = nil
        }
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        realp = [Float](repeating: 0, count: fftSize / 2)
        imagp = [Float](repeating: 0, count: fftSize / 2)
        magnitudes = [Float](repeating: 0, count: fftSize / 2)
        samples = [Float](repeating: 0, count: fftSize)
    }

    private func unprepare() {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
            self.fftSetup = nil
        }
    }

    private func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard isFloat, let fftSetup else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard let first = buffers.first, let data = first.mData else { return }

        let availableFrames = min(max(frames, 0), fftSize)
        guard availableFrames > 0 else { return }

        let floatCount = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        let stride = isNonInterleaved ? 1 : max(1, channelCount)
        guard floatCount >= availableFrames * stride else { return }

        let pointer = data.assumingMemoryBound(to: Float.self)
        for index in 0..<availableFrames {
            samples[index] = pointer[index * stride]
        }
        if availableFrames < fftSize {
            for index in availableFrames..<fftSize {
                samples[index] = 0
            }
        }

        // 加 Hann 窗并做 1024 点实数 FFT。
        vDSP_vmul(samples, 1, window, 1, &samples, 1, vDSP_Length(fftSize))
        let half = fftSize / 2
        for index in 0..<half {
            realp[index] = samples[index * 2]
            imagp[index] = samples[index * 2 + 1]
        }

        realp.withUnsafeMutableBufferPointer { realBuffer in
            imagp.withUnsafeMutableBufferPointer { imagBuffer in
                var split = DSPSplitComplex(
                    realp: realBuffer.baseAddress!,
                    imagp: imagBuffer.baseAddress!
                )
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(half))
            }
        }

        let binHz = sampleRate / Double(fftSize)
        var bass: Float = 0
        var lowMid: Float = 0
        var highMid: Float = 0
        var treble: Float = 0
        var bassCount: Float = 0
        var lowMidCount: Float = 0
        var highMidCount: Float = 0
        var trebleCount: Float = 0

        for index in 1..<half {
            let hz = Double(index) * binHz
            let magnitude = magnitudes[index]
            let power = magnitude * magnitude
            switch hz {
            case ..<150:
                bass += power
                bassCount += 1
            case ..<500:
                lowMid += power
                lowMidCount += 1
            case ..<2_000:
                highMid += power
                highMidCount += 1
            case ..<12_000:
                treble += power
                trebleCount += 1
            default:
                break
            }
        }

        func normalized(_ sum: Float, _ count: Float) -> Float {
            guard count > 0 else { return 0 }
            let rms = sqrt(sum / count)
            // 之前的 log1p 压缩过强，音乐正常响度下只有 0.03~0.3，背景几乎不动。
            // 用 sqrt 保留动态范围，让常规歌曲也能稳定落在 0.2~0.9。
            return min(1, max(0, sqrt(rms) * 0.28))
        }

        let bassValue = normalized(bass, bassCount)
        let lowMidValue = normalized(lowMid, lowMidCount)
        let highMidValue = normalized(highMid, highMidCount)
        let trebleValue = normalized(treble, trebleCount)
        let overall = (bassValue + lowMidValue + highMidValue + trebleValue) / 4

        lock.lock()
        latest.bass += (bassValue - latest.bass) * 0.28
        latest.lowMid += (lowMidValue - latest.lowMid) * 0.24
        latest.highMid += (highMidValue - latest.highMid) * 0.20
        latest.treble += (trebleValue - latest.treble) * 0.18
        latest.overall += (overall - latest.overall) * 0.22
        lock.unlock()
    }
}

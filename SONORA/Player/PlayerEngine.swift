import Foundation
import AVFoundation
import MediaPlayer
import MediaToolbox
import Combine
import UIKit

/// 高频播放进度（0.5s 一次）：单独拆出来，避免整个播放器状态变化触发全局视图重绘
@MainActor
final class PlayerProgress: ObservableObject {
    @Published var fraction: Double = 0
}

@MainActor
final class PlayerEngine: NSObject, ObservableObject {
    @Published private(set) var current: MusicTrack?
    /// 上次播放的歌曲：用于启动时迷你播放器的占位信息（不自动播放）
    @Published private(set) var lastPlayed: MusicTrack?
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentQuality: AudioQuality?
    /// 高频进度：由 progressModel 承载，PlayerEngine 自身不再因进度变化而重绘全部观察者
    let progressModel = PlayerProgress()
    var progress: Double { progressModel.fraction }
    @Published var errorMessage: String?

    var onPlaybackFinished: (() -> Void)?
    /// 音源返回的音频时长明显异常（如 13 秒广告片段）时回调，用于触发跨音源兜底
    var onInvalidDuration: ((MusicTrack) -> Void)?
    /// AVPlayer 加载失败（地址过期/404/格式不支持）时回调，用于触发跨音源兜底
    var onPlaybackFailed: ((MusicTrack) -> Void)?
    var onNextCommand: (() -> Void)?
    var onPreviousCommand: (() -> Void)?
    var nowPlayingQueueIndex: Int?
    var nowPlayingQueueCount: Int?
    private var hasFinished = false
    /// 同一个 item 只上报一次异常（广告短片 / 加载失败），避免重复触发兜底与重复 Tip
    private var didReportInvalidDuration = false
    private var didReportPlaybackFailed = false
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var artworkImage: UIImage?
    /// 与 artworkImage 配套的锁屏封面对象：周期进度回调每 0.5s 刷新 nowPlayingInfo 时直接复用
    private var artworkItem: MPMediaItemArtwork?
    private var audioAnalyzer: AudioEnergyAnalyzer?
    private var interruptionObserver: NSObjectProtocol?
    private var resumptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    /// 中断开始时是否正在播放：用户手动暂停时系统中断结束不应自动恢复
    private var wasPlayingBeforeInterruption = false
    /// category 只需配置一次：对已激活的会话重复 setCategory 可能触发会话停用/中断
    private var didConfigureAudioSession = false

    /// 供背景律动视图直接读取，不经过 @Published，避免高频刷新 SwiftUI。
    var audioEnergy: AudioEnergyAnalyzer.Energy {
        audioAnalyzer?.energy ?? .zero
    }

    override init() {
        super.init()
        loadLastPlayed()
        // 启动时只设置 category，不抢占音频会话；真正开始播放时再 setActive
        configureAudioSession(activate: false)
        configureRemoteCommands()
        observeAudioSession()
    }

    deinit {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let resumptionObserver {
            NotificationCenter.default.removeObserver(resumptionObserver)
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        artworkImage = nil
        artworkItem = nil
    }

    // MARK: - 上次播放记忆

    private static let lastPlayedKey = "lx.lastPlayedTrack"

    private func saveLastPlayed(_ track: MusicTrack) {
        let saved = SavedTrack(track: track)
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.lastPlayedKey)
        }
    }

    /// 恢复队列后同步占位曲目（迷你播放器 / 播放页显示）
    func setPlaceholderTrack(_ track: MusicTrack) {
        lastPlayed = track
        saveLastPlayed(track)
    }

    private func loadLastPlayed() {
        guard let data = UserDefaults.standard.data(forKey: Self.lastPlayedKey),
              let saved = try? JSONDecoder().decode(SavedTrack.self, from: data) else { return }
        lastPlayed = saved.musicTrack
    }

    // MARK: - Playback

    func play(track: MusicTrack, url: URL, quality: AudioQuality) {
        configureAudioSession()
        teardownPlayer()
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        self.player = player
        current = track
        lastPlayed = track
        saveLastPlayed(track)
        currentQuality = quality
        artworkImage = nil
        artworkItem = nil
        duration = track.duration
        progressModel.fraction = 0
        hasFinished = false
        didReportInvalidDuration = false
        didReportPlaybackFailed = false
        isLoading = true
        isPlaying = true
        errorMessage = nil
        // 新歌开始播放后，之前中断留下的恢复建议不再适用
        wasPlayingBeforeInterruption = false

        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                // 旧 item 的状态回调可能晚于切歌到达，不能覆盖当前歌曲的加载/时长状态。
                guard let self, self.player?.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    self.isLoading = false
                    let seconds = CMTimeGetSeconds(item.duration)
                    DebugLog.write("[PLAY] ready duration=\(seconds)")
                    if seconds.isFinite, seconds > 0 {
                        // 音源返回广告 / 试听片段：实际时长远小于歌曲应有长度
                        if let track = self.current, Self.isSuspiciouslyShort(actual: seconds, expected: track.duration) {
                            guard !self.didReportInvalidDuration else { return }
                            self.didReportInvalidDuration = true
                            DebugLog.write("[PLAY] suspicious short audio \(seconds)s for \(track.name) (expected \(track.duration)s)")
                            self.duration = seconds
                            // 广告/试听片段立即暂停，避免兜底搜索期间继续播放
                            self.player?.pause()
                            self.isPlaying = false
                            self.onInvalidDuration?(track)
                            return
                        }
                        self.duration = seconds
                    }
                    await self.attachAudioTapIfNeeded(to: item)
                    self.updateNowPlaying()
                case .failed:
                    self.isLoading = false
                    self.isPlaying = false
                    self.errorMessage = item.error?.localizedDescription ?? "音频加载失败"
                    DebugLog.write("[PLAY] failed \(String(describing: item.error))")
                    // 地址过期/404/格式不支持：交给协调器尝试跨音源兜底。
                    // 同一 item 已经按“广告短片”上报过时不再重复上报，避免两次兜底与重复 Tip。
                    guard !self.didReportInvalidDuration, !self.didReportPlaybackFailed else { return }
                    self.didReportPlaybackFailed = true
                    if let track = self.current {
                        self.onPlaybackFailed?(track)
                    }
                default:
                    break
                }
            }
        }

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                // 切歌后旧 player 的周期回调可能还在队列里，直接丢弃。
                guard let self, self.player?.currentItem === item else { return }
                let seconds = CMTimeGetSeconds(time)
                if self.duration > 0, seconds.isFinite {
                    self.progressModel.fraction = min(max(seconds / self.duration, 0), 1)
                    if self.isPlaying, !self.hasFinished, self.player?.currentItem === item,
                       seconds >= self.duration - 0.15 {
                        self.finishPlayback()
                    }
                }
                self.updateNowPlaying(elapsed: seconds.isFinite ? seconds : 0)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === item else { return }
                self.finishPlayback()
            }
        }

        player.play()
        updateNowPlaying()
        loadArtwork(for: track)
        #if DEBUG
        if ProcessInfo.processInfo.environment["LX_AUTO_SEEK_END"] == "1" {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                self?.seek(to: 0.995)
            }
        }
        #endif
    }

    /// 实际时长明显短于预期（如广告 / 试听片段）：预期 ≥ 60 秒，实际不到预期 60% 且不足 60 秒
    nonisolated static func isSuspiciouslyShort(actual: Double, expected: Double) -> Bool {
        guard expected >= 60 else { return false }
        return actual < min(60, expected * 0.6)
    }

    private func loadArtwork(for track: MusicTrack) {
        Task { [weak self] in
            guard let self, let image = await CoverService.shared.image(for: track) else {
                DebugLog.write("[ART] none")
                return
            }
            guard self.current?.id == track.id else { return }
            self.artworkImage = image
            self.artworkItem = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            DebugLog.write("[ART] loaded \(Int(image.size.width))x\(Int(image.size.height))")
            self.updateNowPlaying()
            let hasNowPlayingArtwork = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil
            DebugLog.write("[ART] nowPlayingArtwork=\(hasNowPlayingArtwork)")
        }
    }

    /// 兜底全部失败后停止播放，避免停在 13 秒广告片段上
    func stopForInvalidSource() {
        teardownPlayer()
        isPlaying = false
        isLoading = false
        current = nil
        currentQuality = nil
        duration = 0
        progressModel.fraction = 0
        artworkImage = nil
        artworkItem = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func toggle() {
        guard current != nil else { return }
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
        updateNowPlaying()
    }

    func resume() {
        guard let player else { return }
        if hasFinished {
            hasFinished = false
            progressModel.fraction = 0
            player.seek(to: .zero)
        }
        player.play()
        isPlaying = true
        updateNowPlaying()
    }

    /// 当前精确播放时间（秒）：用于歌词逐字同步，比 0.5s 一次的 progress 更细
    var preciseTime: Double {
        if let player, let t = player.currentTime().seconds as Double?, t.isFinite {
            return max(0, t)
        }
        return duration * progress
    }

    func seek(to fraction: Double) {
        guard duration > 0 else { return }
        seek(toSeconds: duration * min(max(fraction, 0), 1))
    }

    /// 跳到指定秒数（歌词点击跳转使用）。
    func seek(toSeconds seconds: Double) {
        guard let player, duration > 0 else { return }
        let clamped = min(max(seconds, 0), duration)
        let time = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: time)
        progressModel.fraction = clamped / duration
        if clamped < duration - 0.5 { hasFinished = false }
        updateNowPlaying(elapsed: clamped)
    }

    func stop() {
        teardownPlayer()
        current = nil
        currentQuality = nil
        isPlaying = false
        isLoading = false
        duration = 0
        progressModel.fraction = 0
        hasFinished = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        artworkImage = nil
        artworkItem = nil
    }

    func dismissError() { errorMessage = nil }

    private func attachAudioTapIfNeeded(to item: AVPlayerItem) async {
        guard item.audioMix == nil else { return }
        guard let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
              let track = tracks.first else { return }
        // 异步加载轨道期间可能已经切歌，避免把旧的 tap 挂到新 item 上。
        guard self.player?.currentItem === item else { return }
        let analyzer = AudioEnergyAnalyzer()
        guard let tap = analyzer.makeTap() else {
            DebugLog.write("[AUDIO] tap create failed")
            return
        }
        let input = AVMutableAudioMixInputParameters(track: track)
        input.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [input]
        item.audioMix = mix
        audioAnalyzer = analyzer
        DebugLog.write("[AUDIO] tap attached")
    }

    private func teardownPlayer() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
        audioAnalyzer = nil
        hasFinished = false
    }

    // MARK: - Audio session / remote

    private func configureAudioSession(activate: Bool = true) {
        let session = AVAudioSession.sharedInstance()
        // 仅在尚未配置或 category 被改动时才设置：对已激活的会话重复 setCategory 可能
        // 引发会话停用/中断，在锁屏切歌等后台场景下会表现为新歌没有声音。
        if !didConfigureAudioSession || session.category != .playback {
            do {
                try session.setCategory(.playback, mode: .default, options: [])
                didConfigureAudioSession = true
            } catch {
                DebugLog.write("[AUDIO] setCategory failed: \(error.localizedDescription)")
            }
        }
        if activate {
            do {
                try session.setActive(true)
            } catch {
                DebugLog.write("[AUDIO] setActive failed: \(error.localizedDescription)")
            }
        }
    }

    /// 监听音频会话中断（来电/Siri）与耳机拔出，保证播放状态与实际音频一致
    private func observeAudioSession() {
        let session = AVAudioSession.sharedInstance()
        // iOS 27+：用 didBecomeInactive + resumptionRecommendation 取代已弃用的 interruptionNotification
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleSessionInactive(note) }
        }
        resumptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.resumptionRecommendationNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let context = note.userInfo?[AVAudioSession.resumptionContextKey]
                as? AVAudioSession.ResumptionContext
            let shouldResume = context?.recommendation == .shouldResume
            Task { @MainActor in self?.handleResumptionRecommendation(shouldResume: shouldResume) }
        }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleRouteChange(note) }
        }
    }

    /// 音频会话被其它 App 打断（来电 / Siri / 其它播放器）：记录中断前是否在播放并暂停。
    ///
    /// 注意：App 在后台被系统挂起时，系统会停用音频会话，并在 App 重新运行时"延迟"送达这条通知。
    /// 锁屏切上一曲（或后台换源）会唤醒 App 并立刻开始播放新歌，如果此时把这条延迟的停用通知
    /// 当成新的中断去 `pause()`，刚切的新歌就会被误暂停，表现为"锁屏切歌后没有声音"。
    /// 因此只有真正被其它 App 打断（`interruptionContext != nil`）才暂停；App 主动停用或系统挂起
    /// 导致的停用一律忽略。
    private func handleSessionInactive(_ note: Notification) {
        let context = note.userInfo?[AVAudioSession.deactivationContextKey]
            as? AVAudioSession.DeactivationContext
        guard let context, context.interruptionContext != nil else {
            let source = context.map { String($0.source.rawValue) } ?? "nil"
            DebugLog.write("[AUDIO] ignore deactivation source=\(source) isPlaying=\(isPlaying)")
            return
        }
        let reason = context.interruptionContext.map { String($0.reason.rawValue) } ?? "nil"
        DebugLog.write("[AUDIO] interrupted reason=\(reason) isPlaying=\(isPlaying)")
        wasPlayingBeforeInterruption = isPlaying
        if isPlaying { pause() }
    }

    /// 系统给出恢复建议：仅当中断前确实在播放且系统建议恢复时才继续播放
    private func handleResumptionRecommendation(shouldResume: Bool) {
        let wasPlaying = wasPlayingBeforeInterruption
        wasPlayingBeforeInterruption = false
        if shouldResume, wasPlaying {
            resume()
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
              isPlaying else { return }
        // 耳机拔出后暂停，避免外放突然响起
        pause()
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onNextCommand?() }
            return .success
        }
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPreviousCommand?() }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in
                guard self.duration > 0 else { return }
                self.seek(to: event.positionTime / self.duration)
            }
            return .success
        }
    }

    private func finishPlayback() {
        guard !hasFinished else { return }
        hasFinished = true
        isPlaying = false
        progressModel.fraction = 1
        updateNowPlaying(elapsed: duration)
        DebugLog.write("[END] \(current?.name ?? "")")
        onPlaybackFinished?()
    }

    private func updateNowPlaying(elapsed: Double? = nil) {
        guard let current else { return }
        let time = elapsed ?? (duration * progress)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: current.name,
            MPMediaItemPropertyArtist: current.singer,
            MPMediaItemPropertyAlbumTitle: current.albumName,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let nowPlayingQueueIndex {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = nowPlayingQueueIndex
        }
        if let nowPlayingQueueCount {
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = nowPlayingQueueCount
        }
        if let artworkItem {
            info[MPMediaItemPropertyArtwork] = artworkItem
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

}

// MARK: - Playback queue

/// 循环模式：关闭 / 列表循环 / 单曲循环
enum RepeatMode: String, CaseIterable, Identifiable {
    case off
    case all
    case one

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "不循环"
        case .all: return "列表循环"
        case .one: return "单曲循环"
        }
    }

    var systemImage: String {
        switch self {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }
}

@MainActor
final class PlaybackCoordinator: ObservableObject {
    @Published private(set) var queue: [MusicTrack] = []
    @Published private(set) var currentIndex = 0
    @Published var errorMessage: String?
    @Published var isShuffle: Bool {
        didSet { UserDefaults.standard.set(isShuffle, forKey: "lx.isShuffle") }
    }
    @Published var repeatMode: RepeatMode {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "lx.repeatMode") }
    }

    private let player: PlayerEngine
    private let sources: SourceManager
    private let downloads: DownloadManager
    private var isAutoAdvancing = false
    /// 每次用户/自动切歌递增；异步取地址和跨音源兜底只在 token 仍有效时才能落地。
    private var playbackGeneration = 0
    private var cancellables = Set<AnyCancellable>()

    init(player: PlayerEngine, sources: SourceManager, downloads: DownloadManager) {
        self.player = player
        self.sources = sources
        self.downloads = downloads
        isShuffle = UserDefaults.standard.bool(forKey: "lx.isShuffle")
        repeatMode = RepeatMode(rawValue: UserDefaults.standard.string(forKey: "lx.repeatMode") ?? "") ?? .off
        restoreQueue()
        // 转发播放器状态变化，让依赖 coordinator.isPlaying 的列表行随播放/暂停/缓冲刷新
        player.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        player.onPlaybackFinished = { [weak self] in
            guard let self else { return }
            Task { @MainActor in await self.handleTrackEnded() }
        }
        player.onInvalidDuration = { [weak self] track in
            guard let self else { return }
            Task { @MainActor in await self.handleInvalidDuration(track) }
        }
        player.onPlaybackFailed = { [weak self] track in
            guard let self else { return }
            Task { @MainActor in await self.handlePlaybackFailed(track) }
        }
        player.onNextCommand = { [weak self] in
            guard let self else { return }
            Task { @MainActor in await self.next() }
        }
        player.onPreviousCommand = { [weak self] in
            guard let self else { return }
            Task { @MainActor in await self.previous() }
        }
    }

    /// 供列表行判断是否正在播放（协调器不直接暴露 player）
    var isPlaying: Bool { player.isPlaying }

    var currentTrack: MusicTrack? {
        guard queue.indices.contains(currentIndex) else { return player.current }
        return queue[currentIndex]
    }

    // MARK: - 队列持久化（重新打开 App 继续上次歌单）

    private static let savedQueueKey = "lx.savedQueue"
    private static let savedQueueIndexKey = "lx.savedQueueIndex"

    /// 恢复上次退出时的播放队列与当前歌曲
    private func restoreQueue() {
        guard let data = UserDefaults.standard.data(forKey: Self.savedQueueKey),
              let saved = try? JSONDecoder().decode([SavedTrack].self, from: data),
              !saved.isEmpty else { return }
        let tracks = saved.map(\.musicTrack)
        queue = tracks
        let index = UserDefaults.standard.integer(forKey: Self.savedQueueIndexKey)
        currentIndex = min(max(0, index), tracks.count - 1)
        // 占位曲目与队列当前项保持一致（迷你播放器 / 播放页显示的歌就是继续播放的那首）
        if queue.indices.contains(currentIndex) {
            player.setPlaceholderTrack(queue[currentIndex])
        }
    }

    /// 保存当前队列与播放位置
    private func saveQueue() {
        guard !queue.isEmpty else { return }
        let saved = queue.map { SavedTrack(track: $0) }
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.savedQueueKey)
        }
        UserDefaults.standard.set(currentIndex, forKey: Self.savedQueueIndexKey)
    }

    /// 继续上次退出时的歌单：从上次所在歌曲开始播放整个队列
    func resumeLastQueue() async {
        guard !queue.isEmpty else {
            if let last = player.lastPlayed {
                await play(track: last, queue: [last])
            }
            return
        }
        await playAt(min(max(0, currentIndex), queue.count - 1))
    }

    func play(track: MusicTrack, queue newQueue: [MusicTrack]) async {
        var list = newQueue
        if list.isEmpty { list = [track] }
        if !list.contains(where: { $0.id == track.id }) {
            list.insert(track, at: 0)
        }
        queue = list
        currentIndex = list.firstIndex(where: { $0.id == track.id }) ?? 0
        saveQueue()
        await playCurrent()
    }

    /// 顺序播放一组歌曲：清空随机模式并从第一首开始。
    func playAll(_ tracks: [MusicTrack]) async {
        guard let first = tracks.first else { return }
        isShuffle = false
        await play(track: first, queue: tracks)
    }

    /// 随机播放一组歌曲：开启随机模式并从随机一首开始。
    func shuffleAll(_ tracks: [MusicTrack]) async {
        guard let random = tracks.randomElement() else { return }
        isShuffle = true
        await play(track: random, queue: tracks)
    }

    func play(record: DownloadRecord, queue records: [DownloadRecord]) async {
        let tracks = records.map { record -> MusicTrack in
            var track = record.musicTrack
            track.localCoverURL = downloads.coverURL(record)
            return track
        }
        guard !tracks.isEmpty else { return }
        queue = tracks
        currentIndex = records.firstIndex(where: { $0.id == record.id }) ?? 0
        saveQueue()
        await playCurrent()
    }

    func playAt(_ index: Int) async {
        guard queue.indices.contains(index) else { return }
        currentIndex = index
        saveQueue()
        await playCurrent()
    }

    func next() async {
        guard !queue.isEmpty else { return }
        if queue.count == 1 {
            await playCurrent()
            return
        }
        if isShuffle {
            var next = currentIndex
            while next == currentIndex { next = Int.random(in: 0..<queue.count) }
            currentIndex = next
        } else if currentIndex + 1 < queue.count {
            currentIndex += 1
        } else if repeatMode == .all {
            currentIndex = 0
        } else {
            // 已经是最后一首且不循环：停在当前
            return
        }
        saveQueue()
        await playCurrent()
    }

    private func handleTrackEnded() async {
        guard !isAutoAdvancing, !queue.isEmpty else { return }
        guard let currentTrack, player.current?.id == currentTrack.id else { return }
        isAutoAdvancing = true
        defer { isAutoAdvancing = false }

        if repeatMode == .one {
            DebugLog.write("[AUTO] repeat one")
            await playCurrent()
            return
        }
        if isShuffle {
            guard queue.count > 1 else { return }
            var next = currentIndex
            while next == currentIndex { next = Int.random(in: 0..<queue.count) }
            currentIndex = next
        } else if currentIndex + 1 < queue.count {
            currentIndex += 1
        } else if repeatMode == .all {
            currentIndex = 0
        } else {
            return
        }
        DebugLog.write("[AUTO] next index=\(currentIndex)")
        saveQueue()
        await playCurrent()
    }

    func previous() async {
        guard !queue.isEmpty else { return }
        if queue.count == 1 {
            await playCurrent()
            return
        }
        if isShuffle {
            var previous = currentIndex
            while previous == currentIndex {
                previous = Int.random(in: 0..<queue.count)
            }
            currentIndex = previous
        } else {
            currentIndex = (currentIndex - 1 + queue.count) % queue.count
        }
        saveQueue()
        await playCurrent()
    }

    func toggleShuffle() {
        isShuffle.toggle()
    }

    /// 循环按钮：不循环 → 列表循环 → 单曲循环 → 不循环
    func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    func dismissError() { errorMessage = nil }

    private func beginPlaybackRequest() -> Int {
        playbackGeneration &+= 1
        return playbackGeneration
    }

    private func isCurrentPlayback(_ generation: Int) -> Bool {
        generation == playbackGeneration
    }

    private func playCurrent() async {
        guard queue.indices.contains(currentIndex) else { return }
        let generation = beginPlaybackRequest()
        invalidTriedPlatforms.removeAll()
        let track = queue[currentIndex]
        errorMessage = nil
        player.nowPlayingQueueIndex = currentIndex
        player.nowPlayingQueueCount = queue.count

        if let record = downloads.record(for: track) {
            let fileURL = downloads.fileURL(record)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                var localTrack = track
                localTrack.localCoverURL = downloads.coverURL(record)
                player.play(
                    track: localTrack,
                    url: fileURL,
                    quality: AudioQuality(rawValue: record.quality) ?? .k128
                )
                return
            }
        }

        guard sources.info != nil else {
            errorMessage = "请先在「音源」页导入并加载 LX 音源"
            // 队列已切到新歌：停止旧音频并把占位曲目同步为新歌，避免界面 / 声音 / 队列状态错位
            player.stopForInvalidSource()
            player.setPlaceholderTrack(track)
            return
        }

        do {
            try await playOnline(track, generation: generation)
        } catch {
            guard isCurrentPlayback(generation) else { return }
            DebugLog.write("[FALLBACK] \(track.name) [\(track.platform.rawValue)] \(error.localizedDescription)")
            // 兜底流程自己会用 tips 报告每一步结果，这里不再重复提示
            if await tryFallback(from: track, generation: generation) {
                return
            }
            guard isCurrentPlayback(generation) else { return }
            DebugLog.write("[FALLBACK] gave up \(error.localizedDescription)")
            // 所有来源都失败：停止旧音频并把占位曲目同步为新歌，避免界面 / 声音 / 队列状态错位
            player.stopForInvalidSource()
            player.setPlaceholderTrack(track)
        }
    }

    private func playOnline(_ track: MusicTrack, generation: Int) async throws {
        let preferred = AudioQuality(rawValue: UserDefaults.standard.string(forKey: "lx.preferredQuality") ?? "") ?? .k128
        let allowed = sources.supportedQualities(for: track.platform)
        let quality = track.effectiveQuality(preferred: preferred, allowed: allowed)
        let urlString = try await sources.musicURL(for: track, quality: quality)
        guard isCurrentPlayback(generation) else { throw CancellationError() }
        guard let url = URL(string: urlString) else {
            sources.invalidateMusicURL(for: track, quality: quality)
            throw AppError.message("音源返回的地址无效")
        }
        DebugLog.write("[URL] \(track.name)/\(track.songmid)/\(track.singer) [\(quality.rawValue)] -> \(urlString)")
        player.play(track: track, url: url, quality: quality)
    }

    /// 跨音源兜底：当前源失败 → 逐个尝试其他源，每一步都用 tips 告知，间隔 1 秒
    private func tryFallback(from original: MusicTrack, generation: Int) async -> Bool {
        guard isCurrentPlayback(generation) else { return false }
        guard let info = sources.info else { return false }
        // 播放源优先级：网易云 / QQ 音乐优先，其余排后
        let priority = FallbackTrackMatcher.platformPriority
        let platforms = priority.filter {
            $0 != original.platform
                && !invalidTriedPlatforms.contains($0)
                && info.sources[$0.rawValue] != nil
        }
        guard !platforms.isEmpty else {
            // 没有其他可用音源：直接提示失败（整个换源流程只弹这一条）
            TipCenter.shared.error("所有音源都无法播放《\(original.name)》")
            return false
        }

        // 换源过程不再弹“当前音源无法播放 / 正在替换音源…”等中间提示：
        // 整个过程只在结束时弹一条结果提示（成功：“已替换为 X 音源”，失败：“所有音源都无法播放”）。
        DebugLog.write("[FALLBACK] start \(original.platform.rawValue) \(original.name)/\(original.singer)")
        // 兜底搜索/请求可能持续数秒，先暂停旧音频
        player.pause()
        await fallbackPause()
        guard isCurrentPlayback(generation) else { return false }

        let queries = [
            "\(original.name) \(original.singer)".trimmingCharacters(in: .whitespacesAndNewlines),
            original.name,
        ].filter { !$0.isEmpty }

        for platform in platforms {
            // 中间过程只写调试日志，不再弹“正在替换音源…”提示：
            // 避免和随后的“已替换为 X 音源”形成两条几乎相同的 TIPS。
            DebugLog.write("[FALLBACK] trying \(platform.rawValue)")
            await fallbackPause()
            guard isCurrentPlayback(generation) else { return false }

            for query in queries {
                let candidates = try? await SearchService.shared.search(
                    platform: platform, keyword: query, page: 1, limit: 10
                )
                guard isCurrentPlayback(generation) else { return false }
                guard let candidates else { continue }

                for candidate in FallbackTrackMatcher.rank(candidates, original: original).prefix(5) {
                    let allowed = sources.supportedQualities(for: candidate.platform)
                    let quality = candidate.effectiveQuality(preferred: preferredQuality, allowed: allowed)
                    // 换源地址不走缓存：缓存里可能正是之前播放失败 / 过期的签名地址
                    let urlString = try? await sources.musicURL(for: candidate, quality: quality, bypassCache: true)
                    guard isCurrentPlayback(generation) else { return false }
                    guard let urlString, let url = URL(string: urlString) else { continue }

                    let targetIndex = currentIndex
                    guard queue.indices.contains(targetIndex) else { return false }
                    // 换源候选可能缺少封面信息（例如 QQ 音乐部分搜索结果专辑 mid 为空），
                    // 用原曲封面 / 同曲候选封面 / 候选平台可解析的封面补齐，避免换源后封面丢失
                    var resolvedCandidate = candidate
                    if resolvedCandidate.imageURL == nil {
                        resolvedCandidate.imageURL = await fallbackCoverURL(
                            for: candidate,
                            original: original,
                            candidates: candidates
                        )
                    }
                    // 补齐封面期间用户可能切歌 / 切队列 / 改动队列：必须重新校验请求代次与目标槽位，
                    // 否则会把旧候选写进新队列，造成 UI 与正在播放的歌曲不一致
                    guard isCurrentPlayback(generation),
                          currentIndex == targetIndex,
                          queue.indices.contains(targetIndex),
                          queue[targetIndex].id == original.id else { return false }
                    if resolvedCandidate.localCoverURL == nil {
                        resolvedCandidate.localCoverURL = original.localCoverURL
                    }
                    queue[targetIndex] = resolvedCandidate
                    saveQueue()
                    player.play(track: resolvedCandidate, url: url, quality: quality)
                    DebugLog.write("[FALLBACK] \(original.platform.rawValue) \(original.name)/\(original.singer) -> \(candidate.platform.rawValue) \(candidate.name)/\(candidate.singer) cover=\(resolvedCandidate.imageURL != nil)")
                    TipCenter.shared.show(
                        "已替换为 \(candidate.platform.title) 音源",
                        symbol: "checkmark.circle.fill",
                        tint: .green
                    )
                    return true
                }
            }

            guard isCurrentPlayback(generation) else { return false }
            DebugLog.write("[FALLBACK] \(platform.rawValue) no playable candidate")
            await fallbackPause()
            guard isCurrentPlayback(generation) else { return false }
        }

        TipCenter.shared.error("所有音源都无法播放《\(original.name)》")
        return false
    }

    /// AVPlayer 加载失败（地址过期/404/格式不支持）：当作无法播放，走跨音源兜底
    private func handlePlaybackFailed(_ track: MusicTrack) async {
        // 只处理当前队列曲目：切歌瞬间旧 player.current 的失败不能触发旧歌兜底
        guard currentTrack?.id == track.id else { return }
        // 地址过期 / 失效：清掉缓存，避免再次播放或下载时又拿到同一个坏地址
        if let quality = player.currentQuality {
            sources.invalidateMusicURL(for: track, quality: quality)
        }
        let generation = beginPlaybackRequest()
        invalidTriedPlatforms.insert(track.platform)
        guard invalidTriedPlatforms.count < 5 else {
            TipCenter.shared.error("所有音源都无法播放《\(track.name)》")
            player.stopForInvalidSource()
            invalidTriedPlatforms.removeAll()
            return
        }
        if await tryFallback(from: track, generation: generation) { return }
        guard isCurrentPlayback(generation) else { return }
        // tryFallback 失败时已提示“所有音源都无法播放”，这里不再重复弹同一个 Tip
        player.stopForInvalidSource()
        invalidTriedPlatforms.removeAll()
    }

    /// 音源返回了广告 / 过短音频：当作无法播放，走跨音源兜底
    /// 记录本轮已尝试过的平台，避免在多个音源之间来回循环
    private var invalidTriedPlatforms: Set<MusicPlatform> = []

    private func handleInvalidDuration(_ track: MusicTrack) async {
        // 只处理当前队列曲目，避免旧 item 回调误触发兜底
        guard currentTrack?.id == track.id else { return }
        // 返回了广告 / 过短音频：同样视为地址不可用，清掉缓存
        if let quality = player.currentQuality {
            sources.invalidateMusicURL(for: track, quality: quality)
        }
        let generation = beginPlaybackRequest()
        invalidTriedPlatforms.insert(track.platform)
        guard invalidTriedPlatforms.count < 5 else {
            TipCenter.shared.error("所有音源都无法播放《\(track.name)》")
            player.stopForInvalidSource()
            invalidTriedPlatforms.removeAll()
            return
        }
        DebugLog.write("[FALLBACK] invalid duration \(track.name) (\(track.platform.rawValue))")
        if await tryFallback(from: track, generation: generation) { return }
        guard isCurrentPlayback(generation) else { return }
        // tryFallback 失败时已提示“所有音源都无法播放”，这里不再重复弹同一个 Tip
        player.stopForInvalidSource()
        invalidTriedPlatforms.removeAll()
    }

    /// 兜底流程里的 tips 间隔
    private func fallbackPause() async {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
    }

    private var preferredQuality: AudioQuality {
        AudioQuality(rawValue: UserDefaults.standard.string(forKey: "lx.preferredQuality") ?? "") ?? .k128
    }

    /// 换源候选缺少封面时的补齐顺序：原曲封面 → 同一次搜索结果中同曲目的其他候选 → 候选平台自身可解析的封面。
    private func fallbackCoverURL(
        for candidate: MusicTrack,
        original: MusicTrack,
        candidates: [MusicTrack]
    ) async -> URL? {
        if let url = original.displayImageURL { return url }
        if let url = await CoverService.shared.coverURL(for: original) { return url }

        let targetName = FallbackTrackMatcher.normalized(candidate.name)
        let targetSinger = FallbackTrackMatcher.normalized(candidate.singer)
        if let donor = candidates.first(where: { other in
            guard let url = other.displayImageURL, !url.absoluteString.isEmpty else { return false }
            let name = FallbackTrackMatcher.normalized(other.name)
            guard !name.isEmpty, !targetName.isEmpty else { return false }
            let nameMatches = name == targetName || name.contains(targetName) || targetName.contains(name)
            guard nameMatches else { return false }
            let singer = FallbackTrackMatcher.normalized(other.singer)
            if targetSinger.isEmpty || singer.isEmpty { return true }
            return singer == targetSinger || singer.contains(targetSinger) || targetSinger.contains(singer)
        }) {
            return donor.displayImageURL
        }
        return await CoverService.shared.coverURL(for: candidate)
    }

}

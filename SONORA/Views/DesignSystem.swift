import SwiftUI
import UIKit

/// Apple Music 风格的视觉基座。
/// 只放颜色、尺寸、排版等设计令牌，方便后续各页面统一替换。
enum AM {
    /// Apple Music 主题红
    static let accent = Color(red: 0.98, green: 0.19, blue: 0.28)

    /// 封面圆角（列表 / 迷你播放器）
    static let coverCorner: CGFloat = 6
    /// 大封面圆角（播放页）
    static let largeCoverCorner: CGFloat = 10
    /// 列表封面尺寸
    static let rowCoverSize: CGFloat = 48
    /// 迷你播放器封面尺寸
    static let miniCoverSize: CGFloat = 40
    /// 页面左右边距
    static let screenPadding: CGFloat = 16
    /// 迷你播放器高度
    static let miniPlayerHeight: CGFloat = 56

    static let hairline = Color(uiColor: .separator)

    /// 列表主标题
    static func title(_ size: CGFloat = 17) -> Font {
        .system(size: size, weight: .semibold)
    }

    /// 列表副标题
    static func subtitle(_ size: CGFloat = 13) -> Font {
        .system(size: size, weight: .regular)
    }
}

/// Apple Music 风格的分组标题
struct AMSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 22, weight: .bold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, AM.screenPadding)
            .padding(.top, 18)
            .padding(.bottom, 8)
            .textCase(nil)
    }
}

/// Apple Music 风格的细分割线
struct AMHairline: View {
    var body: some View {
        Rectangle()
            .fill(AM.hairline)
            .frame(height: 0.5)
    }
}

// MARK: - 正在播放指示器

/// Apple Music 风格的「正在播放」动画指示器：三根跳动的竖条
/// 用 scaleEffect 的 CA 动画实现，避免 TimelineView 每帧重算 body
struct NowPlayingBars: View {
    var isPlaying: Bool
    var tint: Color = AM.accent
    var size: CGFloat = 15

    @State private var animate = false

    private let factors: [(CGFloat, CGFloat)] = [(0.45, 1.0), (0.75, 0.55), (0.35, 0.9)]
    private let durations: [Double] = [0.52, 0.42, 0.62]

    var body: some View {
        HStack(alignment: .bottom, spacing: size * 0.14) {
            ForEach(0..<3, id: \.self) { index in
                Capsule()
                    .fill(tint)
                    .frame(width: size * 0.22, height: size)
                    .scaleEffect(
                        y: scale(for: index),
                        anchor: .bottom
                    )
                    .animation(
                        isPlaying
                            ? .easeInOut(duration: durations[index]).repeatForever(autoreverses: true)
                            : .easeOut(duration: 0.2),
                        value: animate
                    )
            }
        }
        .frame(width: size, height: size, alignment: .bottom)
        .onAppear { animate = true }
        .onChange(of: isPlaying) { _, _ in animate = isPlaying }
        .accessibilityLabel(isPlaying ? "正在播放" : "已暂停")
    }

    private func scale(for index: Int) -> CGFloat {
        guard isPlaying else {
            let staticScale: [CGFloat] = [0.45, 0.7, 0.55]
            return staticScale[index]
        }
        let pair = factors[index]
        return animate ? pair.1 : pair.0
    }
}

// MARK: - Play / Shuffle

/// Apple Music 列表页顶部的「播放 / 随机播放」按钮组
struct AMPlayShuffleBar: View {
    var playTitle: String = "播放"
    var shuffleTitle: String = "随机播放"
    var isEnabled: Bool = true
    let onPlay: () -> Void
    let onShuffle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            button(icon: "play.fill", title: playTitle, action: onPlay)
            button(icon: "shuffle", title: shuffleTitle, action: onShuffle)
        }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
    }

    private func button(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(Color.primary.opacity(0.07), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 条件修饰符

extension View {
    /// 按条件应用修饰符，用于「同一个页面在不同入口下显示不同导航元素」
    @ViewBuilder
    func applyIf<T: View>(_ condition: Bool, transform: (Self) -> T) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
    }
}

/// 用 UIKit 直接弹出系统分享面板，适用于 Menu / 列表行 / 播放页等任意位置。
@MainActor
enum SharePresenter {
    static func present(_ url: URL, delay: TimeInterval = 0.35) {
        Task { @MainActor in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            presentNow(url)
        }
    }

    private static func presentNow(_ url: URL) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        // 避免选到 SwiftUI Menu / ContextMenu 的临时高 level 窗口：它们关闭时会把分享面板一起带走。
        let normalWindows = scene.windows.filter { $0.windowLevel == .normal && $0.rootViewController != nil }
        guard let window = normalWindows.first(where: { $0.isKeyWindow })
                ?? normalWindows.first
                ?? scene.windows.first(where: { $0.rootViewController != nil }),
              let root = window.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController {
            if presented is UIActivityViewController { return }
            top = presented
        }
        if top is UIActivityViewController { return }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(controller, animated: true)
    }
}

/// 已下载歌曲的分享按钮：异步准备内嵌封面和歌词的临时文件，再弹出系统分享面板。
struct ShareSongButton: View {
    let track: MusicTrack
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var sources: SourceManager
    @State private var isPreparing = false

    var body: some View {
        Button {
            guard !isPreparing else { return }
            isPreparing = true
            TipCenter.shared.show("正在准备分享…", symbol: "square.and.arrow.up", tint: .blue)
            Task {
                let url = await downloads.prepareShareURL(for: track, source: sources)
                await MainActor.run {
                    isPreparing = false
                    if let url {
                        SharePresenter.present(url)
                    } else {
                        TipCenter.shared.error("分享文件准备失败")
                    }
                }
            }
        } label: {
            Label(isPreparing ? "准备分享…" : "分享", systemImage: "square.and.arrow.up")
        }
        .disabled(isPreparing)
    }
}

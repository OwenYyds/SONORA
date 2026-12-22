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

// MARK: - 通用玻璃圆形按钮 / 2×2 封面拼贴

/// 列表页头部的液态玻璃圆形图标按钮（随机播放等）
struct AMCircleIconButton: View {
    let systemImage: String
    var size: CGFloat = 52
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
    }
}

/// 2×2 封面拼贴：不足 4 首时用已有封面补齐；空列表显示占位图标，避免越界
struct AMCollageCover: View {
    let tracks: [MusicTrack]
    var emptyIcon: String = "music.note.list"

    private var padded: [MusicTrack] {
        var list = tracks
        while list.count < 4, let last = list.last ?? tracks.first {
            list.append(last)
        }
        return Array(list.prefix(4))
    }

    var body: some View {
        GeometryReader { proxy in
            let side = (proxy.size.width - 2) / 2
            let items = padded
            if items.count == 4 {
                VStack(spacing: 2) {
                    HStack(spacing: 2) {
                        cell(items[0], side: side)
                        cell(items[1], side: side)
                    }
                    HStack(spacing: 2) {
                        cell(items[2], side: side)
                        cell(items[3], side: side)
                    }
                }
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .overlay {
                        Image(systemName: emptyIcon)
                            .font(.system(size: 48, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
            }
        }
    }

    private func cell(_ track: MusicTrack, side: CGFloat) -> some View {
        TrackCover(track: track, size: side, cornerRadius: 0)
            .frame(width: side, height: side)
            .clipped()
    }
}

// MARK: - 批量下载

/// 列表页统一的「批量下载」按钮：确认提示、入队、下载中 / 已全部下载置灰、全部已下载提示。
/// 仅用于整列表的批量下载；单首歌下载按钮不要使用。
struct BatchDownloadButton: View {
    /// 整列表歌曲（不受搜索过滤影响）
    let tracks: [MusicTrack]
    /// 确认提示中的列表名称，例如「该歌单」「收藏歌曲」「该榜单」
    let listName: String
    var size: CGFloat = 52
    var iconFontSize: CGFloat = 18

    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var sources: SourceManager
    @State private var isEnqueuing = false

    private var allDownloaded: Bool {
        !tracks.isEmpty && tracks.allSatisfy { downloads.isDownloaded($0) }
    }

    private var isDownloading: Bool {
        isEnqueuing || downloads.isDownloading(anyOf: tracks)
    }

    var body: some View {
        let downloading = isDownloading
        let downloadedAll = allDownloaded
        Button {
            handleTap()
        } label: {
            Image(systemName: downloadedAll ? "arrow.down.circle.fill" : "arrow.down")
                .font(.system(size: iconFontSize, weight: .semibold))
                .foregroundStyle(downloading || downloadedAll ? Color.secondary : Color.primary)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .opacity(downloading ? 0.55 : 1)
        .disabled(downloading)
        .accessibilityLabel(downloadedAll ? "已全部下载" : (downloading ? "正在下载" : "下载全部"))
    }

    private func handleTap() {
        guard !isDownloading else { return }
        let missing = tracks.filter { !downloads.isDownloaded($0) }
        guard !missing.isEmpty else {
            TipCenter.shared.show("所有歌曲均已下载", symbol: "checkmark.circle.fill", tint: .green)
            return
        }
        TipCenter.shared.confirm(
            "将下载\(listName)中尚未下载的 \(missing.count) 首歌曲",
            confirmTitle: "下载全部",
            destructive: false
        ) {
            enqueue(missing)
        }
    }

    private func enqueue(_ missing: [MusicTrack]) {
        guard !isEnqueuing else { return }
        // 点击确认后立即置灰，防止重复触发
        isEnqueuing = true
        Task {
            defer { isEnqueuing = false }
            await sources.reloadIfNeeded()
            for track in missing {
                if downloads.isDownloaded(track) { continue }
                await downloads.enqueue(track: track, source: sources)
            }
        }
    }
}

/// 列表页统一：批量下载入队失败（如未配置音源）通过全局 Tip 提示
private struct DownloadErrorTipModifier: ViewModifier {
    @ObservedObject var downloads: DownloadManager

    func body(content: Content) -> some View {
        content.onChange(of: downloads.errorMessage) { _, value in
            if let value, !value.isEmpty {
                TipCenter.shared.error(value)
                downloads.dismissError()
            }
        }
    }
}

extension View {
    func downloadErrorTip(_ downloads: DownloadManager) -> some View {
        modifier(DownloadErrorTipModifier(downloads: downloads))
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

/// 全局分享状态：由根视图承载系统分享 sheet，避免 SwiftUI Menu 关闭时把临时分享面板一起销毁。
@MainActor
final class ShareCenter: ObservableObject {
    static let shared = ShareCenter()

    struct Item: Identifiable {
        let id = UUID()
        let url: URL
    }

    @Published var item: Item?

    func present(_ url: URL) {
        item = Item(url: url)
    }
}

/// 系统分享面板，作为根视图的稳定 sheet 内容展示。
struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 已下载歌曲的分享按钮：已内嵌文件直接交给根视图分享；旧文件先补写元数据。
struct ShareSongButton: View {
    let track: MusicTrack
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var sources: SourceManager
    @State private var isPreparing = false

    var body: some View {
        Button {
            guard !isPreparing else { return }
            if let url = downloads.shareURL(for: track) {
                Task {
                    // 等待菜单关闭动画结束，再由根视图稳定 Sheet 弹出分享面板。
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    await MainActor.run {
                        ShareCenter.shared.present(url)
                    }
                }
            } else {
                isPreparing = true
                TipCenter.shared.show("正在准备分享…", symbol: "square.and.arrow.up", tint: .blue)
                Task {
                    let url = await downloads.prepareShareURL(for: track, source: sources)
                    if url != nil {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                    }
                    await MainActor.run {
                        isPreparing = false
                        if let url {
                            ShareCenter.shared.present(url)
                        } else {
                            TipCenter.shared.error("分享文件准备失败")
                        }
                    }
                }
            }
        } label: {
            Label(isPreparing ? "准备分享…" : "分享", systemImage: "square.and.arrow.up")
        }
        .disabled(isPreparing)
    }
}

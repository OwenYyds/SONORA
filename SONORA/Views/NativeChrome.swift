import SwiftUI

/// 原生 `.tabViewBottomAccessory` 里的迷你播放器：
/// - 展开 / 收起由系统的 `tabViewBottomAccessoryPlacement` 驱动
/// - 玻璃容器由系统 Tab 栏提供，无需自绘背景
struct MiniPlayerAccessoryView: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @ObservedObject var player: PlayerEngine
    @ObservedObject var coordinator: PlaybackCoordinator
    @Binding var isPresented: Bool
    var collapsePulse: Int = 0
    var namespace: Namespace.ID
    var onFrameChange: ((CGRect) -> Void)? = nil
    @State private var pulseScale: CGFloat = 1
    @State private var pulseOffset: CGFloat = 0

    private var isCompact: Bool { placement == .inline }

    var body: some View {
        if let track = player.current ?? player.lastPlayed {
            HStack(spacing: isCompact ? 8 : 10) {
                Button {
                    isPresented = true
                } label: {
                    HStack(spacing: isCompact ? 8 : 10) {
                        TrackCover(
                            track: track,
                            size: isCompact ? 30 : 36,
                            cornerRadius: isCompact ? 7 : 8
                        )

                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.name)
                                .font(.system(size: isCompact ? 13 : 15, weight: .semibold))
                                .lineLimit(1)
                            Text(track.singer)
                                .font(.system(size: isCompact ? 11 : 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: isCompact ? 2 : 4) {
                    Button {
                        if player.current != nil {
                            player.toggle()
                        } else if player.lastPlayed != nil {
                            // 占位状态：继续上次退出时的歌单
                            Task { await coordinator.resumeLastQueue() }
                        }
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: isCompact ? 16 : 17, weight: .semibold))
                            .frame(width: isCompact ? 32 : 36, height: isCompact ? 32 : 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if !isCompact {
                        Button {
                            Task { await coordinator.next() }
                        } label: {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .foregroundStyle(.primary)
            }
            .padding(.horizontal, 12)
            .scaleEffect(pulseScale)
            .offset(y: pulseOffset)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { onFrameChange?(proxy.frame(in: .global)) }
                        .onChange(of: proxy.frame(in: .global)) { _, newValue in
                            onFrameChange?(newValue)
                        }
                }
            )
            .onChange(of: collapsePulse) { _, _ in
                // 先轻轻下沉，再弹簧回位；视觉上像播放页被 mini player 收进去。
                pulseScale = 0.94
                pulseOffset = 2
                withAnimation(.spring(response: 0.34, dampingFraction: 0.48)) {
                    pulseScale = 1.0
                    pulseOffset = 0
                }
            }
        }
    }
}

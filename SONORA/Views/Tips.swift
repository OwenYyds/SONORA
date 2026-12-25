import SwiftUI

/// 全局轻量提示中心：用一条底部 tips 代替所有 alert / confirmationDialog
@MainActor
final class TipCenter: ObservableObject {
    static let shared = TipCenter()

    struct Tip: Identifiable {
        let id = UUID()
        var text: String
        var symbol: String
        var tint: Color
        var confirmTitle: String?
        var cancelTitle: String?
        var action: (() -> Void)?
    }

    @Published private(set) var current: Tip?
    private var dismissTask: Task<Void, Never>?
    /// 确认框展示期间到达的普通提示：暂存到用户处理完确认框后再展示，避免确认框被静默覆盖
    private var deferredTip: (tip: Tip, seconds: Double?)?

    private init() {}

    /// 普通提示，自动消失
    func show(_ text: String, symbol: String = "checkmark.circle.fill", tint: Color = .green) {
        present(Tip(text: text, symbol: symbol, tint: tint), autoDismissAfter: 2.4)
    }

    /// 错误提示，停留久一点
    func error(_ text: String) {
        present(
            Tip(text: text, symbol: "exclamationmark.triangle.fill", tint: .orange),
            autoDismissAfter: 3.6
        )
    }

    /// 二次确认，需要用户点按钮
    func confirm(
        _ text: String,
        confirmTitle: String,
        cancelTitle: String = "取消",
        destructive: Bool = true,
        action: @escaping () -> Void
    ) {
        present(
            Tip(
                text: text,
                symbol: destructive ? "exclamationmark.triangle.fill" : "questionmark.circle.fill",
                tint: destructive ? .red : .blue,
                confirmTitle: confirmTitle,
                cancelTitle: cancelTitle,
                action: action
            ),
            autoDismissAfter: nil
        )
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        let deferred = deferredTip
        deferredTip = nil
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            current = nil
        }
        if let deferred {
            present(deferred.tip, autoDismissAfter: deferred.seconds)
        }
    }

    private func present(_ tip: Tip, autoDismissAfter seconds: Double?) {
        // 确认框需要用户明确选择：普通提示先暂存，不打断
        if current?.confirmTitle != nil, tip.confirmTitle == nil {
            deferredTip = (tip, seconds)
            return
        }
        if tip.confirmTitle != nil {
            deferredTip = nil
        }
        dismissTask?.cancel()
        // 相同内容的普通提示已在展示时只续期、不重复弹出，避免出现“两个相同 TIPS”
        if current?.text == tip.text, current?.confirmTitle == nil, tip.confirmTitle == nil {
            guard let seconds else { return }
            dismissTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.dismiss() }
            }
            return
        }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            current = tip
        }
        guard let seconds else { return }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.dismiss() }
        }
    }
}

/// 全局 tips / 确认框：统一显示在屏幕居中偏上位置，Apple Music / Liquid Glass 风格
struct TipOverlay: View {
    @ObservedObject private var center = TipCenter.shared

    /// 全局位置规则：确认框居中偏上（屏幕高度的 38% 处），轻提示靠顶部显示
    static let confirmAnchorRatio: CGFloat = 0.38
    /// 轻提示距离顶部安全区的偏移
    static let toastTopOffset: CGFloat = 54

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let tip = center.current {
                    Group {
                        if tip.confirmTitle != nil {
                            confirmDialog(tip)
                                .padding(.horizontal, 28)
                                .frame(maxWidth: 340)
                                .position(
                                    x: proxy.size.width / 2,
                                    y: proxy.size.height * Self.confirmAnchorRatio
                                )
                                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        } else {
                            toastPill(tip)
                                .padding(.horizontal, 28)
                                .frame(maxWidth: 340)
                                .position(
                                    x: proxy.size.width / 2,
                                    y: proxy.safeAreaInsets.top + Self.toastTopOffset
                                )
                                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: center.current?.id)
        .allowsHitTesting(center.current != nil)
    }

    // MARK: - 轻提示：玻璃胶囊

    private func toastPill(_ tip: TipCenter.Tip) -> some View {
        HStack(spacing: 8) {
            Image(systemName: tip.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tip.tint)
            Text(tip.text)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(3)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        .onTapGesture { center.dismiss() }
    }

    // MARK: - 二次确认：Apple 风格对话框

    private func confirmDialog(_ tip: TipCenter.Tip) -> some View {
        VStack(spacing: 0) {
            Text(tip.text)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .padding(.top, 22)
                .padding(.bottom, 20)

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(height: 0.5)

            HStack(spacing: 0) {
                Button {
                    center.dismiss()
                } label: {
                    Text(tip.cancelTitle ?? "取消")
                        .font(.system(size: 17))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Rectangle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 0.5, height: 50)

                Button {
                    let action = tip.action
                    center.dismiss()
                    action?()
                } label: {
                    Text(tip.confirmTitle ?? "确定")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(tip.tint)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
    }
}

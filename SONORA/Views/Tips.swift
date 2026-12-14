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
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            current = nil
        }
    }

    private func present(_ tip: Tip, autoDismissAfter seconds: Double?) {
        dismissTask?.cancel()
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

/// 全局 tips / 确认框：统一显示在屏幕居中偏上位置
struct TipOverlay: View {
    @ObservedObject private var center = TipCenter.shared

    /// 全局位置规则：居中偏上（屏幕高度的 38% 处）
    static let verticalAnchorRatio: CGFloat = 0.38

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let tip = center.current {
                    content(tip)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: 420)
                        .position(
                            x: proxy.size.width / 2,
                            y: proxy.size.height * Self.verticalAnchorRatio
                        )
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: center.current?.id)
        .allowsHitTesting(center.current != nil)
    }

    @ViewBuilder
    private func content(_ tip: TipCenter.Tip) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: tip.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tip.tint)
                    .padding(.top, 1)

                Text(tip.text)
                    .font(.system(size: 14))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let confirmTitle = tip.confirmTitle {
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    Button(tip.cancelTitle ?? "取消") {
                        center.dismiss()
                    }
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)

                    Button(confirmTitle) {
                        let action = tip.action
                        center.dismiss()
                        action?()
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tip.tint)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        .onTapGesture {
            if tip.confirmTitle == nil { center.dismiss() }
        }
    }
}

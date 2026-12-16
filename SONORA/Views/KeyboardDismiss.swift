import SwiftUI
import UIKit

// MARK: - 全局收起输入法

extension View {
    /// 滑动列表 / 滚动视图时立即收起输入法
    func dismissKeyboardOnScroll() -> some View {
        scrollDismissesKeyboard(.immediately)
    }
}

/// 全局：点击输入框与输入法以外的任何位置（包括按钮、列表行、空白区域）时收起键盘
@MainActor
final class KeyboardDismissManager: NSObject, UIGestureRecognizerDelegate {
    static let shared = KeyboardDismissManager()
    private var installed = false
    private var tap: UITapGestureRecognizer?

    func installIfNeeded() {
        guard !installed else { return }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .filter { !$0.isHidden && $0.windowLevel == .normal }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first else { return }
        let gesture = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        gesture.cancelsTouchesInView = false
        gesture.delegate = self
        window.addGestureRecognizer(gesture)
        tap = gesture
        installed = true
    }

    @objc private func handleTap() {
        dismiss()
    }

    /// 手动收起输入法
    func dismiss() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    // 只排除真正的输入控件与输入法窗口；按钮、列表行、菜单入口等都要触发收起。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view {
            if current is UITextField || current is UITextView || current is UISearchBar { return false }
            view = current.superview
        }
        // 输入法窗口（系统键盘）不属于本 window，天然不会触发；再兜底判断一次
        if let touchedWindow = touch.window, touchedWindow !== gestureRecognizer.view?.window {
            return false
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

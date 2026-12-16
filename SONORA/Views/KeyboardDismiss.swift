import SwiftUI
import UIKit

// MARK: - 全局收起输入法

extension View {
    /// 滑动列表 / 滚动视图时立即收起输入法
    func dismissKeyboardOnScroll() -> some View {
        scrollDismissesKeyboard(.immediately)
    }
}

/// 在 SwiftUI sheet 中挂载一次，确保弹窗所在 presented view 也安装全局点击手势。
struct KeyboardDismissSheetBridge: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        KeyboardDismissManager.shared.installOnPresentedView(from: uiView)
    }
}

/// 全局：点击输入框与输入法以外的任何位置（包括按钮、列表行、空白区域）时收起键盘
@MainActor
final class KeyboardDismissManager: NSObject, UIGestureRecognizerDelegate {
    static let shared = KeyboardDismissManager()
    private var installed = false
    private let gestures = NSMapTable<UIWindow, UITapGestureRecognizer>.weakToStrongObjects()
    private let presentedGestures = NSMapTable<UIView, UITapGestureRecognizer>.weakToStrongObjects()

    func installIfNeeded() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeVisible(_:)),
            name: UIWindow.didBecomeVisibleNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey(_:)),
            name: UIWindow.didBecomeKeyNotification,
            object: nil
        )
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        windows.forEach { install(on: $0) }
    }

    func installOnPresentedView(from source: UIView) {
        DispatchQueue.main.async { [weak self, weak source] in
            guard let self, let source, let window = source.window else { return }
            var presented = window.rootViewController?.presentedViewController
            while let next = presented?.presentedViewController { presented = next }
            guard let target = presented?.view else { return }
            guard self.presentedGestures.object(forKey: target) == nil else { return }
            let gesture = UITapGestureRecognizer(target: self, action: #selector(self.handleTap))
            gesture.cancelsTouchesInView = false
            gesture.delegate = self
            target.addGestureRecognizer(gesture)
            self.presentedGestures.setObject(gesture, forKey: target)
        }
    }

    private func install(on window: UIWindow) {
        guard window.rootViewController != nil else { return }
        // 排除输入法窗口；sheet / 自定义浮层窗口仍需要安装。
        guard window.windowLevel.rawValue <= UIWindow.Level.alert.rawValue else { return }
        let className = String(describing: type(of: window))
        if className.contains("TextEffects") || className.contains("Keyboard") || className.contains("Input") {
            return
        }
        guard gestures.object(forKey: window) == nil else { return }
        let gesture = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        gesture.cancelsTouchesInView = false
        gesture.delegate = self
        window.addGestureRecognizer(gesture)
        gestures.setObject(gesture, forKey: window)
    }

    @objc private func windowDidBecomeVisible(_ notification: Notification) {
        guard let window = notification.object as? UIWindow else { return }
        install(on: window)
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? UIWindow else { return }
        install(on: window)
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

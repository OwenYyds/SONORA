import SwiftUI

// MARK: - Tab 定义

enum AppTab: Int, CaseIterable, Identifiable {
    case search
    case library
    case settings

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .search: return "搜索"
        case .library: return "媒体库"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .search: return "magnifyingglass"
        case .library: return "square.stack"
        case .settings: return "gearshape"
        }
    }
}

// MARK: - 底部导航状态

/// 旧的自绘底部栏（BottomChrome / MiniPlayerPill）已由系统原生 TabView + tabViewBottomAccessory 取代，
/// 这里只保留 Tab 选择、回顶 token 与调试钩子所需的状态。
@MainActor
final class BottomChromeModel: ObservableObject {
    /// 打开 App 默认停在媒体库
    @Published var selectedTab: AppTab = .library
    /// 旧版收起态标记（仅调试钩子使用）
    @Published var isCollapsed = false
    /// 点击当前 Tab 时自增，用于让对应页面回到顶部
    @Published var scrollTopToken = UUID()
    /// 每个 Tab 的根页面 token：变化时重建该 Tab 的导航栈，回到 1 级页面
    @Published var rootTokens: [AppTab: UUID] = [
        .search: UUID(),
        .library: UUID(),
        .settings: UUID(),
    ]
    /// 是否已有正在播放/占位曲目（仅调试钩子使用）
    @Published var hasTrack = false

    func select(_ tab: AppTab) {
        // 无论当前在哪个 Tab、在几级页面，点底部导航都回到该 Tab 的 1 级页面
        selectedTab = tab
        scrollTopToken = UUID()
        rootTokens[tab] = UUID()
        isCollapsed = false
    }

    func rootToken(for tab: AppTab) -> UUID {
        rootTokens[tab] ?? UUID()
    }
}

import SwiftUI

@main
struct SONORAApp: App {
    @StateObject private var player: PlayerEngine
    @StateObject private var sources: SourceManager
    @StateObject private var downloads: DownloadManager
    @StateObject private var coordinator: PlaybackCoordinator
    @StateObject private var playlists: PlaylistStore
    @StateObject private var favorites: FavoriteStore

    init() {
        let player = PlayerEngine()
        let sources = SourceManager()
        let downloads = DownloadManager()
        _player = StateObject(wrappedValue: player)
        _sources = StateObject(wrappedValue: sources)
        _downloads = StateObject(wrappedValue: downloads)
        _coordinator = StateObject(wrappedValue: PlaybackCoordinator(player: player, sources: sources, downloads: downloads))
        _playlists = StateObject(wrappedValue: PlaylistStore())
        _favorites = StateObject(wrappedValue: FavoriteStore())
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .tint(AM.accent)
                .environmentObject(player)
                .environmentObject(sources)
                .environmentObject(downloads)
                .environmentObject(coordinator)
                .environmentObject(playlists)
                .environmentObject(favorites)
                .task {
                    await sources.reloadIfNeeded()
                    // 每次打开 App 用音源链接检查更新，有变化就自动替换，并用 tips 告知结果
                    switch await sources.checkUpdateOnLaunch() {
                    case .updated:
                        TipCenter.shared.show("音源已自动更新到最新版本", symbol: "arrow.triangle.2.circlepath", tint: .green)
                    case .failed(let message):
                        TipCenter.shared.error("音源更新失败：\(message)")
                    case .upToDate, .skipped:
                        break
                    }
                }
        }
    }
}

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
                    Task {
                        await downloads.backfillMetadataIfNeeded(source: sources)
                    }
                }
        }
    }
}

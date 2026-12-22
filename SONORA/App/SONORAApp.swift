import SwiftUI
import UIKit

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard let downloads = DownloadManager.shared else {
            completionHandler()
            return
        }
        downloads.handleBackgroundURLSessionEvents(identifier: identifier, completionHandler: completionHandler)
    }
}

@main
struct SONORAApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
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
        downloads.sourceManager = sources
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
                    await downloads.resumePendingIfNeeded(source: sources)
                    Task {
                        await downloads.backfillMetadataIfNeeded(source: sources)
                    }
                }
        }
    }
}

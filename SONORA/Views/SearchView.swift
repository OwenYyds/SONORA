import SwiftUI

/// 搜索音源选择：网易云 / QQ音乐 优先，聚合搜索排最后
enum SearchSource: String, CaseIterable, Identifiable {
    case wy
    case tx
    case kw
    case kg
    case mg
    case aggregate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wy: return "网易云"
        case .tx: return "QQ音乐"
        case .kw: return "酷我"
        case .kg: return "酷狗"
        case .mg: return "咪咕"
        case .aggregate: return "聚合搜索"
        }
    }

    var platform: MusicPlatform? {
        switch self {
        case .wy: return .wy
        case .tx: return .tx
        case .kw: return .kw
        case .kg: return .kg
        case .mg: return .mg
        case .aggregate: return nil
        }
    }
}

struct SearchView: View {
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var chrome: BottomChromeModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @EnvironmentObject private var playlists: PlaylistStore

    @AppStorage("lx.preferredQuality") private var preferredQualityRaw = AudioQuality.k128.rawValue
    @State private var keyword = ""
    @State private var results: [MusicTrack] = []
    @State private var isSearching = false
    @State private var isLoadingMore = false
    @State private var hasMore = false
    @State private var page = 1
    @State private var playingID: String?
    @State private var errorMessage: String?
    @State private var searchToken = UUID()
    @State private var trackForPlaylist: MusicTrack?

    @State private var showSettings = false
    @State private var scope: SearchScope = .songs
    @AppStorage("lx.searchSource") private var searchSourceRaw = SearchSource.wy.rawValue
    @State private var playlistResults: [PlaylistResult] = []
    @State private var artistResults: [ArtistResult] = []

    private var preferredQuality: AudioQuality {
        AudioQuality(rawValue: preferredQualityRaw) ?? .k128
    }

    private var currentSource: SearchSource {
        SearchSource(rawValue: searchSourceRaw) ?? .wy
    }

    /// 切换音源后，如果已有搜索词就重新搜索
    private func rerunSearchIfNeeded() {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        clearResults()
        Task { await search(reset: true) }
    }

    /// 音质评分：取歌曲可用音质里最高的一档
    private func qualityScore(_ track: MusicTrack) -> Int {
        track.qualityOptions.compactMap { AudioQuality.allCases.firstIndex(of: $0) }.max() ?? 0
    }

    /// 音质优先排序（同音质保持原有相关度顺序）
    private func sortByQuality(_ list: [MusicTrack]) -> [MusicTrack] {
        list.enumerated()
            .sorted { lhs, rhs in
                let lq = qualityScore(lhs.element)
                let rq = qualityScore(rhs.element)
                if lq != rq { return lq > rq }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 搜索时才显示类型切换；默认显示排行榜卡片时隐藏
                if !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasAnyResults || isSearching {
                    Picker("类型", selection: $scope) {
                        ForEach(SearchScope.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 8)
                }

                if !hasAnyResults && !isSearching {
                    emptyState
                } else {
                    resultList
                }
            }
            .navigationTitle("音乐搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    // 搜索音源下拉框（默认网易云，聚合搜索在最后）
                    Menu {
                        ForEach(SearchSource.allCases) { item in
                            Button {
                                searchSourceRaw = item.rawValue
                                rerunSearchIfNeeded()
                            } label: {
                                if item.rawValue == searchSourceRaw {
                                    Label(item.title, systemImage: "checkmark")
                                } else {
                                    Text(item.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Text(currentSource.title)
                                .font(.system(size: 14, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .accessibilityLabel("搜索音源")

                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
            }
            .searchable(
                text: $keyword,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "搜索单曲 / 歌单 / 歌手"
            )
            .onSubmit(of: .search) {
                Task { await search(reset: true) }
            }
            .onChange(of: scope) { _, _ in
                clearResults()
                let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                Task { await search(reset: true) }
            }
            .task {
                #if DEBUG
                if let qualityValue = ProcessInfo.processInfo.environment["LX_AUTO_QUALITY"],
                   let autoQuality = AudioQuality(rawValue: qualityValue) {
                    preferredQualityRaw = autoQuality.rawValue
                }
                if let scopeValue = ProcessInfo.processInfo.environment["LX_AUTO_SCOPE"],
                   let autoScope = SearchScope(rawValue: scopeValue) {
                    scope = autoScope
                }

                if results.isEmpty,
                   let text = ProcessInfo.processInfo.environment["LX_AUTO_SEARCH"],
                   !text.isEmpty,
                   !DebugHooks.didAutoSearch {
                    keyword = text
                    DebugHooks.didAutoSearch = true
                    await search(reset: true)
                    if ProcessInfo.processInfo.environment["LX_AUTO_LOAD_PLAYLIST"] == "1",
                       let first = playlistResults.first {
                        Task {
                            do {
                                let songs = try await SearchService.shared.playlistSongs(first)
                                DebugLog.write("[PLAYLIST] \(first.name) songs=\(songs.count)")
                            } catch {
                                DebugLog.write("[PLAYLIST] error \(error.localizedDescription)")
                            }
                        }
                    }
                    if ProcessInfo.processInfo.environment["LX_AUTO_PLAY"] == "1",
                       let first = results.first {
                        await sources.reloadIfNeeded()
                        for _ in 0..<20 where sources.info == nil {
                            try? await Task.sleep(nanoseconds: 300_000_000)
                            await sources.reloadIfNeeded()
                        }
                        await play(first)
                    }
                    if ProcessInfo.processInfo.environment["LX_AUTO_NEXT"] == "1" {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        await coordinator.next()
                    }
                    if ProcessInfo.processInfo.environment["LX_AUTO_DOWNLOAD"] == "1" {
                        await sources.reloadIfNeeded()
                        let count = Int(ProcessInfo.processInfo.environment["LX_AUTO_DOWNLOAD_COUNT"] ?? "1") ?? 1
                        for track in results.prefix(count) {
                            await downloads.enqueue(track: track, source: sources)
                        }
                    }
                }
                #endif
            }
            .onChange(of: errorMessage) { _, value in
                if let value, !value.isEmpty {
                    TipCenter.shared.error(value)
                    errorMessage = nil
                }
            }
            .sheet(item: $trackForPlaylist) { track in
                AddToPlaylistView(track: track)
                    .environmentObject(playlists)
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            .onChange(of: downloads.errorMessage) { _, value in
                if let value, !value.isEmpty {
                    TipCenter.shared.error(value)
                    downloads.dismissError()
                }
            }
        }
    }

    private var hasAnyResults: Bool {
        switch scope {
        case .songs: return !results.isEmpty
        case .playlists: return !playlistResults.isEmpty
        case .artists: return !artistResults.isEmpty
        }
    }

    private var emptyIcon: String {
        switch scope {
        case .songs: return "music.note"
        case .playlists: return "music.note.list"
        case .artists: return "person.crop.circle"
        }
    }

    /// 未搜索时显示排行榜卡片；输入关键词搜索时隐藏
    @ViewBuilder
    private var emptyState: some View {
        if keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ChartsBoardBrowser()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            GeometryReader { proxy in
                Image(systemName: emptyIcon)
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(.quaternary)
                    .position(x: proxy.size.width / 2, y: proxy.size.height * 0.36)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var topAnchorID: String? {
        switch scope {
        case .songs: return results.first?.id
        case .playlists: return playlistResults.first?.id
        case .artists: return artistResults.first?.id
        }
    }

    @ViewBuilder
    private var resultList: some View {
        ScrollViewReader { proxy in
        List {
            Section {
                switch scope {
                case .songs:
                    ForEach(results) { track in
                        trackRow(track)
                    }
                case .playlists:
                    ForEach(playlistResults) { playlist in
                        playlistRow(playlist)
                    }
                case .artists:
                    ForEach(artistResults) { artist in
                        artistRow(artist)
                    }
                }
                if hasMore {
                    Button {
                        Task { await loadMore() }
                    } label: {
                        HStack {
                            Spacer()
                            if isLoadingMore {
                                ProgressView()
                            } else {
                                Text("加载更多")
                            }
                            Spacer()
                        }
                    }
                    .disabled(isLoadingMore)
                }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)

        .onChange(of: chrome.scrollTopToken) { _, _ in
            guard let anchor = topAnchorID else { return }
            withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(anchor, anchor: .top) }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_SCROLL_BOTTOM"] == "1" {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if let last = results.last {
                    withAnimation(.easeInOut(duration: 0.6)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            if ProcessInfo.processInfo.environment["LX_AUTO_SCROLL_DOWN"] == "1" {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if results.count > 5 {
                    withAnimation(.easeInOut(duration: 0.6)) {
                        proxy.scrollTo(results[5].id, anchor: .top)
                    }
                }
            }
            #endif
        }
        .overlay {
            if isSearching {
                ProgressView("正在搜索")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        }
    }

    @ViewBuilder
    private func playlistRow(_ playlist: PlaylistResult) -> some View {
        NavigationLink {
            SearchPlaylistView(playlist: playlist)
        } label: {
            HStack(spacing: 12) {
                AsyncImage(url: playlist.coverURL) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        RoundedRectangle(cornerRadius: AM.coverCorner, style: .continuous)
                            .fill(Color.secondary.opacity(0.12))
                            .overlay(Image(systemName: "music.note.list").foregroundStyle(.secondary))
                    }
                }
                .frame(width: AM.rowCoverSize, height: AM.rowCoverSize)
                .clipShape(RoundedRectangle(cornerRadius: AM.coverCorner, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(playlist.author) · \(playlist.trackCount) 首 · \(playlist.platform.title)")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .overlay(alignment: .bottom) {
            AMHairline()
                .padding(.leading, AM.rowCoverSize + 12)
        }
    }

    @ViewBuilder
    private func artistRow(_ artist: ArtistResult) -> some View {
        Button {
            keyword = artist.name
            scope = .songs
        } label: {
            HStack(spacing: 12) {
                AsyncImage(url: artist.imageURL) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Circle()
                            .fill(Color.secondary.opacity(0.12))
                            .overlay(Image(systemName: "person.fill").foregroundStyle(.secondary))
                    }
                }
                .frame(width: AM.rowCoverSize, height: AM.rowCoverSize)
                .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(artist.name)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(artist.songCount > 0 ? "\(artist.platform.title) · \(artist.songCount) 首" : artist.platform.title)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .overlay(alignment: .bottom) {
            AMHairline()
                .padding(.leading, AM.rowCoverSize + 12)
        }
    }

    @ViewBuilder
    private func trackRow(_ track: MusicTrack) -> some View {
        HStack(spacing: 12) {
            TrackCover(track: track, size: AM.rowCoverSize, cornerRadius: AM.coverCorner)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(rowSubtitle(for: track))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if downloads.isDownloaded(track) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(AM.accent)
                    .accessibilityLabel("已下载")
            }

            if playingID == track.id {
                ProgressView().controlSize(.small)
            } else if player.current?.id == track.id {
                NowPlayingBars(isPlaying: player.isPlaying)
            }

            Menu {
                Button {
                    if player.current?.id == track.id {
                        player.toggle()
                    } else {
                        Task { await play(track) }
                    }
                } label: {
                    Label(
                        player.current?.id == track.id && player.isPlaying ? "暂停" : "播放",
                        systemImage: player.current?.id == track.id && player.isPlaying ? "pause.fill" : "play.fill"
                    )
                }

                Button {
                    Task { await downloads.enqueue(track: track, source: sources) }
                } label: {
                    Label(
                        downloads.isDownloaded(track) ? "已下载" : "下载",
                        systemImage: downloads.isDownloaded(track) ? "checkmark.circle" : "arrow.down.circle"
                    )
                }
                .disabled(downloads.isDownloading(track) || downloads.isDownloaded(track))

                Button {
                    trackForPlaylist = track
                } label: {
                    Label("添加到歌单", systemImage: "text.badge.plus")
                }

                if let url = downloads.shareURL(for: track) {
                    ShareLink(item: url) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }

                Section {
                    Text("\(track.platform.title) · \(track.interval) · \(effectiveQuality(for: track).rawValue)")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .listRowSeparator(.hidden)
        .overlay(alignment: .bottom) {
            AMHairline()
                .padding(.leading, AM.rowCoverSize + 12)
        }
        .onTapGesture {
            if player.current?.id == track.id {
                player.toggle()
            } else {
                Task { await play(track) }
            }
        }
    }

    private func rowSubtitle(for track: MusicTrack) -> String {
        if track.albumName.isEmpty { return track.singer }
        return "\(track.singer) · \(track.albumName)"
    }

    private func clearResults() {
        results = []
        playlistResults = []
        artistResults = []
        hasMore = false
        page = 1
    }

    private func search(reset: Bool) async {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let token = UUID()
        searchToken = token
        if reset {
            page = 1
            clearResults()
        }
        let source = currentSource
        DebugLog.write("[SEARCH] \(scope.rawValue) \(source.rawValue) \(text) page=\(page)")
        isSearching = true
        errorMessage = nil
        switch scope {
        case .songs:
            let items: [MusicTrack]
            if let platform = source.platform {
                items = (try? await SearchService.shared.search(platform: platform, keyword: text, page: page, limit: 30)) ?? []
            } else {
                items = await SearchService.shared.searchAll(keyword: text, page: page)
            }
            guard searchToken == token else { return }
            if reset {
                results = items
            } else {
                let existing = Set(results.map(\.id))
                results.append(contentsOf: items.filter { !existing.contains($0.id) })
            }
            // 音质优先
            results = sortByQuality(results)
            hasMore = !items.isEmpty
            let snapshot = results
            Task { await enrichCovers(snapshot, token: token) }
        case .playlists:
            let items: [PlaylistResult]
            if let platform = source.platform {
                items = (try? await SearchService.shared.searchPlaylists(platform: platform, keyword: text, page: page, limit: 30)) ?? []
            } else {
                items = await SearchService.shared.searchPlaylistsAll(keyword: text, page: page)
            }
            guard searchToken == token else { return }
            if reset {
                playlistResults = items
            } else {
                let existing = Set(playlistResults.map(\.id))
                playlistResults.append(contentsOf: items.filter { !existing.contains($0.id) })
            }
            hasMore = !items.isEmpty
        case .artists:
            let items: [ArtistResult]
            if let platform = source.platform {
                items = (try? await SearchService.shared.searchArtists(platform: platform, keyword: text, page: page, limit: 30)) ?? []
            } else {
                items = await SearchService.shared.searchArtistsAll(keyword: text, page: page)
            }
            guard searchToken == token else { return }
            if reset {
                artistResults = items
            } else {
                let existing = Set(artistResults.map(\.id))
                artistResults.append(contentsOf: items.filter { !existing.contains($0.id) })
            }
            hasMore = !items.isEmpty
        }
        if searchToken == token {
            isSearching = false
        }
    }

    private func loadMore() async {
        guard !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let token = searchToken
        let requestedScope = scope
        let source = currentSource
        page += 1
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        switch requestedScope {
        case .songs:
            let items: [MusicTrack]
            if let platform = source.platform {
                items = (try? await SearchService.shared.search(platform: platform, keyword: text, page: page, limit: 30)) ?? []
            } else {
                items = await SearchService.shared.searchAll(keyword: text, page: page)
            }
            guard searchToken == token, scope == requestedScope else { return }
            let existing = Set(results.map(\.id))
            results.append(contentsOf: items.filter { !existing.contains($0.id) })
            results = sortByQuality(results)
            hasMore = !items.isEmpty
        case .playlists:
            let items: [PlaylistResult]
            if let platform = source.platform {
                items = (try? await SearchService.shared.searchPlaylists(platform: platform, keyword: text, page: page, limit: 30)) ?? []
            } else {
                items = await SearchService.shared.searchPlaylistsAll(keyword: text, page: page)
            }
            guard searchToken == token, scope == requestedScope else { return }
            let existingPlaylists = Set(playlistResults.map(\.id))
            playlistResults.append(contentsOf: items.filter { !existingPlaylists.contains($0.id) })
            hasMore = !items.isEmpty
        case .artists:
            let items: [ArtistResult]
            if let platform = source.platform {
                items = (try? await SearchService.shared.searchArtists(platform: platform, keyword: text, page: page, limit: 30)) ?? []
            } else {
                items = await SearchService.shared.searchArtistsAll(keyword: text, page: page)
            }
            guard searchToken == token, scope == requestedScope else { return }
            let existingArtists = Set(artistResults.map(\.id))
            artistResults.append(contentsOf: items.filter { !existingArtists.contains($0.id) })
            hasMore = !items.isEmpty
        }
    }

    private func enrichCovers(_ items: [MusicTrack], token: UUID) async {
        await withTaskGroup(of: (Int, URL?).self) { group in
            for (index, track) in items.enumerated() where track.imageURL == nil {
                group.addTask {
                    (index, await CoverService.shared.coverURL(for: track))
                }
            }
            for await (index, url) in group {
                guard let url,
                      searchToken == token,
                      index < results.count,
                      index < items.count,
                      results[index].id == items[index].id else { continue }
                results[index].imageURL = url
            }
        }
    }

    private func effectiveQuality(for track: MusicTrack) -> AudioQuality {
        let allowed = sources.supportedQualities(for: track.platform)
        return track.effectiveQuality(preferred: preferredQuality, allowed: allowed)
    }

    private func play(_ track: MusicTrack) async {
        guard sources.info != nil else {
            errorMessage = "请先在「音源」页导入并加载 LX 音源"
            return
        }
        playingID = track.id
        defer { playingID = nil }
        await coordinator.play(track: track, queue: results)
        if let message = coordinator.errorMessage {
            errorMessage = message
            coordinator.dismissError()
        }
    }
}

// MARK: - Playlist search detail

struct SearchPlaylistView: View {
    let playlist: PlaylistResult
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var playlists: PlaylistStore
    @EnvironmentObject private var player: PlayerEngine

    @State private var tracks: [MusicTrack] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var trackForPlaylist: MusicTrack?
    @State private var downloadingID: String?
    @State private var page = 1
    @State private var hasMore = false
    @State private var isLoadingMore = false
    @State private var isSaving = false

    private let pageSize = 100

    var body: some View {
        Group {
                if tracks.isEmpty && isLoading {
                    ProgressView("正在加载歌单")
                } else if tracks.isEmpty {
                    ContentUnavailableView("歌单为空", systemImage: "music.note.list")
                } else {
                    List {
                        Section {
                            AMPlayShuffleBar(
                                isEnabled: !tracks.isEmpty,
                                onPlay: { playAll() },
                                onShuffle: { shuffleAll() }
                            )
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }

                        Section {
                            ForEach(tracks) { track in
                                row(track)
                                    .onAppear {
                                        // 最后一行出现时也触发加载，避免底部提示行一直留在屏幕上不再触发
                                        if track.id == tracks.last?.id {
                                            Task { await loadMore() }
                                        }
                                    }
                            }

                            if hasMore || isLoadingMore {
                                HStack {
                                    Spacer()
                                    if isLoadingMore {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        ProgressView().controlSize(.small).hidden()
                                    }
                                    Spacer()
                                }
                                .frame(height: 44)
                                .onAppear {
                                    Task { await loadMore() }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollDismissesKeyboard(.immediately)
                }
            }
            .navigationTitle(playlist.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await savePlaylist() }
                    } label: {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "heart")
                        }
                    }
                    .disabled(isSaving || tracks.isEmpty)
                    .accessibilityLabel("收藏歌单")
                }
            }
            .task { await load() }
            .sheet(item: $trackForPlaylist) { track in
                AddToPlaylistView(track: track)
                    .environmentObject(playlists)
            }
            .onChange(of: errorMessage) { _, value in
                if let value, !value.isEmpty {
                    TipCenter.shared.error(value)
                    errorMessage = nil
                }
            }
    }

    private func row(_ track: MusicTrack) -> some View {
        HStack(spacing: 12) {
            TrackCover(track: track, size: AM.rowCoverSize, cornerRadius: AM.coverCorner)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                Text(track.albumName.isEmpty ? track.singer : "\(track.singer) · \(track.albumName)")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)

            if downloadingID == track.id {
                ProgressView().controlSize(.small)
            } else if player.current?.id == track.id {
                NowPlayingBars(isPlaying: player.isPlaying)
            }

            Menu {
                Button {
                    if player.current?.id == track.id {
                        player.toggle()
                    } else {
                        Task { await coordinator.play(track: track, queue: tracks) }
                    }
                } label: {
                    Label(
                        player.current?.id == track.id && player.isPlaying ? "暂停" : "播放",
                        systemImage: player.current?.id == track.id && player.isPlaying ? "pause.fill" : "play.fill"
                    )
                }
                Button {
                    Task { await download(track) }
                } label: {
                    Label(isDownloaded(track) ? "已下载" : "下载", systemImage: isDownloaded(track) ? "checkmark.circle" : "arrow.down.circle")
                }
                .disabled(downloadingID != nil || isDownloaded(track))
                Button {
                    trackForPlaylist = track
                } label: {
                    Label("添加到歌单", systemImage: "text.badge.plus")
                }
                Section {
                    Text("\(track.platform.title) · \(track.interval)")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .listRowSeparator(.hidden)
        .overlay(alignment: .bottom) {
            AMHairline().padding(.leading, AM.rowCoverSize + 12)
        }
        .onTapGesture {
            if player.current?.id == track.id {
                player.toggle()
            } else {
                Task { await coordinator.play(track: track, queue: tracks) }
            }
        }
    }

    private func load() async {
        guard tracks.isEmpty, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let first = try await SearchService.shared.playlistSongs(playlist, page: 1, limit: pageSize)
            tracks = first
            page = 1
            hasMore = first.count >= pageSize
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 滚动到底部时继续加载
    private func loadMore() async {
        guard hasMore, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let next = try await SearchService.shared.playlistSongs(playlist, page: page + 1, limit: pageSize)
            page += 1
            let existing = Set(tracks.map(\.id))
            let fresh = next.filter { !existing.contains($0.id) }
            hasMore = next.count >= pageSize && !fresh.isEmpty
            tracks.append(contentsOf: fresh)
            DebugLog.write("[PLAYLIST] loaded page=\(page) total=\(tracks.count) hasMore=\(hasMore)")
        } catch {
            hasMore = false
            DebugLog.write("[PLAYLIST] load more failed \(error.localizedDescription)")
        }
    }

    /// 收藏歌单：把剩余页也拉完，整份存成本地歌单
    private func savePlaylist() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }

        var all = tracks
        var nextPage = page
        var more = hasMore
        while more, nextPage < 30 {
            guard let chunk = try? await SearchService.shared.playlistSongs(
                playlist, page: nextPage + 1, limit: pageSize
            ) else { break }
            nextPage += 1
            let existing = Set(all.map(\.id))
            let fresh = chunk.filter { !existing.contains($0.id) }
            if fresh.isEmpty { break }
            all.append(contentsOf: fresh)
            more = chunk.count >= pageSize
        }

        let target = playlists.create(name: playlist.name)
        for track in all {
            playlists.add(track, to: target.id)
        }
        tracks = all
        page = nextPage
        hasMore = more
        TipCenter.shared.show("已收藏《\(playlist.name)》· \(all.count) 首", symbol: "heart.fill", tint: AM.accent)
    }

    private func playAll() {
        guard let first = tracks.first else { return }
        coordinator.isShuffle = false
        Task { await coordinator.play(track: first, queue: tracks) }
    }

    private func shuffleAll() {
        guard let random = tracks.randomElement() else { return }
        coordinator.isShuffle = true
        Task { await coordinator.play(track: random, queue: tracks) }
    }

    private func isDownloaded(_ track: MusicTrack) -> Bool {
        downloads.records.contains {
            $0.id == track.id || ($0.platform == track.platform && $0.songmid == track.songmid)
        }
    }

    private func download(_ track: MusicTrack) async {
        guard downloadingID == nil else { return }
        downloadingID = track.id
        defer { downloadingID = nil }
        await sources.reloadIfNeeded()
        await downloads.enqueue(track: track, source: sources)
        if let error = downloads.errorMessage { errorMessage = error }
    }
}

import SwiftUI

// MARK: - 媒体库数据

/// 媒体库里的一首歌：来自歌单或下载，标记是否已下载
struct LibraryTrack: Identifiable {
    let track: MusicTrack
    let isDownloaded: Bool
    let addedAt: Date

    var id: String { track.id }
}

/// 媒体库聚合：把歌单歌曲和下载歌曲合并成“歌曲 / 歌手 / 专辑”三个维度
struct LibrarySnapshot {
    let songs: [LibraryTrack]

    static func build(playlists: [UserPlaylist], downloads: [DownloadRecord]) -> LibrarySnapshot {
        var order: [String] = []
        var orderSet = Set<String>()
        var map: [String: LibraryTrack] = [:]

        // 下载优先（带本地文件）
        for record in downloads {
            let key = record.id
            let track = record.musicTrack
            map[key] = LibraryTrack(track: track, isDownloaded: true, addedAt: record.downloadedAt)
            if orderSet.insert(key).inserted { order.append(key) }
        }

        for playlist in playlists {
            for saved in playlist.tracks {
                let track = saved.musicTrack
                let key = track.id
                if let existing = map[key] {
                    map[key] = LibraryTrack(
                        track: existing.isDownloaded ? existing.track : track,
                        isDownloaded: existing.isDownloaded,
                        addedAt: existing.addedAt
                    )
                } else {
                    map[key] = LibraryTrack(track: track, isDownloaded: false, addedAt: saved.addedAt ?? playlist.updatedAt)
                    if orderSet.insert(key).inserted { order.append(key) }
                }
            }
        }

        let songs = order.compactMap { map[$0] }
        return LibrarySnapshot(songs: songs)
    }

    var artists: [(name: String, songs: [LibraryTrack])] {
        var groups: [String: [LibraryTrack]] = [:]
        for item in songs {
            let name = item.track.singer.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            groups[name, default: []].append(item)
        }
        return groups
            .map { (name: $0.key, songs: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var albums: [(id: String, name: String, artist: String, songs: [LibraryTrack])] {
        var groups: [String: [LibraryTrack]] = [:]
        var displayNames: [String: String] = [:]
        for item in songs {
            let name = item.track.albumName.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            // 同名但不同歌手的专辑不能合并；有平台专辑 id 时优先按 id 分组
            let albumId = item.track.albumId.trimmingCharacters(in: .whitespaces)
            let key: String
            if !albumId.isEmpty {
                key = "\(item.track.platform.rawValue)_\(albumId)"
            } else {
                key = "\(name.lowercased())|\(item.track.singer.lowercased())"
            }
            groups[key, default: []].append(item)
            if displayNames[key] == nil { displayNames[key] = name }
        }
        return groups
            .map { (id: $0.key, name: displayNames[$0.key] ?? $0.key, artist: $0.value.first?.track.singer ?? "", songs: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

// MARK: - 模糊匹配

enum LibrarySearch {
    /// 关键词按空格拆词，所有词都要出现在候选字段里（不区分大小写）
    static func matches(_ query: String, fields: [String]) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let haystack = fields.joined(separator: " ").lowercased()
        let tokens = trimmed
            .lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "\u{3000}" })
            .map(String.init)
        if tokens.isEmpty { return true }
        if haystack.contains(trimmed.lowercased()) { return true }
        return tokens.allSatisfy { haystack.contains($0) }
    }
}

// MARK: - 艺人照片

/// 用各平台歌手搜索接口取真实艺人头像，本地持久化，避免每次进页面都请求
@MainActor
final class ArtistArtworkService {
    static let shared = ArtistArtworkService()

    private var memory: [String: URL] = [:]
    private let storageKey = "lx.artistArtwork"
    /// 内存副本：避免每次 cached(for:) 都从 UserDefaults 反序列化整个字典（最多 300 条）
    private var storedCache: [String: String]?
    private var stored: [String: String] {
        get {
            if let cached = storedCache { return cached }
            let loaded = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String] ?? [:]
            storedCache = loaded
            return loaded
        }
        set {
            storedCache = newValue
            UserDefaults.standard.set(newValue, forKey: storageKey)
        }
    }

    func cached(for name: String) -> URL? {
        if let url = memory[name] { return url }
        if let text = stored[name] {
            if text.isEmpty { return nil }
            if let url = URL(string: text) {
                memory[name] = url
                return url
            }
        }
        return nil
    }

    /// 清空内存中的头像地址（持久化的查询结果保留，避免重复请求各平台搜索接口）
    func clearMemory() {
        memory.removeAll()
    }

    func artwork(for name: String) async -> URL? {
        let key = name.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        if let cached = cached(for: key) { return cached }
        if stored[key] != nil { return nil }   // 已查询过但没有结果

        let normalized = SearchService.normalizeForMatch(key)
        var hadSuccessfulResponse = false
        for platform in [MusicPlatform.wy, .kg, .kw] {
            do {
                let results = try await SearchService.shared.searchArtists(
                    platform: platform, keyword: key, page: 1, limit: 5
                )
                hadSuccessfulResponse = true
                // 只接受完全匹配的歌手，避免把搜索第一条别人的照片当头像
                if let url = results.first(where: {
                    SearchService.normalizeForMatch($0.name) == normalized && $0.imageURL != nil
                })?.imageURL {
                    memory[key] = url
                    var dict = stored
                    // 防止长期使用后 UserDefaults 字典无限增长
                    if dict.count > 300 { dict.removeAll() }
                    dict[key] = url.absoluteString
                    stored = dict
                    return url
                }
            } catch is CancellationError {
                return nil
            } catch {
                continue
            }
        }
        // 只有至少一个平台成功返回且确实没有匹配时才写负缓存；网络全失败下次仍可重试
        if hadSuccessfulResponse {
            var dict = stored
            if dict.count > 300 { dict.removeAll() }
            dict[key] = ""
            stored = dict
        }
        return nil
    }
}

// MARK: - 媒体库首页

enum LibraryPage: Hashable {
    case playlists
    case artists
    case albums
    case songs
    case downloads
    case downloadManager
}

@MainActor
final class LibrarySnapshotCache {
    static let shared = LibrarySnapshotCache()

    private var key: Int?
    private var value = LibrarySnapshot(songs: [])

    func clear() {
        key = nil
        value = LibrarySnapshot(songs: [])
    }

    func snapshot(playlists: [UserPlaylist], downloads: [DownloadRecord]) -> LibrarySnapshot {
        // 只比较 id/count 会在“删除一首又加入一首”等场景命中旧缓存；
        // 用稳定哈希覆盖歌单顺序、歌曲顺序、更新时间和下载记录元数据。
        var hasher = Hasher()
        for playlist in playlists {
            hasher.combine(playlist.id)
            hasher.combine(playlist.updatedAt)
            for track in playlist.tracks {
                hasher.combine(track.id)
            }
        }
        for record in downloads {
            hasher.combine(record.id)
            hasher.combine(record.quality)
            hasher.combine(record.downloadedAt)
        }
        let newKey = hasher.finalize()
        if newKey == key { return value }
        key = newKey
        value = LibrarySnapshot.build(playlists: playlists, downloads: downloads)
        return value
    }
}

struct LibraryView: View {
    @EnvironmentObject private var playlists: PlaylistStore
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var chrome: BottomChromeModel

    @State private var showSettings = false

    @ViewBuilder
    private func rowLabel(_ icon: String, _ color: Color, _ title: String) -> some View {
        LibraryCategoryRow(icon: icon, color: color, title: title)
    }

    var body: some View {
        // 由歌单与下载派生，带缓存：每次 body 只求值一次，避免多处访问反复哈希全部歌曲
        let snapshot = LibrarySnapshotCache.shared.snapshot(
            playlists: playlists.playlists,
            downloads: downloads.records
        )
        return NavigationStack {
            ScrollViewReader { proxy in
            List {
                Section {
                    NavigationLink {
                        DownloadManagerView()
                    } label: {
                        rowLabel("arrow.down.circle", Color(red: 0.25, green: 0.65, blue: 0.45), "下载管理")
                    }
                    .id("top")

                    NavigationLink {
                        LibraryArtistsView(snapshot: snapshot)
                    } label: {
                        rowLabel("music.mic", Color(red: 0.95, green: 0.45, blue: 0.25), "歌手")
                    }

                    NavigationLink {
                        LibraryAlbumsView(snapshot: snapshot)
                    } label: {
                        rowLabel("square.stack", Color(red: 0.35, green: 0.55, blue: 0.95), "专辑")
                    }

                    NavigationLink {
                        LibrarySongsView(snapshot: snapshot)
                    } label: {
                        rowLabel("music.note", Color(red: 0.55, green: 0.35, blue: 0.85), "歌曲")
                    }

                    NavigationLink {
                        DownloadsView()
                    } label: {
                        rowLabel("arrow.down.to.line", Color(red: 0.25, green: 0.65, blue: 0.45), "已下载")
                    }

                    NavigationLink {
                        PlaylistsView()
                    } label: {
                        rowLabel("music.note.list", AM.accent, "播放列表")
                    }

                    NavigationLink {
                        FavoritesView()
                    } label: {
                        rowLabel("star", Color.red, "收藏歌曲")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.immediately)
            .contentMargins(.top, 4, for: .scrollContent)
            .onChange(of: chrome.scrollTopToken) { _, _ in
                withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo("top", anchor: .top) }
            }
            .navigationTitle("媒体库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            }
        }
        // 媒体库下所有子页面（歌曲 / 歌手 / 专辑 / 下载 / 歌单）统一消费下载错误提示；
        // TipCenter 会去重，不会与其他页面的监听重复弹同一条提示。
        .downloadErrorTip(downloads)
    }
}

struct LibraryCategoryRow: View {
    let icon: String
    let color: Color
    let title: String

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 30, alignment: .center)
            Text(title)
                .font(.system(size: 17))
            Spacer()
        }
        .padding(.vertical, 8)
    }
}

/// 媒体库子页面统一的内嵌搜索框：放在 List 首行，随页面一起推入/滑出。
struct LibraryInlineSearchBar: View {
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .font(.system(size: 16))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
        )
    }
}

extension View {
    /// 媒体库子页面首行搜索框的统一 List 样式。
    func librarySearchRow() -> some View {
        listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

// MARK: - 歌曲

enum LibrarySongSort: String, CaseIterable, Identifiable {
    case recent, name, artist, album

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recent: return "最近添加"
        case .name: return "歌曲名称"
        case .artist: return "歌手"
        case .album: return "专辑"
        }
    }
}

struct LibrarySongsView: View {
    let snapshot: LibrarySnapshot
    @EnvironmentObject private var chrome: BottomChromeModel
    var title: String = "歌曲"
    var headerArtwork: MusicTrack? = nil
    var artistName: String? = nil
    /// 歌手详情页不显示搜索框与筛选菜单
    var showsLibraryChrome: Bool = true
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var downloads: DownloadManager
    @State private var query = ""
    @State private var sort: LibrarySongSort = .recent
    @State private var downloadedOnly = false

    private var filtered: [LibraryTrack] {
        var items = snapshot.songs
        if downloadedOnly {
            items = items.filter { $0.isDownloaded }
        }
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            items = items.filter {
                LibrarySearch.matches(query, fields: [$0.track.name, $0.track.singer, $0.track.albumName])
            }
        }
        switch sort {
        case .recent:
            items.sort { $0.addedAt > $1.addedAt }
        case .name:
            items.sort { $0.track.name.localizedStandardCompare($1.track.name) == .orderedAscending }
        case .artist:
            items.sort {
                if $0.track.singer != $1.track.singer {
                    return $0.track.singer.localizedStandardCompare($1.track.singer) == .orderedAscending
                }
                return $0.track.name.localizedStandardCompare($1.track.name) == .orderedAscending
            }
        case .album:
            items.sort {
                if $0.track.albumName != $1.track.albumName {
                    return $0.track.albumName.localizedStandardCompare($1.track.albumName) == .orderedAscending
                }
                return $0.track.name.localizedStandardCompare($1.track.name) == .orderedAscending
            }
        }
        return items
    }

    private func play(from items: [LibraryTrack]) {
        Task { await coordinator.playAll(items.map(\.track)) }
    }

    private func shuffle(from items: [LibraryTrack]) {
        Task { await coordinator.shuffleAll(items.map(\.track)) }
    }

    var body: some View {
        // 过滤/排序每次 body 求值只做一次，避免每一行重复过滤和映射
        let items = filtered
        let queue = items.map(\.track)
        return Group {
            if snapshot.songs.isEmpty {
                ContentUnavailableView("媒体库还没有歌曲", systemImage: "music.note")
            } else {
                List {
                    if showsLibraryChrome {
                        Section {
                            LibraryInlineSearchBar(text: $query, prompt: "搜索歌曲、歌手、专辑")
                                .librarySearchRow()
                        }
                    }

                    if headerArtwork != nil || artistName != nil {
                        Section {
                            HStack {
                                Spacer()
                                if let artistName {
                                    ArtistAvatarView(
                                        name: artistName,
                                        fallbackTrack: headerArtwork,
                                        size: 140
                                    )
                                    .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                                } else if let artwork = headerArtwork {
                                    TrackCover(
                                        track: artwork,
                                        size: 140,
                                        cornerRadius: 70
                                    )
                                    .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 12)
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }
                    }

                    if items.isEmpty {
                        ContentUnavailableView.search(text: query)
                            .listRowInsets(EdgeInsets(top: 40, leading: 16, bottom: 40, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    } else {
                        Section {
                            HStack(spacing: 12) {
                                AMPlayShuffleBar(
                                    isEnabled: !items.isEmpty,
                                    onPlay: { play(from: items) },
                                    onShuffle: { shuffle(from: items) }
                                )
                                BatchDownloadButton(tracks: queue, listName: "该列表")
                            }
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }

                        ForEach(items) { item in
                            LibrarySongRow(item: item, queue: queue)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.large)
        .applyIf(showsLibraryChrome) { view in
            view.toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    downloadedOnly.toggle()
                } label: {
                    Image(systemName: downloadedOnly
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease.circle")
                }
                .accessibilityLabel(downloadedOnly ? "显示全部歌曲" : "只看已下载")

                Menu {
                    Picker("排序方式", selection: $sort) {
                        ForEach(LibrarySongSort.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    Toggle("只看已下载", isOn: $downloadedOnly)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            }
        }
        .downloadErrorTip(downloads)
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_LIBRARY_PLAY"] == "1",
               let first = snapshot.songs.first {
                try? await Task.sleep(nanoseconds: 600_000_000)
                await coordinator.play(track: first.track, queue: snapshot.songs.map(\.track))
            }
            #endif
        }
    }
}

/// 统一的歌曲行：封面 + 歌名 + 歌手·专辑 + 已下载图标
struct LibrarySongRow: View {
    let item: LibraryTrack
    let queue: [MusicTrack]
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var sources: SourceManager
    @State private var trackForPlaylist: MusicTrack?

    private var isCurrent: Bool { player.current?.id == item.track.id }

    var body: some View {
        HStack(spacing: 12) {
            TrackCover(track: displayTrack, size: AM.rowCoverSize, cornerRadius: AM.coverCorner)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.track.name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isCurrent ? AM.accent : Color.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if isCurrent {
                NowPlayingBars(isPlaying: player.isPlaying)
            }

            if item.isDownloaded {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(AM.accent)
                    .accessibilityLabel("已下载")
            } else if downloads.isDownloading(item.track) {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 32, height: 36)
            }

            Menu {
                rowMenu
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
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
            if player.current?.id == item.track.id {
                player.toggle()
            } else {
                playItem()
            }
        }
        .contextMenu { rowMenu }
        .sheet(item: $trackForPlaylist) { track in
            AddToPlaylistView(track: track)
        }
    }

    @ViewBuilder
    private var rowMenu: some View {
        Button {
            if isCurrent { player.toggle() } else { playItem() }
        } label: {
            Label(
                isCurrent && player.isPlaying ? "暂停" : "播放",
                systemImage: isCurrent && player.isPlaying ? "pause.fill" : "play.fill"
            )
        }

        Button {
            Task { await downloads.enqueue(track: item.track, source: sources) }
        } label: {
            Label(item.isDownloaded ? "已下载" : "下载", systemImage: item.isDownloaded ? "arrow.down.circle.fill" : "arrow.down.circle")
        }
        .disabled(item.isDownloaded || downloads.isDownloading(item.track))

        Button {
            trackForPlaylist = item.track
        } label: {
            Label("添加到歌单", systemImage: "text.badge.plus")
        }

        if item.isDownloaded {
            ShareSongButton(track: item.track)
        }
    }

    private func playItem() {
        Task { await coordinator.play(track: item.track, queue: queue) }
    }

    private var displayTrack: MusicTrack {
        var track = item.track
        if let record = downloads.record(for: track) {
            track.localCoverURL = downloads.coverURL(record)
        }
        return track
    }

    private var subtitle: String {
        if item.track.albumName.isEmpty { return item.track.singer }
        return "\(item.track.singer) · \(item.track.albumName)"
    }
}

// MARK: - 收藏歌曲

struct FavoritesView: View {
    @EnvironmentObject private var favorites: FavoriteStore
    @EnvironmentObject private var coordinator: PlaybackCoordinator
    @EnvironmentObject private var downloads: DownloadManager
    @State private var query = ""

    private var filtered: [SavedTrack] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return favorites.tracks }
        return favorites.tracks.filter { saved in
            LibrarySearch.matches(keyword, fields: [saved.name, saved.singer, saved.albumName])
        }
    }

    private func play(from items: [SavedTrack]) {
        Task { await coordinator.playAll(items.map(\.musicTrack)) }
    }

    private func shuffle(from items: [SavedTrack]) {
        Task { await coordinator.shuffleAll(items.map(\.musicTrack)) }
    }

    var body: some View {
        let items = filtered
        let queue = items.map(\.musicTrack)
        let allTracks = favorites.tracks.map(\.musicTrack)
        Group {
            if favorites.tracks.isEmpty {
                ContentUnavailableView("还没有收藏歌曲", systemImage: "star")
            } else {
                List {
                    Section {
                        LibraryInlineSearchBar(text: $query, prompt: "搜索收藏歌曲")
                            .librarySearchRow()
                    }

                    if items.isEmpty {
                        ContentUnavailableView.search(text: query)
                            .listRowInsets(EdgeInsets(top: 40, leading: 16, bottom: 40, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    } else {
                        Section {
                            HStack(spacing: 12) {
                                AMPlayShuffleBar(
                                    isEnabled: !items.isEmpty,
                                    onPlay: { play(from: items) },
                                    onShuffle: { shuffle(from: items) }
                                )
                                BatchDownloadButton(tracks: allTracks, listName: "收藏歌曲")
                            }
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }

                        ForEach(items) { saved in
                            let track = saved.musicTrack
                            LibrarySongRow(
                                item: LibraryTrack(
                                    track: track,
                                    isDownloaded: downloads.isDownloaded(track),
                                    // 旧数据缺 addedAt 时用稳定值，避免每次重绘生成新 Date 导致行重算
                                    addedAt: saved.addedAt ?? .distantPast
                                ),
                                queue: queue
                            )
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    favorites.remove(saved.id)
                                } label: {
                                    Label("取消收藏", systemImage: "star.slash")
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .navigationTitle("收藏歌曲")
        .navigationBarTitleDisplayMode(.large)
        .downloadErrorTip(downloads)
    }
}

// MARK: - 歌手

/// 歌手头像：优先使用平台返回的艺人照片，取不到时回退到歌曲封面
struct ArtistAvatarView: View {
    let name: String
    let fallbackTrack: MusicTrack?
    var size: CGFloat = AM.rowCoverSize

    @State private var artworkURL: URL?
    @State private var loadedName: String?

    var body: some View {
        Group {
            if let artworkURL {
                AsyncImage(url: artworkURL) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        fallback
                    }
                }
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: name) {
            // 列表复用 / 歌手切换时 name 会变化：重新加载头像，避免沿用上一位歌手的旧图
            if loadedName != name {
                loadedName = name
                artworkURL = nil
            }
            let url = await ArtistArtworkService.shared.artwork(for: name)
            guard !Task.isCancelled, loadedName == name else { return }
            artworkURL = url
        }
    }

    @ViewBuilder
    private var fallback: some View {
        if let track = fallbackTrack {
            TrackCover(track: track, size: size, cornerRadius: size / 2)
        } else {
            Circle()
                .fill(Color.secondary.opacity(0.12))
                .overlay(Image(systemName: "person.fill").foregroundStyle(.secondary))
        }
    }
}

struct LibraryArtistsView: View {
    let snapshot: LibrarySnapshot
    @EnvironmentObject private var chrome: BottomChromeModel
    @State private var query = ""
    @State private var openFirst = false

    private func filteredArtists(from artists: [(name: String, songs: [LibraryTrack])]) -> [(name: String, songs: [LibraryTrack])] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return artists }
        return artists.filter { LibrarySearch.matches(query, fields: [$0.name]) }
    }

    var body: some View {
        // 分组、排序与过滤每次 body 只做一次（此前多处访问 snapshot.artists / filtered，会反复遍历全部歌曲）
        let allArtists = snapshot.artists
        let filtered = filteredArtists(from: allArtists)
        return Group {
            if allArtists.isEmpty {
                ContentUnavailableView("还没有歌手", systemImage: "music.mic")
            } else {
                List {
                    Section {
                        LibraryInlineSearchBar(text: $query, prompt: "搜索歌手")
                            .librarySearchRow()
                    }

                    if filtered.isEmpty {
                        ContentUnavailableView.search(text: query)
                            .listRowInsets(EdgeInsets(top: 40, leading: 16, bottom: 40, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(filtered, id: \.name) { artist in
                            NavigationLink {
                                LibrarySongsView(
                                    snapshot: LibrarySnapshot(songs: artist.songs),
                                    title: artist.name,
                                    headerArtwork: artist.songs.first?.track,
                                    artistName: artist.name,
                                    showsLibraryChrome: false
                                )
                            } label: {
                                HStack(spacing: 12) {
                                    ArtistAvatarView(name: artist.name, fallbackTrack: artist.songs.first?.track)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(artist.name)
                                            .font(.system(size: 17, weight: .semibold))
                                            .lineLimit(1)
                                        Text("\(artist.songs.count) 首")
                                            .font(.system(size: 15))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 8)
                                }
                                .contentShape(Rectangle())
                            }
                            .listRowSeparator(.hidden)
                            .overlay(alignment: .bottom) {
                                AMHairline().padding(.leading, AM.rowCoverSize + 12)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .navigationTitle("歌手")
        .navigationDestination(isPresented: $openFirst) {
            if let artist = filtered.first {
                LibrarySongsView(
                    snapshot: LibrarySnapshot(songs: artist.songs),
                    title: artist.name,
                    headerArtwork: artist.songs.first?.track,
                    artistName: artist.name,
                    showsLibraryChrome: false
                )
            }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["LX_AUTO_OPEN_ARTIST"] == "1" {
                openFirst = true
            }
            #endif
        }
    }
}

// MARK: - 专辑

struct LibraryAlbumsView: View {
    let snapshot: LibrarySnapshot
    @EnvironmentObject private var chrome: BottomChromeModel
    @State private var query = ""

    private func filteredAlbums(from albums: [(id: String, name: String, artist: String, songs: [LibraryTrack])]) -> [(id: String, name: String, artist: String, songs: [LibraryTrack])] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return albums }
        return albums.filter { LibrarySearch.matches(query, fields: [$0.name, $0.artist]) }
    }

    var body: some View {
        let allAlbums = snapshot.albums
        let filtered = filteredAlbums(from: allAlbums)
        return Group {
            if allAlbums.isEmpty {
                ContentUnavailableView("还没有专辑", systemImage: "square.stack")
            } else {
                List {
                    Section {
                        LibraryInlineSearchBar(text: $query, prompt: "搜索专辑、歌手")
                            .librarySearchRow()
                    }

                    if filtered.isEmpty {
                        ContentUnavailableView.search(text: query)
                            .listRowInsets(EdgeInsets(top: 40, leading: 16, bottom: 40, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(filtered, id: \.id) { album in
                            NavigationLink {
                                LibrarySongsView(snapshot: LibrarySnapshot(songs: album.songs))
                            } label: {
                                HStack(spacing: 12) {
                                    TrackCover(track: album.songs[0].track, size: AM.rowCoverSize, cornerRadius: AM.coverCorner)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(album.name)
                                            .font(.system(size: 16, weight: .semibold))
                                            .lineLimit(1)
                                        Text("\(album.artist) · \(album.songs.count) 首")
                                            .font(.system(size: 13))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 8)
                                }
                                .contentShape(Rectangle())
                            }
                            .listRowSeparator(.hidden)
                            .overlay(alignment: .bottom) {
                                AMHairline().padding(.leading, AM.rowCoverSize + 12)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .navigationTitle("专辑")
    }
}

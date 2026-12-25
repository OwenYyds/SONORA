import SwiftUI
import UIKit

/// 搜索音源选择：网易云 / QQ音乐 优先
enum SearchSource: String, CaseIterable, Identifiable {
    case wy
    case tx
    case kw
    case kg
    case mg

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wy: return "网易云"
        case .tx: return "QQ音乐"
        case .kw: return "酷我"
        case .kg: return "酷狗"
        case .mg: return "咪咕"
        }
    }

    var platform: MusicPlatform {
        switch self {
        case .wy: return .wy
        case .tx: return .tx
        case .kw: return .kw
        case .kg: return .kg
        case .mg: return .mg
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
    @FocusState private var isSearchFocused: Bool
    @State private var suggestions: [SearchSuggestion] = []
    @State private var suggestionsVisible = false
    @State private var history: [String] = []
    @State private var suggestionTask: Task<Void, Never>?
    @State private var suggestionGeneration = 0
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

    private var preferredQuality: AudioQuality {
        AudioQuality(rawValue: preferredQualityRaw) ?? .k128
    }

    private var currentSource: SearchSource {
        SearchSource(rawValue: searchSourceRaw) ?? .wy
    }

    private var trimmedKeyword: String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var showSuggestions: Bool {
        suggestionsVisible && !trimmedKeyword.isEmpty && !suggestions.isEmpty
    }

    /// 搜索框为空且聚焦时展示最近搜索
    private var showHistory: Bool {
        isSearchFocused && trimmedKeyword.isEmpty && !history.isEmpty
    }

    private static let historyKey = "lx.searchHistory"
    private static let historyLimit = 12

    /// 切换音源后保留当前关键词和结果，直接用新音源重新搜索。
    private func rerunSearchIfNeeded(source: SearchSource? = nil) {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Task { await search(reset: true, preserveResults: true, sourceOverride: source) }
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
                searchBar

                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        // 搜索时才显示类型切换；默认显示排行榜卡片时隐藏
                        if !trimmedKeyword.isEmpty || hasAnyResults || isSearching {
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

                    if showSuggestions {
                        suggestionPanel
                    } else if showHistory {
                        historyPanel
                    }
                }
            }
            .navigationTitle("音乐搜索")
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
            .onChange(of: scope) { _, _ in
                clearResults()
                let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                Task { await search(reset: true) }
            }
            .onChange(of: keyword) { _, newValue in
                scheduleSuggestions(for: newValue)
            }
            .onChange(of: isSearchFocused) { _, focused in
                if focused {
                    scheduleSuggestions(for: keyword)
                } else {
                    suggestionTask?.cancel()
                    suggestionGeneration &+= 1
                    // 给预测行点击留出处理时间：全局键盘收起手势会同时触发 resign。
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        guard !isSearchFocused else { return }
                        suggestionsVisible = false
                        suggestions = []
                    }
                }
            }
            .task {
                if history.isEmpty,
                   let stored = UserDefaults.standard.stringArray(forKey: Self.historyKey) {
                    let sanitized = Self.sanitizeHistory(stored)
                    history = sanitized
                    if sanitized != stored {
                        UserDefaults.standard.set(sanitized, forKey: Self.historyKey)
                    }
                }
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
            .onDisappear {
                dismissSuggestions()
            }
        }
    }

    /// 取消在途预测并隐藏面板；代次自增让已经拿到结果的任务也无法写回。
    private func dismissSuggestions() {
        suggestionTask?.cancel()
        suggestionTask = nil
        suggestionGeneration &+= 1
        suggestionsVisible = false
        suggestions = []
    }

    private func scheduleSuggestions(for text: String, sourceOverride: SearchSource? = nil) {
        suggestionTask?.cancel()
        suggestionGeneration &+= 1
        let generation = suggestionGeneration
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSearchFocused, !trimmed.isEmpty else {
            suggestionsVisible = false
            suggestions = []
            return
        }
        suggestionsVisible = true
        let source = sourceOverride ?? currentSource
        suggestionTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let items = await SearchService.shared.suggestions(
                platform: source.platform,
                keyword: trimmed,
                limit: 10
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                // 关键词、音源或聚焦状态已变化时丢弃过期结果
                guard self.suggestionGeneration == generation,
                      self.isSearchFocused,
                      self.trimmedKeyword == trimmed else { return }
                self.suggestions = items
            }
        }
    }

    private func selectSuggestion(_ suggestion: SearchSuggestion) {
        dismissSuggestions()
        isSearchFocused = false
        recordHistory(suggestion.query)
        let targetScope: SearchScope = suggestion.kind == .playlist ? .playlists : .songs
        keyword = suggestion.query
        clearResults()
        if scope != targetScope {
            // onChange(of: scope) 会用新关键词自动发起搜索
            scope = targetScope
        } else {
            Task { await search(reset: true) }
        }
    }

    // MARK: - 最近搜索

    private func recordHistory(_ raw: String) {
        let text = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !text.isEmpty else { return }
        let items = Self.sanitizeHistory([text] + history)
        history = items
        UserDefaults.standard.set(items, forKey: Self.historyKey)
    }

    /// 去空白、去重（忽略大小写）、截断超长条目并限制条数，避免脏数据让历史列表出现重复行。
    private static func sanitizeHistory(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in raw {
            let text = String(item.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            guard !text.isEmpty else { continue }
            let key = text.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(text)
            if result.count >= historyLimit { break }
        }
        return result
    }

    private func removeHistory(_ text: String) {
        history.removeAll { $0 == text }
        UserDefaults.standard.set(history, forKey: Self.historyKey)
    }

    private func clearHistory() {
        history = []
        UserDefaults.standard.removeObject(forKey: Self.historyKey)
    }

    private func selectHistory(_ text: String) {
        dismissSuggestions()
        isSearchFocused = false
        recordHistory(text)
        keyword = text
        clearResults()
        Task { await search(reset: true) }
    }

    private var historyPanel: some View {
        let shown = Array(history.prefix(6))
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("最近搜索")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                Spacer()
                Button("清空") { clearHistory() }
                    .font(.system(size: 13))
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 6)

            ForEach(shown, id: \.self) { item in
                HStack(spacing: 0) {
                    Button {
                        selectHistory(item)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 14))
                                .foregroundStyle(Color(uiColor: .secondaryLabel))
                                .frame(width: 20)
                            Text(item)
                                .font(.system(size: 16))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        removeHistory(item)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(uiColor: .tertiaryLabel))
                            .frame(width: 36, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("删除搜索记录")
                }
                if item != shown.last {
                    Divider().padding(.leading, 46)
                }
            }
        }
        .padding(.bottom, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .transition(.opacity.combined(with: .move(edge: .top)))
        .zIndex(20)
    }

    // MARK: - 输入预测

    private func suggestionRowHeight(_ item: SearchSuggestion) -> CGFloat {
        (item.subtitle?.isEmpty ?? true) ? 46 : 56
    }

    private func suggestionTint(_ kind: SearchSuggestion.Kind) -> Color {
        switch kind {
        case .song: return AM.accent
        case .artist: return Color(red: 0.95, green: 0.45, blue: 0.25)
        case .playlist: return Color(red: 0.25, green: 0.55, blue: 0.95)
        case .keyword: return Color(uiColor: .secondaryLabel)
        }
    }

    private var suggestionPanelHeight: CGFloat {
        min(suggestions.reduce(CGFloat(0)) { $0 + suggestionRowHeight($1) }, 380)
    }

    private var suggestionPanel: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(suggestions) { item in
                    Button {
                        selectSuggestion(item)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.kind.symbol)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(suggestionTint(item.kind))
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.text)
                                    .font(.system(size: 16))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if let subtitle = item.subtitle, !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.system(size: 12))
                                        .foregroundStyle(Color(uiColor: .secondaryLabel))
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(item.kind.title)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color(uiColor: .secondaryLabel))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                        .padding(.horizontal, 16)
                        .frame(height: suggestionRowHeight(item))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if item.id != suggestions.last?.id {
                        Divider().padding(.leading, 46)
                    }
                }
            }
        }
        .frame(height: suggestionPanelHeight)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .transition(.opacity.combined(with: .move(edge: .top)))
        .zIndex(20)
    }

    /// 搜索框尾部内嵌音源选择；切换音源保留关键词与当前结果，并立即用新音源重搜。
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("搜索单曲 / 歌单", text: $keyword)
                .font(.system(size: 17))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isSearchFocused)
                .onSubmit {
                    dismissSuggestions()
                    isSearchFocused = false
                    recordHistory(trimmedKeyword)
                    Task { await search(reset: true) }
                }

            if !keyword.isEmpty {
                Button {
                    dismissSuggestions()
                    keyword = ""
                    clearResults()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 20)

            Menu {
                ForEach(SearchSource.allCases) { item in
                    Button {
                        searchSourceRaw = item.rawValue
                        suggestions = []
                        // 显式把目标音源传下去，避免 Menu 闭包捕获旧 @AppStorage 值时搜错源。
                        rerunSearchIfNeeded(source: item)
                        scheduleSuggestions(for: keyword, sourceOverride: item)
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
                        .font(.system(size: 13, weight: .semibold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .accessibilityLabel("搜索音源")
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private var hasAnyResults: Bool {
        switch scope {
        case .songs: return !results.isEmpty
        case .playlists: return !playlistResults.isEmpty
        }
    }

    private var emptyIcon: String {
        switch scope {
        case .songs: return "music.note"
        case .playlists: return "music.note.list"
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
    private func trackRow(_ track: MusicTrack) -> some View {
        let downloaded = downloads.isDownloaded(track)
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

            if downloaded {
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
                        downloaded ? "已下载" : "下载",
                        systemImage: downloaded ? "arrow.down.circle.fill" : "arrow.down.circle"
                    )
                }
                .disabled(downloaded || downloads.isDownloading(track))

                Button {
                    trackForPlaylist = track
                } label: {
                    Label("添加到歌单", systemImage: "text.badge.plus")
                }

                if downloaded {
                    ShareSongButton(track: track)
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
        // 让已经在途的旧搜索失效，避免清空后旧结果又写回来。
        searchToken = UUID()
        results = []
        playlistResults = []
        hasMore = false
        page = 1
        isSearching = false
    }

    private func search(reset: Bool, preserveResults: Bool = false, sourceOverride: SearchSource? = nil) async {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let token = UUID()
        if reset {
            page = 1
            if preserveResults {
                // 切换音源：让旧请求失效，但先保留旧结果，等新结果回来再替换。
                searchToken = UUID()
            } else {
                clearResults()
            }
        }
        searchToken = token
        let source = sourceOverride ?? currentSource
        DebugLog.write("[SEARCH] \(scope.rawValue) \(source.rawValue) \(text) page=\(page)")
        isSearching = true
        errorMessage = nil
        switch scope {
        case .songs:
            // 搜索词正好是某位歌手名：直接返回该歌手的热门歌曲
            if reset {
                let hot = await SearchService.shared.artistHotSongs(
                    platform: source.platform, keyword: text, limit: 30
                )
                guard searchToken == token else { return }
                if let hot, !hot.isEmpty {
                    results = hot
                    hasMore = false
                    isSearching = false
                    let snapshot = results
                    Task { await enrichCovers(snapshot, token: token) }
                    return
                }
            }
            let items: [MusicTrack]
            do {
                items = try await fetchSongs(source: source, text: text, page: page)
            } catch is CancellationError {
                return
            } catch {
                guard searchToken == token else { return }
                errorMessage = error.localizedDescription
                isSearching = false
                return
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
            do {
                items = try await fetchPlaylists(source: source, text: text, page: page)
            } catch is CancellationError {
                return
            } catch {
                guard searchToken == token else { return }
                errorMessage = error.localizedDescription
                isSearching = false
                return
            }
            guard searchToken == token else { return }
            if reset {
                playlistResults = items
            } else {
                let existing = Set(playlistResults.map(\.id))
                playlistResults.append(contentsOf: items.filter { !existing.contains($0.id) })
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
        let nextPage = page + 1
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        switch requestedScope {
        case .songs:
            let items: [MusicTrack]
            do {
                items = try await fetchSongs(source: source, text: text, page: nextPage)
            } catch is CancellationError {
                return
            } catch {
                guard searchToken == token, scope == requestedScope else { return }
                errorMessage = error.localizedDescription
                return
            }
            guard searchToken == token, scope == requestedScope else { return }
            page = nextPage
            let existing = Set(results.map(\.id))
            let appended = items.filter { !existing.contains($0.id) }
            results.append(contentsOf: appended)
            results = sortByQuality(results)
            hasMore = !items.isEmpty
            if !appended.isEmpty {
                Task { await enrichCovers(appended, token: token) }
            }
        case .playlists:
            let items: [PlaylistResult]
            do {
                items = try await fetchPlaylists(source: source, text: text, page: nextPage)
            } catch is CancellationError {
                return
            } catch {
                guard searchToken == token, scope == requestedScope else { return }
                errorMessage = error.localizedDescription
                return
            }
            guard searchToken == token, scope == requestedScope else { return }
            page = nextPage
            let existingPlaylists = Set(playlistResults.map(\.id))
            playlistResults.append(contentsOf: items.filter { !existingPlaylists.contains($0.id) })
            hasMore = !items.isEmpty
        }
    }

    private func fetchSongs(source: SearchSource, text: String, page: Int) async throws -> [MusicTrack] {
        try await SearchService.shared.search(platform: source.platform, keyword: text, page: page, limit: 30)
    }

    private func fetchPlaylists(source: SearchSource, text: String, page: Int) async throws -> [PlaylistResult] {
        try await SearchService.shared.searchPlaylists(platform: source.platform, keyword: text, page: page, limit: 30)
    }

    private func enrichCovers(_ items: [MusicTrack], token: UUID) async {
        let targets = items.filter { $0.imageURL == nil }
        guard !targets.isEmpty else { return }
        let maxConcurrent = 6
        await withTaskGroup(of: (String, URL?).self) { group in
            var nextIndex = 0
            // 限制并发，避免一次搜索同时发出几十个封面请求
            while nextIndex < min(maxConcurrent, targets.count) {
                let track = targets[nextIndex]
                nextIndex += 1
                group.addTask {
                    (track.id, await CoverService.shared.coverURL(for: track))
                }
            }
            while let (trackID, url) = await group.next() {
                // 已开始新的搜索：停止为过期结果继续补封面
                if searchToken != token {
                    group.cancelAll()
                    return
                }
                // 结果列表可能已重排/过滤，按 id 定位而不是按下标
                if let url,
                   let index = results.firstIndex(where: { $0.id == trackID }),
                   results[index].imageURL == nil {
                    results[index].imageURL = url
                }
                if !Task.isCancelled, searchToken == token, nextIndex < targets.count {
                    let track = targets[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        (track.id, await CoverService.shared.coverURL(for: track))
                    }
                }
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
    @State private var loadMoreFailed = false
    @State private var isSaving = false
    @State private var loadFailed = false

    private let pageSize = 100

    private var isFavorited: Bool {
        playlists.playlists.contains { $0.name == playlist.name }
    }

    var body: some View {
        Group {
                if tracks.isEmpty && isLoading {
                    ProgressView("正在加载歌单")
                } else if tracks.isEmpty && loadFailed {
                    VStack(spacing: 12) {
                        ContentUnavailableView("加载失败", systemImage: "exclamationmark.triangle")
                        Button("重试") { Task { await load() } }
                            .buttonStyle(.bordered)
                    }
                } else if tracks.isEmpty {
                    ContentUnavailableView("歌单为空", systemImage: "music.note.list")
                } else {
                    List {
                        Section {
                            HStack(spacing: 12) {
                                AMPlayShuffleBar(
                                    isEnabled: !tracks.isEmpty,
                                    onPlay: { playAll() },
                                    onShuffle: { shuffleAll() }
                                )
                                BatchDownloadButton(tracks: tracks, listName: "该歌单")
                            }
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

                            if hasMore || isLoadingMore || loadMoreFailed {
                                HStack {
                                    Spacer()
                                    if isLoadingMore {
                                        ProgressView().controlSize(.small)
                                    } else if loadMoreFailed {
                                        Button("重试加载") {
                                            loadMoreFailed = false
                                            Task { await loadMore() }
                                        }
                                        .font(.system(size: 13))
                                        .buttonStyle(.plain)
                                        .foregroundStyle(AM.accent)
                                    } else {
                                        ProgressView().controlSize(.small).hidden()
                                    }
                                    Spacer()
                                }
                                .frame(height: 44)
                                .onAppear {
                                    guard !loadMoreFailed else { return }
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
                            Image(systemName: isFavorited ? "heart.fill" : "heart")
                        }
                    }
                    .disabled(isSaving || tracks.isEmpty || isFavorited)
                    .accessibilityLabel(isFavorited ? "已收藏歌单" : "收藏歌单")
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
            .downloadErrorTip(downloads)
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

            if downloadingID == track.id || downloads.isDownloading(track) {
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
                    let downloaded = downloads.isDownloaded(track)
                    let downloading = downloads.isDownloading(track)
                    Label(
                        downloaded ? "已下载" : (downloading ? "下载中" : "下载"),
                        systemImage: downloaded ? "arrow.down.circle.fill" : "arrow.down.circle"
                    )
                }
                .disabled(downloadingID != nil || downloads.isDownloaded(track) || downloads.isDownloading(track))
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
            loadFailed = false
            let first = try await SearchService.shared.playlistSongs(playlist, page: 1, limit: pageSize)
            tracks = first
            page = 1
            hasMore = first.count >= pageSize
            loadMoreFailed = false
        } catch is CancellationError {
            return
        } catch {
            loadFailed = tracks.isEmpty
            errorMessage = error.localizedDescription
        }
    }

    /// 滚动到底部时继续加载
    private func loadMore() async {
        guard hasMore, !isLoadingMore, !isSaving else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let targetPage = page + 1
        do {
            let next = try await SearchService.shared.playlistSongs(playlist, page: targetPage, limit: pageSize)
            // 收藏歌单等操作可能已经推进了分页，丢弃过期结果
            guard targetPage == page + 1 else { return }
            page = targetPage
            let existing = Set(tracks.map(\.id))
            let fresh = next.filter { !existing.contains($0.id) }
            hasMore = next.count >= pageSize && !fresh.isEmpty
            loadMoreFailed = false
            tracks.append(contentsOf: fresh)
            DebugLog.write("[PLAYLIST] loaded page=\(page) total=\(tracks.count) hasMore=\(hasMore)")
        } catch is CancellationError {
            return
        } catch {
            // 保留 hasMore 并显示重试按钮，避免一次失败后永久停在半截歌单
            loadMoreFailed = true
            DebugLog.write("[PLAYLIST] load more failed \(error.localizedDescription)")
        }
    }

    /// 收藏歌单：把剩余页也拉完，整份存成本地歌单
    private func savePlaylist() async {
        guard !isSaving, !isFavorited else { return }
        isSaving = true
        defer { isSaving = false }

        var all = tracks
        var nextPage = page
        var more = hasMore
        var incomplete = false
        while more, nextPage < 30 {
            do {
                let chunk = try await SearchService.shared.playlistSongs(
                    playlist, page: nextPage + 1, limit: pageSize
                )
                nextPage += 1
                let existing = Set(all.map(\.id))
                let fresh = chunk.filter { !existing.contains($0.id) }
                if fresh.isEmpty { break }
                all.append(contentsOf: fresh)
                more = chunk.count >= pageSize
            } catch {
                incomplete = true
                break
            }
        }
        if more, nextPage >= 30 { incomplete = true }

        let target = playlists.create(name: playlist.name)
        playlists.add(all, to: target.id)
        tracks = all
        page = max(page, nextPage)
        hasMore = more
        if incomplete {
            TipCenter.shared.show(
                "已收藏《\(playlist.name)》· \(all.count) 首（其余歌曲未加载）",
                symbol: "heart.fill",
                tint: AM.accent
            )
        } else {
            TipCenter.shared.show("已收藏《\(playlist.name)》· \(all.count) 首", symbol: "heart.fill", tint: AM.accent)
        }
    }

    private func playAll() {
        Task { await coordinator.playAll(tracks) }
    }

    private func shuffleAll() {
        Task { await coordinator.shuffleAll(tracks) }
    }

    private func download(_ track: MusicTrack) async {
        guard downloadingID == nil else { return }
        downloadingID = track.id
        defer { downloadingID = nil }
        // 入队失败（未加载音源等）由 downloads.errorMessage 与 .downloadErrorTip 统一提示
        await downloads.enqueue(track: track, source: sources)
    }
}

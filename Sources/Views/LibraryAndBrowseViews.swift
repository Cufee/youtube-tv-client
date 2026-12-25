import SwiftUI
import TVUIKit
import YouTubeTVKit

// MARK: - Subscriptions Tab

struct SubscriptionsView: View {
    @Bindable var appState: AppState
    @State private var selectedVideo: YouTubeVideo?
    @State private var selectedChannel: YouTubeChannel?

    @Environment(\.pageFocus) private var pageFocus
    @Environment(\.pageFocusModel) private var focusModel
    /// True while Try Again reloads the signed-out page's public videos.
    @State private var isRetrying = false
    /// Whether the filters hid every video when Try Again was pressed.
    @State private var retriesBehindFilters = false
    /// What that reload brought first, to take focus from Try Again when it goes.
    @State private var focusAfterRetry: String?

    private static let retryID = "subscriptions_retry"
    private static let clearFiltersID = "subscriptions_clear_filters"
    private static let discoverGridID = "subs_discover"
    private static let featuredPrefix = "featured_channel_"

    /// Whether the public videos the signed-out page shows are still on their way.
    private var isPublicBrowsePending: Bool {
        YouTubeBrowseCategory.allCases.contains { appState.browseShelves[$0]?.isPending ?? true }
    }

    /// Videos came, and Hide Shorts or Hide Live hides every one of them.
    private var allPublicVideosAreFiltered: Bool {
        !appState.allBrowseVideos.isEmpty && appState.filterVideos(appState.allBrowseVideos).isEmpty
    }

    /// Reloads the public videos, from YouTube and not from what was kept of the last load. Try
    /// Again stays where it is, saying so, until they have loaded or failed again, as Home's does.
    /// When the reload brings videos to show, Try Again goes, and the first thing on the page
    /// takes its place: focus if the button had it, or the place the rail returns to if the rail
    /// was opened from it. When it brings none, the button and its focus stay.
    private func retryPublicBrowse() {
        guard !isRetrying else { return }
        retriesBehindFilters = allPublicVideosAreFiltered
        isRetrying = true
        Task {
            await appState.refreshAllShelves(forceRefresh: true)
            handFocusToFirstThing(from: Self.retryID)
            isRetrying = false
        }
    }

    /// When there are videos to show, the panel goes, and its button `id` with it. The first
    /// thing on the page takes the button's place: focus if the button had it, or the place the
    /// rail returns to if the rail was opened from it.
    private func handFocusToFirstThing(from id: String) {
        guard let upload = appState.filterVideos(appState.allBrowseVideos).first else { return }
        let first = appState.featuredChannels.first.map { Self.featuredPrefix + $0.id }
            ?? RowGroupedVideoGrid.itemID(gridID: Self.discoverGridID, videoID: upload.id)
        if focusModel?.focused == id {
            focusModel?.request(first)
            focusAfterRetry = first
        } else {
            focusModel?.returnInstead(of: id, to: first)
        }
    }

    /// Whether the uploads' placeholder has focus, or had it when the uploads replaced it.
    @State private var uploadsPlaceholderHasFocus = false
    /// The first upload, to take that focus. Left to the system it goes to the first channel,
    /// at the top of the page.
    @State private var focusAfterLoading: String?

    private static let uploadsGridID = "subs"

    var body: some View {
        // The rail's pill names the page, so it opens straight on its content.
        PageScroll {
            if appState.activeAccount == nil {
                SignInPrompt(
                    title: "Sign in for your subscriptions",
                    detail: "Sign-in is optional. Until then, here are featured channels and popular uploads.",
                    appState: appState
                )

                let popular = appState.filterVideos(appState.allBrowseVideos)
                if !appState.featuredChannels.isEmpty {
                    ChannelShelf(title: "Featured Channels", channels: appState.featuredChannels, idPrefix: Self.featuredPrefix) {
                        selectedChannel = $0
                    }
                } else if popular.isEmpty && isPublicBrowsePending && !isRetrying {
                    ChannelShelfSkeleton(title: "Featured Channels")
                }

                if isRetrying || (popular.isEmpty && !isPublicBrowsePending) {
                    // Nothing came, or the filters hide all of it: Home's view for either. While
                    // Try Again reloads, it stays, so focus stays in the page.
                    // The reload empties the lists and fills them topic by topic: what the
                    // panel said when Try Again was pressed stands until the reload is over.
                    BrowseEmptyOrOfflineState(
                        hasActiveFilters: isRetrying ? retriesBehindFilters : allPublicVideosAreFiltered,
                        retryIdentifier: Self.retryID,
                        clearFiltersIdentifier: Self.clearFiltersID,
                        isRetrying: isRetrying,
                        onClearFilters: {
                            appState.setHideShorts(false)
                            appState.setHideLiveContent(false)
                            handFocusToFirstThing(from: Self.clearFiltersID)
                        },
                        onRetry: retryPublicBrowse
                    )
                } else if popular.isEmpty {
                    PageSection(title: "Popular Uploads") {
                        ShelfSkeleton()
                    }
                } else {
                    PageSection(title: "Popular Uploads") {
                        RowGroupedVideoGrid(
                            gridID: Self.discoverGridID,
                            videos: Array(popular.prefix(24)),
                            progressLookup: { appState.progressByVideoID[$0] },
                            onSelect: { appState.startPlayback(video: $0, queue: popular) },
                            onPlayImmediate: { appState.startPlayback(video: $0, queue: popular) },
                            onOpenDetails: { selectedVideo = $0 },
                            onOpenChannel: { selectedChannel = $0 }
                        )
                    }
                }
            } else {
                if !appState.subscribedChannels.isEmpty {
                    // Headed like every other row, which also keeps a focused avatar clear of the
                    // rail's pill.
                    ChannelShelf(channels: appState.subscribedChannels, idPrefix: "sub_channel_") {
                        selectedChannel = $0
                    }
                } else if appState.subscriptionsShelf.isPending {
                    // The channels come before the uploads: their row is kept for them, so the
                    // uploads' placeholder, which may have focus, is not pushed down the page.
                    ChannelShelfSkeleton()
                }

                switch appState.filterShelf(appState.subscriptionsShelf) {
                case .pending:
                    PageSection(title: "Recent Uploads") {
                        ShelfSkeleton()
                            .holdsPageFocus("subscriptions_loading", isFocused: $uploadsPlaceholderHasFocus)
                            .accessibilityLabel("Loading recent uploads")
                    }
                case .loaded(let videos):
                    PageSection(title: "Recent Uploads") {
                        RowGroupedVideoGrid(
                            gridID: Self.uploadsGridID,
                            videos: videos,
                            progressLookup: { appState.progressByVideoID[$0] },
                            onSelect: { appState.startPlayback(video: $0, queue: videos) },
                            onPlayImmediate: { appState.startPlayback(video: $0, queue: videos) },
                            onOpenDetails: { selectedVideo = $0 },
                            onOpenChannel: { selectedChannel = $0 }
                        )
                    }
                    .onAppear {
                        // The placeholder's focus passes to the first upload, in the update after
                        // the one that binds the card. Not when the rail has focus, and the
                        // placeholder's focus is then forgotten, not kept for a later list.
                        let placeholderHadFocus = uploadsPlaceholderHasFocus
                        uploadsPlaceholderHasFocus = false
                        guard placeholderHadFocus, focusModel?.railHasFocus != true, let first = videos.first else { return }
                        let id = RowGroupedVideoGrid.itemID(gridID: Self.uploadsGridID, videoID: first.id)
                        focusModel?.request(id)
                        focusAfterLoading = id
                    }
                    .onChange(of: focusAfterLoading) { _, id in
                        guard let id else { return }
                        focusAfterLoading = nil
                        // The rail may have taken focus since.
                        guard focusModel?.railHasFocus != true else { return }
                        pageFocus?.wrappedValue = id
                    }
                case .empty(let reason):
                    PageUnavailableView.empty(reason, retryIdentifier: "subscriptions_retry") {
                        Task { await appState.refreshAllShelves() }
                    }
                    .onAppear { uploadsPlaceholderHasFocus = false }
                case .failed:
                    PageUnavailableView.failed(LoadFailure.message("your subscriptions")) {
                        Task { await appState.refreshAllShelves() }
                    }
                    .onAppear { uploadsPlaceholderHasFocus = false }
                }
            }
        }
        .onChange(of: focusAfterRetry) { _, id in
            // After the update that shows it.
            guard let id else { return }
            focusAfterRetry = nil
            pageFocus?.wrappedValue = id
        }
        .pageDestination(item: $selectedVideo) { video in
            let queue = appState.activeAccount == nil ? appState.allBrowseVideos : appState.subscriptionsShelf.items
            VideoDetailView(appState: appState, video: video, queue: .videos(queue))
        }
        .pageDestination(item: $selectedChannel) { channel in
            ChannelDetailView(appState: appState, channel: channel)
        }
    }
}

// MARK: - Library Tab

struct LibraryView: View {
    @Bindable var appState: AppState
    @State private var selectedVideo: YouTubeVideo?
    @State private var selectedChannel: YouTubeChannel?

    /// One honest line about what the app cannot show yet.
    private var syncNote: String? {
        appState.activeAccount == nil ? nil : "Watch Later from your account is not listed here yet."
    }

    var body: some View {
        PageScroll { shelves }
        .pageDestination(item: $selectedVideo) { video in
            VideoDetailView(appState: appState, video: video, queue: .videos(appState.likedVideosShelf.items))
        }
        .pageDestination(item: $selectedChannel) { channel in
            ChannelDetailView(appState: appState, channel: channel)
        }
    }

    @ViewBuilder private var shelves: some View {
        let visibleContinue = appState.continueWatchingVideos
        if !visibleContinue.isEmpty {
            VideoShelfRow(
                shelfID: "library_continue",
                title: "Continue Watching",
                state: .loaded(visibleContinue),
                progressLookup: { appState.progressByVideoID[$0] },
                onSelect: { appState.startPlayback(video: $0, queue: visibleContinue) },
                onPlayImmediate: { appState.startPlayback(video: $0, queue: visibleContinue) },
                onOpenDetails: { selectedVideo = $0 },
                onOpenChannel: { selectedChannel = $0 },
                onRetry: { Task { await appState.refreshContinueWatchingOnly() } }
            )
        }

        if appState.activeAccount == nil {
            SignInPrompt(
                title: "Sign in for playlists and Liked Videos",
                detail: "Sign-in is optional. What you watch here resumes on this \(PlaybackPlatform.deviceName) either way.",
                appState: appState
            )
        }

        if appState.activeAccount != nil {
            let likedState = appState.filterShelf(appState.likedVideosShelf)
            let nothingElseListed: Bool = {
                if case .empty = likedState { return visibleContinue.isEmpty }
                return false
            }()
            // The shelf keeps its place whatever happened to it: a failure shows Try Again
            // where the playlists would be, instead of the shelf silently going missing.
            switch appState.playlistsShelf {
            case .loaded(let playlists):
                PlaylistShelfRow(title: "Playlists", playlists: playlists, appState: appState)
            case .pending:
                PageSection(title: "Playlists") {
                    ShelfSkeleton(captionHeight: PlaylistCardLabel.captionHeight, bottomInset: TVStyle.shelfBottomInset)
                        .holdsPageFocus("library_playlists_loading")
                        .accessibilityLabel("Loading playlists")
                }
            case .empty(let reason):
                PageSection(title: "Playlists") {
                    // A Library with nothing in it at all still has one control, so focus has
                    // somewhere to be and Back works as on every other page.
                    SectionMessage(
                        text: reason,
                        actionTitle: "Refresh",
                        actionIdentifier: "library_refresh",
                        action: nothingElseListed ? { Task { await appState.refreshAllShelves() } } : nil
                    )
                }
            case .failed:
                PageSection(title: "Playlists") {
                    SectionMessage(
                        text: LoadFailure.message("your playlists"),
                        actionIdentifier: "retry_library_playlists"
                    ) {
                        Task { await appState.refreshAllShelves() }
                    }
                }
            }

            VideoShelfRow(
                shelfID: "library_liked",
                title: "Liked Videos",
                state: likedState.humanised("your Liked Videos"),
                progressLookup: { appState.progressByVideoID[$0] },
                onSelect: { appState.startPlayback(video: $0, queue: likedState.items) },
                onPlayImmediate: { appState.startPlayback(video: $0, queue: likedState.items) },
                onOpenDetails: { selectedVideo = $0 },
                onOpenChannel: { selectedChannel = $0 },
                onRetry: { Task { await appState.refreshAllShelves() } }
            )
        }

        if let syncNote {
            Text(syncNote)
                .font(Theme.cardSubtitle)
                .foregroundStyle(Theme.textSecondary)
                // A closing note: far enough under the last shelf that it is read after it,
                // not glimpsed at the bottom edge beside it.
                .padding(.top, Theme.sectionGap)
                .accessibilityIdentifier("library_sync_note")
        }
    }
}

// MARK: - History Tab

/// Local plays are available even when signed out or YouTube cannot load the account's history.
struct HistoryView: View {
    @Bindable var appState: AppState
    @State private var selectedVideo: YouTubeVideo?
    @State private var selectedChannel: YouTubeChannel?
    /// The account this opening has loaded the list for. Once per opening: coming back from a
    /// pushed page leaves the list, and focus, alone, unless that page signed someone in.
    @State private var loadedAccountID: String?
    /// The card focus last reached, to ask for more when a new list puts it near the end.
    @State private var focusedVideoID: String?

    var body: some View {
        PageScroll {
            Group {
                switch appState.filterShelf(appState.watchHistory) {
                case .pending:
                    // Focusable, so Back on the rail has somewhere to go while the list loads, and
                    // Try Again's focus stays in the page and passes to the first card.
                    ShelfSkeleton()
                        .holdsPageFocus("history_loading")
                        .accessibilityLabel("Loading watch history")
                case .loaded(let videos):
                    // The rest loads as focus nears the end, as Home's feed does: no button to
                    // press, and none to vanish from under focus when the list is complete.
                    let lastRowStart = (videos.count - 1) / RowGroupedVideoGrid.defaultColumns * RowGroupedVideoGrid.defaultColumns
                    let nearEnd = Set(videos[lastRowStart...].map(\.id))
                    RowGroupedVideoGrid(
                        gridID: "history",
                        videos: videos,
                        progressLookup: { appState.progressByVideoID[$0] },
                        onSelect: { appState.startPlayback(video: $0, queue: videos) },
                        onPlayImmediate: { appState.startPlayback(video: $0, queue: videos) },
                        onOpenDetails: { selectedVideo = $0 },
                        onOpenChannel: { selectedChannel = $0 },
                        onFocus: { video in
                            focusedVideoID = video.id
                            guard nearEnd.contains(video.id) else { return }
                            Task { await appState.loadMoreWatchHistory() }
                        }
                    )
                    // A reload can put a new list under a card focus is resting on: if that is
                    // now its last row, nothing moves focus there to ask for the rest. The new
                    // list's continuation can equal the old one's, so the list itself is watched.
                    .onChange(of: appState.watchHistoryList) {
                        guard let focusedVideoID, nearEnd.contains(focusedVideoID) else { return }
                        Task { await appState.loadMoreWatchHistory() }
                    }
                    // A part that adds less than a row leaves focus on the last row, too.
                    .onChange(of: appState.watchHistoryContinuation) { _, next in
                        guard next != nil, let focusedVideoID, nearEnd.contains(focusedVideoID) else { return }
                        Task { await appState.loadMoreWatchHistory() }
                    }
                case .empty(let reason):
                    PageUnavailableView.empty(reason, retryIdentifier: "history_retry") {
                        Task { await appState.refreshWatchHistory() }
                    }
                case .failed:
                    PageUnavailableView.failed(LoadFailure.message("your watch history"), retryIdentifier: "history_retry") {
                        Task { await appState.refreshWatchHistory() }
                    }
                }
            }
        }
        .task(id: appState.activeAccount?.id) {
            let accountID = appState.activeAccount?.id ?? "guest"
            guard loadedAccountID != accountID else { return }
            loadedAccountID = accountID
            await appState.refreshWatchHistory()
        }
        .pageDestination(item: $selectedVideo) { video in
            VideoDetailView(appState: appState, video: video, queue: .videos(appState.watchHistory.items))
        }
        .pageDestination(item: $selectedChannel) { channel in
            ChannelDetailView(appState: appState, channel: channel)
        }
    }
}

extension ShelfLoadState {
    /// The same state with a failure's raw error swapped for a sentence a viewer can act on.
    func humanised(_ what: String) -> ShelfLoadState {
        if case .failed(_, let retryCount) = self {
            return .failed(message: LoadFailure.message(what), retryCount: retryCount)
        }
        return self
    }
}

/// The signed-out invitation: the button at the leading edge, in line with the rows under it, so
/// Down from it reaches the first channel or card; its explanation sits beside it on one row.
private struct SignInPrompt: View {
    let title: String
    let detail: String
    @Bindable var appState: AppState

    var body: some View {
        HStack(alignment: .center, spacing: 28) {
            PageLink {
                AccountSignInView(appState: appState)
            } label: {
                Label("Sign In", systemImage: "person.crop.circle")
            }
            .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
            .pageItem("optional_sign_in_button")

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.cardTitle)
                    .foregroundStyle(.white)
                Text(detail)
                    .font(Theme.cardSubtitle)
                    .foregroundStyle(Theme.textSecondary)
            }
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tvFocusSection()
    }
}

// MARK: - Playlist Detail

struct PlaylistDetailView: View {
    @Bindable var appState: AppState
    let playlist: YouTubePlaylist
    @State private var state: ShelfLoadState<YouTubeVideo> = .pending
    @State private var selectedVideo: YouTubeVideo?
    @State private var selectedChannel: YouTubeChannel?
    @FocusState private var focusedAction: Action?

    private enum Action: Hashable { case playAll, setHome }

    private var isHomeDestination: Bool {
        if case .playlist(let id, _) = appState.homeDestination { return id == playlist.id }
        return false
    }

    /// The count comes from what actually loaded, so an empty or failed playlist never claims videos.
    private func countLabel(_ visible: ShelfLoadState<YouTubeVideo>) -> String? {
        let count: Int
        switch visible {
        case .pending: count = playlist.itemCount
        case .loaded(let videos): count = videos.count
        case .empty, .failed: return nil
        }
        guard count > 0 else { return nil }
        return count == 1 ? "1 video" : "\(count) videos"
    }

    var body: some View {
        let visible = appState.filterShelf(state)
        PageScroll {
            PageBackdrop(url: playlist.thumbnailURL, height: 560, blurRadius: 24)
        } content: {
            // Title, its count on the line under it, then the actions at the leading edge: Up from
            // the first card reaches Play All.
            VStack(alignment: .leading, spacing: Theme.titleGap) {
                VStack(alignment: .leading, spacing: 8) {
                    PageTitle(playlist.title)
                    if let countLabel = countLabel(visible) {
                        Text(countLabel)
                            .font(Theme.fact)
                            .foregroundStyle(.white.opacity(0.85))
                            .accessibilityIdentifier("playlist_count")
                            .pageLine()
                    }
                }

                GlassEffectContainer(spacing: Theme.controlGap / 2) {
                    HStack(spacing: Theme.controlGap) {
                        Button {
                            if let first = visible.items.first {
                                appState.startPlayback(video: first, queue: visible.items)
                            }
                        } label: {
                            Label("Play All", systemImage: "play.fill")
                        }
                        .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                        .disabled(visible.items.isEmpty)
                        .tvFocused($focusedAction, equals: .playAll)
                        .pageItem("playlist_play_all")
                        .tvDefaultFocus()

                        Button {
                            appState.setHomeDestination(
                                isHomeDestination ? .defaultHome : .playlist(id: playlist.id, title: playlist.title)
                            )
                        } label: {
                            Label(
                                isHomeDestination ? "Home Playlist" : "Set as Home",
                                systemImage: isHomeDestination ? "checkmark" : "house"
                            )
                        }
                        .tvButtonStyle(TVPillButtonStyle(isPrimary: isHomeDestination))
                        .tvFocused($focusedAction, equals: .setHome)
                        .pageItem("playlist_set_home")
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 300, alignment: .bottomLeading)
            .tvFocusSection()

            switch visible {
            case .pending:
                ShelfSkeleton()
            case .loaded(let videos):
                RowGroupedVideoGrid(
                    gridID: "pl_\(playlist.id)",
                    videos: videos,
                    progressLookup: { appState.progressByVideoID[$0] },
                    onSelect: { appState.startPlayback(video: $0, queue: videos) },
                    onPlayImmediate: { appState.startPlayback(video: $0, queue: videos) },
                    onOpenDetails: { selectedVideo = $0 },
                    onOpenChannel: { selectedChannel = $0 }
                )
            case .empty(let reason):
                PageUnavailableView.empty(reason)
            case .failed(let message, _):
                // Try Again is what the viewer needs here, so it takes focus from Set as Home.
                PageUnavailableView.failed(message, retryIdentifier: "playlist_retry", focusesRetry: true) {
                    Task { await load() }
                }
            }
        }
        .pageDestination(item: $selectedVideo) { video in
            VideoDetailView(appState: appState, video: video, queue: .videos(state.items))
        }
        .pageDestination(item: $selectedChannel) { channel in
            ChannelDetailView(appState: appState, channel: channel)
        }
        .reportsPushedPage()
        .task(id: playlist.id) {
            // The task starts again each time a page pushed from this one is popped. The videos
            // stay as they were, so Back lands on the one it left from.
            if !state.hasResult { await load() }
        }
        .onChange(of: state.items.isEmpty) { _, isEmpty in
            // Play All is disabled while loading, so the page's first focus went to Set as Home.
            if !isEmpty, focusedAction == .setHome { focusedAction = .playAll }
        }
    }

    private func load() async {
        let retry = if case .failed = state { true } else { false }
        state = .pending
        do {
            let items = try await appState.playlistVideos(id: playlist.id, retry: retry)
            state = items.isEmpty ? .empty(reason: "This playlist is empty.") : .loaded(items)
            appState.prefetchThumbnails(for: items)
        } catch {
            Task { await DiagnosticsTrace.shared.addNote("playlist failed") }
            state = .failed(message: LoadFailure.message("this playlist"), retryCount: 1)
        }
    }
}

// MARK: - Search Tab (works signed out or signed in)

struct SearchView: View {
    @Bindable var appState: AppState
    @State private var selectedVideo: YouTubeVideo?
    @State private var selectedChannel: YouTubeChannel?
    #if os(tvOS)
    @State private var isScrolled = false
    @Environment(\.railEntersPageAtTop) private var railEntersAtKeyboard
    #endif
    @Environment(\.pageFocus) private var pageFocus
    @Environment(\.pageFocusModel) private var focusModel

    private static let clearID = "search_clear"
    private static let showPopularID = "search_show_popular"

    /// The first control under the keyboard: Clear Search with a query, otherwise the first
    /// popular video, or Show Popular Videos when there are none.
    private func keyboardFallback(_ catalog: SearchCatalog) -> String {
        guard catalog.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return Self.clearID }
        guard let first = appState.filterVideos(appState.allBrowseVideos).first else { return Self.showPopularID }
        return RowGroupedVideoGrid.itemID(gridID: "search_popular", videoID: first.id)
    }

    var body: some View {
        @Bindable var catalog = appState.searchCatalog
        page
            .onChange(of: catalog.query) { _, _ in
                appState.searchCatalog.search(using: appState.publicBrowseClient, visible: appState.filterVideos)
                appState.searchCatalog.suggest(using: appState.publicBrowseClient)
            }
            .pageDestination(item: $selectedVideo) { video in
                let queue = catalog.results.items.isEmpty ? appState.allBrowseVideos : catalog.results.items
                VideoDetailView(appState: appState, video: video, queue: .videos(queue))
            }
            .pageDestination(item: $selectedChannel) { channel in
                ChannelDetailView(appState: appState, channel: channel)
            }
    }

    #if os(tvOS)
    @ViewBuilder
    private var page: some View {
        @Bindable var catalog = appState.searchCatalog
        // The search field clears the rail's pill; the results follow it directly.
        PageScroll(clearsPill: false, scrolled: $isScrolled) {
            // Right from the rail enters Search at its keyboard, whichever rail row it is pressed
            // on: until then nothing under the keyboard takes focus.
            Group { results(catalog) }
                .disabled(railEntersAtKeyboard)
        }
        .searchable(text: $catalog.query, prompt: Self.prompt)
        // The system's own row of suggestions under the field: Select on one makes it the query.
        .searchSuggestions {
            ForEach(catalog.suggestions, id: \.self) { suggestion in
                Text(suggestion).searchCompletion(suggestion)
            }
        }
        // The keyboard is the system's, and the app cannot focus it: Back on a rail opened from it
        // goes to the first control under it instead, the query kept.
        .preference(key: PageFallbackFocusKey.self, value: keyboardFallback(catalog))
        .safeAreaPadding(.top, Theme.pageTop)
        // The keyboard scrolls away with the results, so it fades under the pill with them.
        .pageTopFade(isOn: isScrolled)
    }
    #else
    private var page: some View {
        @Bindable var catalog = appState.searchCatalog
        // The field is part of the page, so it scrolls away with it as tvOS's does.
        return PageScroll {
            VStack(alignment: .leading, spacing: Theme.sectionGap) { results(catalog) }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.safeAreaSide)
                .padding(.top, 27)
                .tvSearchable(text: $catalog.query, prompt: Self.prompt, suggestions: catalog.suggestions)
                .padding(.top, -1)
                .padding(.horizontal, -Theme.safeAreaSide)
        }
    }
    #endif

    private static let prompt = "Videos, channels, or topics"

    @ViewBuilder
    private func results(_ catalog: SearchCatalog) -> some View {
        if catalog.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let popular = appState.filterVideos(appState.allBrowseVideos)
            if !popular.isEmpty {
                PageSection(title: "Popular Right Now") {
                    RowGroupedVideoGrid(
                        gridID: "search_popular",
                        videos: Array(popular.prefix(16)),
                        progressLookup: { appState.progressByVideoID[$0] },
                        onSelect: { appState.startPlayback(video: $0, queue: popular) },
                        onPlayImmediate: { appState.startPlayback(video: $0, queue: popular) },
                        onOpenDetails: { selectedVideo = $0 },
                        onOpenChannel: { selectedChannel = $0 }
                    )
                }
            } else {
                VStack(spacing: 32) {
                    TVStateMessage(
                        symbol: "magnifyingglass", title: "Search YouTube",
                        message: "Find videos, channels, or topics."
                    )
                    Button {
                        Task { await appState.refreshAllShelves() }
                    } label: {
                        Label("Show Popular Videos", systemImage: "arrow.clockwise")
                    }
                    .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                    .pageItem(Self.showPopularID)
                }
                .frame(maxWidth: .infinity)
            }
        } else {
            Button {
                // The button goes with the query, so focus moves to what replaces it.
                catalog.query = ""
                let next = keyboardFallback(catalog)
                focusModel?.request(next)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    pageFocus?.wrappedValue = next
                }
            } label: {
                Label("Clear Search", systemImage: "xmark.circle")
            }
            .tvButtonStyle(TVPillButtonStyle())
            .pageItem(Self.clearID)
            .frame(maxWidth: .infinity, alignment: .leading)
            .tvFocusSection()

            if !catalog.channels.isEmpty {
                ChannelShelf(channels: catalog.channels, idPrefix: "search_channel_") {
                    selectedChannel = $0
                }
            }

            switch appState.filterShelf(catalog.results) {
            case .pending:
                PageSection(title: "Videos") {
                    ShelfSkeleton()
                }
            case .loaded(let videos):
                // Focus on the last row loads the next page, as on Home: a Load More
                // button kept focus under the new videos, so Up reached the last of them.
                let nearEnd = Set(videos.suffix(4).map(\.id))
                PageSection(title: "Videos") {
                    RowGroupedVideoGrid(
                        gridID: "search",
                        videos: videos,
                        progressLookup: { appState.progressByVideoID[$0] },
                        onSelect: { appState.startPlayback(video: $0, queue: videos) },
                        onPlayImmediate: { appState.startPlayback(video: $0, queue: videos) },
                        onOpenDetails: { selectedVideo = $0 },
                        onOpenChannel: { selectedChannel = $0 },
                        onFocus: { video in
                            guard catalog.continuationToken != nil, nearEnd.contains(video.id) else { return }
                            Task { await appState.searchCatalog.loadMore(using: appState.publicBrowseClient, visible: appState.filterVideos) }
                        }
                    )
                }
            case .empty(let reason):
                if case .empty = catalog.results, catalog.channels.isEmpty {
                    TVStateMessage(symbol: "magnifyingglass", title: "No Results",
                                   message: "No videos or channels found for “\(catalog.query)”.")
                } else {
                    // Only channels matched, or Hide Shorts / Hide Live removed every video.
                    PageUnavailableView.empty(reason)
                }
            case .failed:
                PageUnavailableView.failed(LoadFailure.message("search results"), retryIdentifier: "search_retry") {
                    appState.searchCatalog.search(using: appState.publicBrowseClient, visible: appState.filterVideos)
                }
            }
        }
    }
}

// MARK: - Channel Detail Screen

struct ChannelDetailView: View {
    let appState: AppState
    let channel: YouTubeChannel

    var body: some View {
        ChannelDetailPage(appState: appState, channel: channel)
            .id(appState.detailKey(for: channel.id))
    }
}

private struct ChannelDetailPage: View {
    let appState: AppState
    let channel: YouTubeChannel
    @State private var pageState: ShelfLoadState<YouTubeVideo> = .pending
    @State private var loadedChannel: YouTubeChannel?
    @State private var bannerURL: String?
    @State private var descriptionText: String = ""
    @State private var continuation: String?
    @State private var isLoadingMore = false
    @State private var selectedVideo: YouTubeVideo?

    private var effectiveChannel: YouTubeChannel {
        loadedChannel ?? channel
    }

    private var statsLine: String {
        [effectiveChannel.handle ?? "", effectiveChannel.subscriberLabel]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var body: some View {
        PageScroll {
            // The banner runs from screen edge to screen edge, under the rail; without one, the
            // avatar's colours stand in, blurred.
            PageBackdrop(
                url: bannerURL ?? effectiveChannel.avatarURL,
                height: 480,
                blurRadius: bannerURL == nil ? 40 : 0
            )
        } content: {
            // Compact YouTube channel strip (no oversized movie hero)
            HStack(alignment: .center, spacing: 28) {
                Artwork(
                    url: effectiveChannel.avatarURL(pixels: Int(ArtworkSize.avatar)),
                    maxPixelSize: ArtworkSize.avatar,
                    placeholderSymbol: "person.circle.fill"
                )
                .frame(width: 140, height: 140)
                .clipShape(Circle())

                VStack(alignment: .leading, spacing: 6) {
                    PageTitle(effectiveChannel.title)
                        .lineLimit(1)

                    if !statsLine.isEmpty {
                        Text(statsLine)
                            .font(Theme.fact)
                            .foregroundStyle(.white.opacity(0.85))
                            .pageLine()
                    }

                    if !descriptionText.isEmpty {
                        Text(descriptionText)
                            .font(Theme.message)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .frame(maxWidth: 1200, alignment: .leading)
                            .pageLine()
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 270, alignment: .bottomLeading)

            switch appState.filterShelf(pageState) {
            case .pending:
                // The header has no controls, so the placeholder holds focus until the videos come.
                PageSection(title: "Uploads") {
                    ShelfSkeleton()
                        .holdsPageFocus("channel_loading")
                        .accessibilityLabel("Loading videos")
                }
            case .loaded(let videos):
                // Focus on the last row loads the next page, as on Home.
                let nearEnd = Set(videos.suffix(4).map(\.id))
                PageSection(title: "Uploads") {
                    RowGroupedVideoGrid(
                        gridID: "chan_\(channel.id)",
                        videos: videos,
                        progressLookup: { appState.progressByVideoID[$0] },
                        onSelect: { appState.startPlayback(video: $0, queue: videos) },
                        onPlayImmediate: { appState.startPlayback(video: $0, queue: videos) },
                        onOpenDetails: { selectedVideo = $0 },
                        showsChannel: false,
                        onFocus: { video in
                            guard continuation != nil, nearEnd.contains(video.id) else { return }
                            Task { await loadMoreChannelVideos() }
                        }
                    )
                }
            case .empty(let reason):
                PageUnavailableView.empty(reason, retryIdentifier: "channel_retry") {
                    Task {
                        if continuation != nil { await loadMoreChannelVideos() }
                        else { await loadChannel() }
                    }
                }
            case .failed(let message, _):
                PageUnavailableView.failed(message, retryIdentifier: "channel_retry") {
                    Task { await loadChannel() }
                }
            }
        }
        .pageDestination(item: $selectedVideo) { video in
            VideoDetailView(appState: appState, video: video, queue: .videos(pageState.items))
        }
        .reportsPushedPage()
        .task {
            // Popping back keeps the uploads, including those loaded with Load More.
            if !appState.isChangingAccount, !pageState.hasResult { await loadChannel() }
        }
    }

    private func loadChannel() async {
        pageState = .pending
        continuation = nil
        guard let page = try? await appState.channelPage(for: effectiveChannel) else { return }
        loadedChannel = page.channel
        if let banner = page.bannerURL { bannerURL = banner }
        if !page.descriptionText.isEmpty { descriptionText = page.descriptionText }
        guard let videos = page.videos else {
            pageState = .failed(message: LoadFailure.message("this channel"), retryCount: 1)
            return
        }
        continuation = page.continuation
        pageState = videos.isEmpty ? .empty(reason: "No public videos found for this channel.") : .loaded(videos)
        appState.prefetchThumbnails(for: videos)
        if appState.filterVideos(videos).isEmpty { await loadMoreChannelVideos() }
    }

    /// A page that adds nothing shown (all repeats, or all hidden by Hide Shorts or Hide Live)
    /// leaves focus on the same last card, which asks no more, so the next page comes at once
    /// (up to three).
    private func loadMoreChannelVideos() async {
        guard !isLoadingMore, continuation != nil else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        for _ in 0..<3 {
            guard let token = continuation else { return }
            do {
                let page = try await appState.moreUploads(token, for: effectiveChannel)
                guard continuation == token else { return }
                continuation = page.continuation == token ? nil : page.continuation
                var existing = pageState.items
                let added = existing.appendUniqueVideos(page.videos)
                if !existing.isEmpty {
                    pageState = .loaded(existing)
                    appState.prefetchThumbnails(for: added)
                }
                if !appState.filterVideos(added).isEmpty { return }
            } catch {
                // Loaded videos stay; focus on the last row asks again.
                return
            }
        }
    }
}

/// A row of controls that gives each the width its name needs on one line, and starts another row
/// when the next control does not fit. While they all fit it lays them out as an HStack does. The
/// last control of a row is offered the rest of the row, which only one that can stretch takes.
private struct WrappingRow: Layout {
    let spacing: CGFloat

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(fitting width: CGFloat?, subviews: Subviews) -> [Row] {
        let limit = width ?? .infinity
        var rows: [Row] = []
        for (index, subview) in subviews.enumerated() {
            var size = subview.sizeThatFits(.unspecified)
            // A control wider than a whole row is the one case where its name takes more lines.
            if size.width > limit {
                size = subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
            }
            if let last = rows.indices.last, rows[last].width + spacing + size.width <= limit {
                rows[last].items.append((index, size))
                rows[last].width += spacing + size.width
                rows[last].height = max(rows[last].height, size.height)
            } else {
                rows.append(Row(items: [(index, size)], width: size.width, height: size.height))
            }
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(fitting: proposal.width, subviews: subviews)
        return CGSize(
            width: rows.map(\.width).max() ?? 0,
            height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(fitting: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for item in row.items {
                let isLast = item.index == row.items.last?.index
                let width = isLast ? max(item.size.width, bounds.maxX - x) : item.size.width
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + row.height / 2),
                    anchor: .leading,
                    proposal: ProposedViewSize(width: width, height: item.size.height)
                )
                x += item.size.width + spacing
            }
            y += row.height + spacing
        }
    }
}

// MARK: - Video Detail Screen (with Channel link, Chapters, and Up Next / Related shelf)

struct VideoDetailView: View {
    let appState: AppState
    let video: YouTubeVideo
    let queue: PlaybackQueue

    var body: some View {
        VideoDetailPage(appState: appState, video: video, queue: queue)
            .id(appState.detailKey(for: video.id))
    }
}

private struct VideoDetailPage: View {
    let appState: AppState
    let video: YouTubeVideo
    let queue: PlaybackQueue
    /// The header action with focus, by page item name.
    @FocusState private var focusedAction: String?
    @FocusState private var focusedChapter: VideoChapter.ID?
    /// The page opens on Play once. When a page pushed from it is popped, focus stays on the
    /// control that opened that page.
    @State private var didFocusPlay = false
    /// The action and the chapter focus last left, so Up and Down between the actions, the
    /// chapters and the related videos come back to where they left.
    @State private var lastAction = "detail_play"
    @State private var lastChapter: VideoChapter.ID?
    @State private var videoContext: VideoContext?
    @State private var relatedState: ShelfLoadState<YouTubeVideo> = .pending
    @State private var selectedRelatedVideo: YouTubeVideo?
    @State private var selectedChannel: YouTubeChannel?
    /// The channel button was pressed before the page's own load said which channel it is.
    @State private var channelWanted = false
    /// The channel could not be found; the button says so and tries again.
    @State private var channelLookupFailed = false
    @State private var rating: YouTubeTVRating = .none
    @State private var isUpdatingRating = false

    private var resolvedVideo: YouTubeVideo { videoContext?.video ?? video }

    private var progress: WatchProgressRecord? {
        guard let point = appState.progressByVideoID[video.id],
              ResumePoint.seconds(local: point, account: nil, duration: resolvedVideo.durationSeconds) > 0 else { return nil }
        return point
    }

    private var effectiveChapters: [VideoChapter] { resolvedVideo.chapters }

    /// The description, minus its chapter list when the chapters are buttons right under it.
    private var effectiveDescription: String {
        let text = resolvedVideo.descriptionText
        return effectiveChapters.isEmpty ? text : VideoCaption.descriptionWithoutChapterLines(text)
    }

    private var resolvedChannel: YouTubeChannel? { resolvedVideo.channel }

    private var playbackQueue: PlaybackQueue {
        let related = relatedState.items
        return related.isEmpty ? queue : .videos([resolvedVideo] + related)
    }

    var body: some View {
        PageScroll {
            // The video's own artwork, blurred, lights the top of the page and the glass over it.
            PageBackdrop(url: resolvedVideo.thumbnailURL ?? video.bannerURL, tintHex: video.accentHex)
        } content: {
            header

            if !effectiveChapters.isEmpty {
                PageSection(title: "Chapters") {
                    chapterRow
                }
            }

            let filteredRelated = appState.filterShelf(relatedState)
            VideoShelfRow(
                shelfID: "related_\(video.id)",
                title: "Up Next & Related",
                state: filteredRelated,
                progressLookup: { appState.progressByVideoID[$0] },
                onSelect: { appState.startPlayback(video: $0, queue: filteredRelated.items) },
                onPlayImmediate: { appState.startPlayback(video: $0, queue: filteredRelated.items) },
                onOpenDetails: { selectedRelatedVideo = $0 },
                onOpenChannel: { selectedChannel = $0 },
                onRetry: { Task { await loadVideoContext() } }
            )
        }
        .pageDestination(item: $selectedRelatedVideo) { nextVideo in
            VideoDetailView(appState: appState, video: nextVideo, queue: .videos(relatedState.items))
        }
        .pageDestination(item: $selectedChannel) { channel in
            ChannelDetailView(appState: appState, channel: channel)
        }
        .onAppear {
            guard !didFocusPlay else { return }
            didFocusPlay = true
            focusedAction = "detail_play"
        }
        .onChange(of: focusedAction) { _, action in
            if let action { lastAction = action }
            if action != "detail_channel" { channelWanted = false }
        }
        .onChange(of: focusedChapter) { _, chapter in
            if let chapter { lastChapter = chapter }
        }
        .reportsPushedPage()
        .task(id: video.id) { await appState.prepareAfterDwell(video) }
        .task {
            guard !appState.isChangingAccount else { return }
            // Popping back keeps the related videos, so Back lands on the one it left from. The
            // rating may have changed on a page pushed from this one.
            if relatedState.hasResult {
                rating = await appState.videoRating(id: video.id)
            } else {
                await loadVideoContext()
            }
        }
    }

    /// The page leads with the video's artwork from edge to edge; its title, facts and actions sit
    /// over the darkened lower left, and the next section peeks in under them.
    private var header: some View {
        let video = resolvedVideo
        return VStack(alignment: .leading, spacing: 16) {
            // The text keeps to a column that reads well over the artwork.
            VStack(alignment: .leading, spacing: 16) {
                Text(video.title)
                    .font(Theme.pageTitle)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .pageLine()

                let showsDuration = !video.isLive && video.durationSeconds > 0
                let facts = ([resolvedChannel?.title ?? video.channelTitle] + VideoCaption.details(for: video)
                    + (showsDuration ? [video.durationLabel] : []))
                    .filter { !$0.isEmpty }
                HStack(spacing: 14) {
                    Text(facts.joined(separator: " · "))
                    if video.isLive {
                        ArtworkBadge(text: "LIVE", background: Theme.youtubeRed)
                    }
                }
                .font(Theme.fact)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .pageLine()

                if !effectiveDescription.isEmpty {
                    Text(effectiveDescription)
                        .font(Theme.message)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(3)
                        .pageLine()
                }
            }
            .frame(maxWidth: 1100, alignment: .leading)

            // The actions may run past that column: five of them do not fit in it at any text
            // size, and their names were cut and broken to make them fit.
            actions
                .padding(.top, 12)
        }
        .frame(maxWidth: .infinity, minHeight: 500, alignment: .bottomLeading)
        .tvFocusSection()
        // Up from the chapters or the related videos returns to the action focus left from.
        .pageEntryFocus(lastAction)
    }

    private var actions: some View {
        GlassEffectContainer(spacing: Theme.controlGap / 2) {
            // With watch progress, a rating pair and large text the buttons need more than the
            // header's width. They then take a second row; an HStack squeezed their names instead.
            // A 560 pt channel label plus the pill's padding lifts 38 pt on each side.
            WrappingRow(spacing: TVStyle.shelfGap) {
                Button {
                    appState.startPlayback(video: resolvedVideo, queue: playbackQueue)
                } label: {
                    Label(progress != nil ? "Resume" : "Play", systemImage: "play.fill")
                }
                .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                .tvFocused($focusedAction, equals: "detail_play")
                .pageItem("detail_play")

                if progress != nil {
                    Button {
                        appState.startPlayback(video: resolvedVideo, queue: playbackQueue, explicitStartPosition: 0)
                    } label: {
                        Label("Start Over", systemImage: "arrow.counterclockwise")
                    }
                    .tvButtonStyle(TVPillButtonStyle())
                    .tvFocused($focusedAction, equals: "detail_start_over")
                    .pageItem("detail_start_over")
                }

                // The card's channel name shows at once; a signed-in feed may leave its ID to the
                // video's page, which the button waits for only when pressed before it arrives.
                if resolvedChannel != nil || !resolvedVideo.channelTitle.isEmpty {
                    let channelTitle = resolvedVideo.channelTitle.isEmpty ? "Channel" : resolvedVideo.channelTitle
                    Button {
                        if let channel = resolvedChannel {
                            selectedChannel = channel
                        } else if !relatedState.isPending {
                            openLookedUpChannel()
                        } else {
                            // The page's own load is on its way and names the channel.
                            channelWanted = true
                        }
                    } label: {
                        Label(channelLookupFailed ? "Try Again: \(channelTitle)" : channelTitle,
                              systemImage: channelLookupFailed ? "exclamationmark.circle" : "person.crop.circle")
                            .frame(maxWidth: 560)
                    }
                    .tvButtonStyle(TVPillButtonStyle())
                    .tvFocused($focusedAction, equals: "detail_channel")
                    .pageItem("detail_channel")
                }

                if appState.activeAccount != nil {
                    // The pair stays together. On a row of its own it takes focus from anything
                    // above it, however far to the right: Down from a long channel name passed
                    // it by for the chapters.
                    HStack(spacing: Theme.controlGap) {
                        Button {
                            toggleRating(.like)
                        } label: {
                            Label(
                                rating == .like ? "Liked" : "Like",
                                systemImage: rating == .like ? "hand.thumbsup.fill" : "hand.thumbsup"
                            )
                        }
                        .tvButtonStyle(TVPillButtonStyle(isPrimary: rating == .like))
                        .disabled(isUpdatingRating)
                        .tvFocused($focusedAction, equals: "detail_like")
                        .pageItem("detail_like")

                        Button {
                            toggleRating(.dislike)
                        } label: {
                            Label(
                                rating == .dislike ? "Disliked" : "Dislike",
                                systemImage: rating == .dislike ? "hand.thumbsdown.fill" : "hand.thumbsdown"
                            )
                        }
                        .tvButtonStyle(TVPillButtonStyle(isPrimary: rating == .dislike))
                        .disabled(isUpdatingRating)
                        .tvFocused($focusedAction, equals: "detail_dislike")
                        .pageItem("detail_dislike")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .tvFocusSection()
                }
            }
        }
    }

    private var chapterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: Theme.controlGap / 2) {
                LazyHStack(spacing: Theme.controlGap) {
                    ForEach(effectiveChapters) { chapter in
                        Button {
                            appState.startPlayback(
                                video: resolvedVideo,
                                queue: playbackQueue,
                                explicitStartPosition: chapter.startSeconds
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(YouTubeVideo.formatDuration(chapter.startSeconds))
                                    .font(Theme.badge)
                                    .foregroundStyle(.secondary)
                                Text(chapter.title)
                                    .font(Theme.cardSubtitle.weight(.medium))
                                    .lineLimit(1)
                            }
                        }
                        .modifier(ChapterButtonStyle())
                        .tvFocused($focusedChapter, equals: chapter.id)
                        .pageItem(Self.chapterID(chapter))
                    }
                }
            }
        }
        .pageRowScroll()
        .tvFocusSection()
        // The row is entered at its first chapter, not at whichever one is under Play, and after
        // that at the chapter focus last left it from.
        .systemDefaultFocus($focusedChapter, lastChapter ?? effectiveChapters.first?.id, priority: .userInitiated)
        .environment(\.pageEntry, (effectiveChapters.first { $0.id == lastChapter } ?? effectiveChapters.first).map(Self.chapterID))
    }

    private static func chapterID(_ chapter: VideoChapter) -> String {
        "detail_chapter_\(Int(chapter.startSeconds))"
    }

    private func loadVideoContext() async {
        relatedState = .pending
        let previous = rating
        guard let ctx = try? await appState.videoContext(for: resolvedVideo) else { return }
        videoContext = ctx
        if let current = ctx.rating, !isUpdatingRating, previous == rating { rating = current }
        if let videos = ctx.relatedVideos {
            relatedState = videos.isEmpty
                ? .empty(reason: "No related videos returned.")
                : .loaded(videos)
            appState.prefetchThumbnails(for: videos)
        } else {
            relatedState = .failed(message: LoadFailure.message("related videos"), retryCount: 1)
        }
        if channelWanted {
            channelWanted = false
            if let channel = resolvedChannel { selectedChannel = channel } else { openLookedUpChannel() }
        }
    }

    private func openLookedUpChannel() {
        Task {
            let channel = await appState.channel(for: video)
            guard focusedAction == "detail_channel" else { return }
            channelLookupFailed = channel == nil
            if let channel { selectedChannel = channel }
        }
    }

    private func toggleRating(_ target: YouTubeTVRating) {
        guard appState.activeAccount != nil, !isUpdatingRating else { return }
        let previous = rating
        let next: YouTubeTVRating = (rating == target) ? .none : target
        rating = next
        isUpdatingRating = true
        Task {
            defer { isUpdatingRating = false }
            do {
                try await appState.rateVideo(id: video.id, rating: next)
            } catch {
                rating = previous
            }
        }
    }
}

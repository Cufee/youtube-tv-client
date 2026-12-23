import SwiftUI
import TVUIKit
import YouTubeTVKit

/// Renders the configured Home destination inside the Home tab's NavigationStack so changing
/// Home destination in Settings never tears down the enclosing TabView.
struct HomeRootView: View {
    @Bindable var appState: AppState

    var body: some View {
        switch appState.homeDestination {
        case .defaultHome:
            HomeView(appState: appState, isHomeTab: true)
        case .library:
            LibraryView(appState: appState)
        case .playlist(let id, let title):
            CustomPlaylistHomeView(appState: appState, playlistID: id, title: title)
        }
    }
}

/// YouTube-first Home feed: a topic and Shorts/Live filter bar, then shelves and a 4-column video
/// grid (Select plays; holding Select offers Details or the channel).
struct HomeView: View {
    private struct DetailSelection: Hashable {
        let video: YouTubeVideo
        let queue: PlaybackQueue
    }

    @Bindable var appState: AppState
    var isHomeTab = false
    @State private var details: DetailSelection?
    @State private var selectedChannel: YouTubeChannel?
    @FocusState private var allChipFocused: Bool
    @State private var didClaimInitialFocus = false
    @Environment(\.railHasFocus) private var railHasFocus
    @Environment(\.pageFocus) private var pageFocus
    @Environment(\.pageFocusModel) private var focusModel
    /// True from Try Again on the feed until the topics it reloads have loaded or failed again.
    @State private var isRetryingFeed = false
    /// True when that reload ended with focus still on its button: the feed's first video takes it.
    @State private var feedTakesFocus = false
    /// True from Try Again on a Home with nothing to show until everything has loaded or failed again.
    @State private var isRetryingEmptyHome = false
    /// True when Home came to have nothing to show before focus had settled in the page: the
    /// claim of focus the first topic then makes goes on to Try Again.
    @State private var emptyHomeTakesFocus = false
    /// True for the update in which Try Again is bound to the page's focus, before it takes it.
    @State private var emptyRetryTakesFocus = false
    @State private var isRetryingRecommendationPage = false
    @State private var nextRecommendationFocus: String?
    /// Feed videos chosen while Home has shown. Watching one puts it on Continue Watching, and its
    /// card stays in the feed anyway, so focus returns to it from the player.
    @State private var chosenFromFeed: Set<String> = []
    /// The feed card the playing video was started from (its page item name).
    @State private var playedFeedCard: (id: String, offset: CGFloat)?
    /// The feed card that takes focus once the player has closed.
    @State private var focusAfterPlayer: String?
    /// The feed card the player just closed over, and when, for as long as Continue Watching may
    /// still appear above the feed because of it.
    @State private var closedOverFeedCard: (id: String, offset: CGFloat, at: Date)?
    /// Where the page's rows are, and how far down the page the focused one shows.
    @State private var pageRows = PageRowModel()

    private var isAnyBrowsePending: Bool {
        appState.visibleHomeCategories.contains { appState.browseShelves[$0]?.isPending ?? false }
    }

    private var failedBrowseCategories: [YouTubeBrowseCategory] {
        appState.visibleHomeCategories.filter {
            if case .failed = appState.browseShelves[$0] { true } else { false }
        }
    }

    /// The Subscriptions shelf as Home shows it: nothing when signed out.
    private var subscriptionsOnHome: ShelfLoadState<YouTubeVideo> {
        appState.activeAccount == nil ? .empty(reason: "") : appState.filterShelf(appState.subscriptionsShelf)
    }

    /// Videos on the fallback shelves above the feed. One already there is not repeated below.
    private var shelvedVideoIDs: Set<String> {
        Set(appState.continueWatchingVideos.map(\.id) + subscriptionsOnHome.items.map(\.id))
    }

    private var feedVideos: [YouTubeVideo] {
        let shelved = shelvedVideoIDs
        return appState.homeFeedVideos.filter { !shelved.contains($0.id) || chosenFromFeed.contains($0.id) }
    }

    /// Reloads the topics that failed. Its button stays where it is, saying so, until they have
    /// loaded or failed again, and then hands focus to the first video they brought.
    private func retryFeed(_ failed: [YouTubeBrowseCategory]) {
        guard !isRetryingFeed else { return }
        isRetryingFeed = true
        Task {
            let reloads = failed.map { category in Task { await appState.retryBrowseCategory(category) } }
            for reload in reloads { await reload.value }
            feedTakesFocus = !feedVideos.isEmpty && focusModel?.focused == Self.feedRetryID
            if feedTakesFocus {
                focusModel?.request(RowGroupedVideoGrid.itemID(gridID: Self.feedGridID, videoID: feedVideos[0].id))
            }
            isRetryingFeed = false
        }
    }

    /// Reloads everything for a Home that has nothing to show. Its button stays where it is,
    /// saying so, until that has loaded or failed again, and then hands focus to the first video.
    private func retryEmptyHome() {
        guard !isRetryingEmptyHome else { return }
        isRetryingEmptyHome = true
        Task {
            await appState.refreshAllShelves()
            feedTakesFocus = !feedVideos.isEmpty && focusModel?.focused == Self.emptyRetryID
            if feedTakesFocus {
                focusModel?.request(RowGroupedVideoGrid.itemID(gridID: Self.feedGridID, videoID: feedVideos[0].id))
            }
            isRetryingEmptyHome = false
        }
    }

    private static let emptyRetryID = "home_offline_retry"

    /// Gives focus to Try Again: the button is bound to the page's focus now and focused in the
    /// next update, as a card is after the player closes.
    private func focusEmptyRetry() {
        focusModel?.request(Self.emptyRetryID)
        emptyRetryTakesFocus = true
    }
    private static let feedGridID = "home_feed"
    private static let feedSectionID = "home_feed_section"
    private static let feedRetryID = "retry_home_feed"
    private static let recommendationsGridID = "home_recommendations"
    private static let recommendationsPageRetryID = "retry_recommendations_page"

    private var showsRecommendationAction: Bool {
        appState.recommendationPagingStopped || (isRetryingRecommendationPage && appState.isLoadingMoreRecommendations)
    }

    private func preserveRecommendationFocus(from old: [String], to new: [String], showTopics: Bool, showsContinueWatching: Bool) {
        guard let focusModel, let id = focusModel.focused ?? focusModel.returnFocus, !new.contains(id) else { return }
        let target: String
        if id == Self.recommendationsPageRetryID {
            let seen = Set(old)
            target = new.first(where: { !seen.contains($0) }) ?? new[new.count - 1]
        } else if let index = old.firstIndex(of: id) {
            target = new[min(index, new.count - 1)]
        } else {
            // A retry may finish while the viewer is browsing any of the fallback shelves.
            guard old.first != new.first, details == nil, selectedChannel == nil else { return }
            let stays = id.hasPrefix("card_continue_watching_") ? showsContinueWatching : showTopics
            guard !stays else { return }
            target = new[0]
        }
        if focusModel.focused == id && !railHasFocus {
            focusModel.request(target)
            nextRecommendationFocus = target
        } else {
            focusModel.returnInstead(of: id, to: target)
        }
    }

    var body: some View {
        let videos = appState.recommendedVideos
        let emptyGrid = videos.isEmpty && !appState.homeRecommendations.isPending
        let showTopics = emptyGrid && (!appState.hasMoreRecommendations || appState.hasRecommendationPageFailure || showsRecommendationAction)
        let showsContinueWatching = (emptyGrid && appState.selectedHomeCategory == nil) || (isHomeTab && !showTopics)
        let cards = videos.map { RowGroupedVideoGrid.itemID(gridID: Self.recommendationsGridID, videoID: $0.id) }
        let fallback = showTopics ? "home_chip_all" : "home_recommendations_loading"
        let controls = (cards.isEmpty ? [fallback] : cards) + (showsRecommendationAction ? [Self.recommendationsPageRetryID] : [])
        PageScroll(rowModel: pageRows) {
            // The topics are the page's first row and scroll away with it, as a tvOS top bar
            // does: focus on them brings the page back to its start.
            if showTopics {
                HomeTopTopicAndFilterBar(
                    categories: appState.visibleHomeCategories,
                    selectedCategory: appState.selectedHomeCategory,
                    hideShorts: appState.hideShorts,
                    hideLive: appState.hideLiveContent,
                    allChipFocused: $allChipFocused,
                    onSelectCategory: { appState.selectHomeCategory($0) },
                    onToggleHideShorts: { appState.setHideShorts(!appState.hideShorts) },
                    onToggleHideLive: { appState.setHideLiveContent(!appState.hideLiveContent) }
                )
                if showsRecommendationAction {
                    PageSection(title: "Recommended") { recommendationAction }
                } else if case .failed = appState.homeRecommendations, appState.activeAccount != nil, appState.selectedHomeCategory == nil {
                    PageSection(title: "Recommended") {
                        SectionMessage(
                            text: LoadFailure.message("your recommendations"),
                            actionIdentifier: "retry_recommendations"
                        ) {
                            Task { await appState.retryHomeRecommendations() }
                        }
                    }
                }
            }
            if showsContinueWatching { continueWatchingShelf(appState.continueWatchingVideos) }
            if showTopics {
                if let selectedCategory = appState.selectedHomeCategory {
                    selectedCategoryFeed(selectedCategory)
                } else {
                    allHomeFeed
                }
            } else if videos.isEmpty {
                PageSection(title: "Recommended") {
                    ShelfSkeleton()
                        .holdsPageFocus("home_recommendations_loading")
                        .accessibilityLabel("Loading recommendations")
                }
            } else {
                recommendationFeed(videos)
            }
        }
        .navigationDestination(item: $details) { selection in
            VideoDetailView(appState: appState, video: selection.video, queue: selection.queue)
        }
        .navigationDestination(item: $selectedChannel) { channel in
            ChannelDetailView(appState: appState, channel: channel)
        }
        .onAppear {
            // At launch focus starts on the first topic. A page shown by selecting its tab leaves
            // focus on the rail, like every other tab's.
            if !didClaimInitialFocus {
                didClaimInitialFocus = true
                if !railHasFocus { allChipFocused = true }
            }
        }
        // Back from the player returns to the feed card the video was played from. The system
        // restores focus there itself, except when Continue Watching first appeared above the feed
        // while the video played; then it picked the feed's first card.
        .modifier(PlayerClosed(appState: appState) {
            guard let (id, offset) = playedFeedCard else { return }
            playedFeedCard = nil
            closedOverFeedCard = (id, offset, Date())
            // Bound now, focused in the next update (see the feed grid's onChange), while the
            // player is still going away.
            focusModel?.request(id)
            focusAfterPlayer = id
        })
        .onChange(of: controls) { old, new in
            preserveRecommendationFocus(from: old, to: new, showTopics: showTopics, showsContinueWatching: showsContinueWatching)
        }
        .onChange(of: nextRecommendationFocus) { _, id in
            guard let id else { return }
            nextRecommendationFocus = nil
            pageFocus?.wrappedValue = id
        }
        .onChange(of: showTopics) { _, showing in
            // An empty response reveals the fallback after Home appeared. Its topic bar must make
            // the same initial focus claim it would have made if it had been visible at launch.
            guard showing, !railHasFocus else { return }
            if showsContinueWatching, focusModel?.focused?.hasPrefix("card_continue_watching_") == true { return }
            allChipFocused = true
        }
    }

    @ViewBuilder
    private func continueWatchingShelf(_ continueWatching: [YouTubeVideo]) -> some View {
        if !continueWatching.isEmpty {
            VideoShelfRow(
                shelfID: "continue_watching",
                title: "Continue Watching",
                state: .loaded(continueWatching),
                progressLookup: { appState.progressByVideoID[$0] },
                onSelect: { appState.startPlayback(video: $0, queue: continueWatching) },
                onPlayImmediate: { appState.startPlayback(video: $0, queue: continueWatching) },
                onOpenDetails: { details = DetailSelection(video: $0, queue: .videos(continueWatching)) },
                onOpenChannel: { selectedChannel = $0 },
                onRetry: { Task { await appState.refreshContinueWatchingOnly() } }
            )
        }
    }

    @ViewBuilder
    private var allHomeFeed: some View {
        let subs = subscriptionsOnHome
        let showsSubscriptions = !subs.items.isEmpty || (appState.activeAccount != nil && subs.isPending)
        if showsSubscriptions {
            VideoShelfRow(
                shelfID: "subscriptions",
                title: "Latest from Subscriptions",
                state: subs,
                progressLookup: { appState.progressByVideoID[$0] },
                onSelect: { appState.startPlayback(video: $0, queue: subs.items) },
                onPlayImmediate: { appState.startPlayback(video: $0, queue: subs.items) },
                onOpenDetails: { details = DetailSelection(video: $0, queue: .videos(subs.items)) },
                onOpenChannel: { selectedChannel = $0 },
                onRetry: { Task { await appState.refreshAllShelves() } }
            )
        }

        let shelved = shelvedVideoIDs
        let allFeed = appState.homeFeedVideos
        let feed = feedVideos
        let failed = failedBrowseCategories
        if !shelved.isEmpty, isRetryingFeed || (feed.isEmpty && !failed.isEmpty && !isAnyBrowsePending) {
            // The feed keeps its place under the shelves and offers to load what failed. While
            // that loads the button stays put, so focus stays in the feed.
            PageSection(title: "Popular Right Now") {
                SectionMessage(
                    text: isRetryingFeed ? "" : LoadFailure.message("popular videos"),
                    actionTitle: isRetryingFeed ? "Loading…" : "Try Again",
                    actionIdentifier: Self.feedRetryID
                ) {
                    retryFeed(failed)
                }
            }
        } else if isRetryingEmptyHome || (feed.isEmpty && allFeed.isEmpty && !isAnyBrowsePending) {
            // Nothing came, or the filters hide all of it. While Try Again reloads, the panel
            // stays, so focus stays in the page.
            let hasActiveFilters = appState.hideShorts || appState.hideLiveContent
            BrowseEmptyOrOfflineState(
                hasActiveFilters: hasActiveFilters,
                retryIdentifier: Self.emptyRetryID,
                isRetrying: isRetryingEmptyHome,
                onClearFilters: {
                    appState.setHideShorts(false)
                    appState.setHideLiveContent(false)
                },
                onRetry: retryEmptyHome
            )
            // A Home that could not load opens on Try Again, not on the topics above it, which
            // lead nowhere: focus that is on the first topic, as at launch, or on the loading
            // cards this replaces, goes to the button. Focus the viewer moved elsewhere stays.
            .onAppear {
                guard !hasActiveFilters, !railHasFocus, !isRetryingEmptyHome else { return }
                switch focusModel?.focused {
                case "home_chip_all", "home_feed_loading": focusEmptyRetry()
                case nil: emptyHomeTakesFocus = true
                default: break
                }
            }
            .onDisappear { emptyHomeTakesFocus = false }
            .onChange(of: allChipFocused) { _, isFocused in
                guard isFocused, emptyHomeTakesFocus else { return }
                emptyHomeTakesFocus = false
                focusEmptyRetry()
            }
            .onChange(of: emptyRetryTakesFocus) { _, takesFocus in
                // In the update after the one that bound the button.
                guard takesFocus else { return }
                emptyRetryTakesFocus = false
                pageFocus?.wrappedValue = Self.emptyRetryID
            }
        } else if !feed.isEmpty {
            // Whatever loaded is shown, even when some topics failed.
            let grid = RowGroupedVideoGrid(
                gridID: Self.feedGridID,
                videos: feed,
                progressLookup: { appState.progressByVideoID[$0] },
                onSelect: {
                    chosenFromFeed.insert($0.id)
                    playedFeedCard = (RowGroupedVideoGrid.itemID(gridID: Self.feedGridID, videoID: $0.id), pageRows.focusedRowOffset)
                    appState.startPlayback(video: $0, queue: feed)
                },
                onPlayImmediate: {
                    chosenFromFeed.insert($0.id)
                    playedFeedCard = (RowGroupedVideoGrid.itemID(gridID: Self.feedGridID, videoID: $0.id), pageRows.focusedRowOffset)
                    appState.startPlayback(video: $0, queue: feed)
                },
                onOpenDetails: {
                    chosenFromFeed.insert($0.id)
                    details = DetailSelection(video: $0, queue: .videos(feed))
                },
                onOpenChannel: { selectedChannel = $0 }
            )
            .onChange(of: focusAfterPlayer) { _, id in
                guard let id else { return }
                focusAfterPlayer = nil
                pageFocus?.wrappedValue = id
            }
            .onAppear {
                // A card to focus after the player, left from a close while the feed was not
                // showing, would otherwise stop the next close from the same card focusing it.
                focusAfterPlayer = nil
                if feedTakesFocus {
                    feedTakesFocus = false
                    pageFocus?.wrappedValue = RowGroupedVideoGrid.itemID(gridID: Self.feedGridID, videoID: feed[0].id)
                }
            }
            // Under the chips alone the feed needs no name; under a shelf it does. Only the name
            // comes and goes: the grid keeps its identity, so its cards keep focus when the first
            // video watched puts Continue Watching above it.
            ScrollViewReader { scroller in
                PageSection(title: shelved.isEmpty ? nil : "Popular Right Now") { grid }
                    .id(Self.feedSectionID)
                    // The first video watched long enough puts Continue Watching above the feed, about
                    // 0.1 s after the player closes. The shelf pushes the feed down, and a card in a low row
                    // then leaves the screen, where focus cannot reach it: put its row back where it
                    // was on the page, and focus it.
                    .onChange(of: appState.continueWatchingVideos.isEmpty) { _, isEmpty in
                        guard let card = closedOverFeedCard else { return }
                        closedOverFeedCard = nil
                        guard !isEmpty, Date().timeIntervalSince(card.at) < 1,
                              let index = feedVideos.firstIndex(where: {
                                  RowGroupedVideoGrid.itemID(gridID: Self.feedGridID, videoID: $0.id) == card.id
                              }) else { return }
                        // The feed grid uses the default column count, as rowID does. Its first row
                        // comes with the name the feed now has, which takes the row's place. Either
                        // rests as far below the top of the page as the card was: the first row is
                        // under the topics when the page has not scrolled.
                        pageRows.restNextScroll(below: card.offset)
                        if index < RowGroupedVideoGrid.defaultColumns {
                            scroller.scrollTo(Self.feedSectionID, anchor: .top)
                        } else {
                            scroller.scrollTo(RowGroupedVideoGrid.rowID(gridID: Self.feedGridID, videos: feedVideos, videoIndex: index), anchor: .top)
                        }
                        // A card that kept focus keeps it once its row is back; moving its focus binding
                        // while it has focus would send focus to the rail.
                        guard focusModel?.focused != card.id else { return }
                        focusModel?.request(card.id)
                        focusAfterPlayer = card.id
                    }
            }
        } else if isAnyBrowsePending {
            // A loading feed holds focus like its cards will, here and on every page: the rail
            // closes onto it, and the first card takes focus from it.
            if shelved.isEmpty {
                ShelfSkeleton(bottomInset: Theme.rowGap - Theme.sectionGap)
                    .holdsPageFocus("home_feed_loading")
                    .accessibilityLabel("Loading videos")
                ShelfSkeleton()
            } else {
                PageSection(title: "Popular Right Now") {
                    ShelfSkeleton()
                        .holdsPageFocus("home_feed_loading")
                        .accessibilityLabel("Loading popular videos")
                }
            }
        } else {
            // Every popular video is already on a shelf above.
            EmptyView()
        }
    }

    private var recommendationAction: some View {
        let loading = appState.isLoadingMoreRecommendations
        let failed = appState.recommendationPageStop == .failed
        return SectionMessage(
            text: !loading && failed ? LoadFailure.message("more recommendations") : "",
            actionTitle: loading ? "Loading…" : (failed ? "Try Again" : "Load More"),
            actionIdentifier: Self.recommendationsPageRetryID
        ) {
            guard !isRetryingRecommendationPage else { return }
            isRetryingRecommendationPage = true
            Task {
                await appState.loadMoreRecommendations(viewerRetry: true)
                isRetryingRecommendationPage = false
            }
        }
    }

    @ViewBuilder
    private func recommendationFeed(_ videos: [YouTubeVideo]) -> some View {
        let nearEnd = Set(videos.suffix(4).map(\.id))
        PageSection(title: "Recommended") {
            RowGroupedVideoGrid(
                gridID: Self.recommendationsGridID,
                videos: videos,
                progressLookup: { appState.progressByVideoID[$0] },
                onSelect: { appState.startPlayback(video: $0, queue: .recommended(videos)) },
                onPlayImmediate: { appState.startPlayback(video: $0, queue: .recommended(videos)) },
                onOpenDetails: { details = DetailSelection(video: $0, queue: .recommended(videos)) },
                onOpenChannel: { selectedChannel = $0 },
                onFocus: { video in
                    guard appState.hasMoreRecommendations, nearEnd.contains(video.id) else { return }
                    Task { await appState.loadMoreRecommendations() }
                }
            )
            if showsRecommendationAction { recommendationAction }
        }
    }

    @ViewBuilder
    private func selectedCategoryFeed(_ category: YouTubeBrowseCategory) -> some View {
        let rawState = appState.browseShelves[category] ?? .pending
        let state = appState.filterShelf(rawState)

        switch state {
        case .pending:
            ShelfSkeleton(bottomInset: Theme.rowGap - Theme.sectionGap)
                .holdsPageFocus("home_topic_loading")
                .accessibilityLabel("Loading \(category.chipTitle)")
            ShelfSkeleton()
        case .loaded(let videos):
            RowGroupedVideoGrid(
                gridID: "cat_\(category.rawValue)",
                videos: videos,
                progressLookup: { appState.progressByVideoID[$0] },
                onSelect: { appState.startPlayback(video: $0, queue: videos) },
                onPlayImmediate: { appState.startPlayback(video: $0, queue: videos) },
                onOpenDetails: { details = DetailSelection(video: $0, queue: .videos(videos)) },
                onOpenChannel: { selectedChannel = $0 }
            )
        case .empty(let reason):
            PageUnavailableView.empty(reason)
        case .failed:
            PageUnavailableView.failed(
                LoadFailure.message("\(category.chipTitle) videos"),
                retryIdentifier: "retry_cat_\(category.rawValue)"
            ) {
                Task { await appState.retryBrowseCategory(category) }
            }
        }
    }
}

private struct HomeTopTopicAndFilterBar: View {
    let categories: [YouTubeBrowseCategory]
    let selectedCategory: YouTubeBrowseCategory?
    let hideShorts: Bool
    let hideLive: Bool
    var allChipFocused: FocusState<Bool>.Binding
    let onSelectCategory: (YouTubeBrowseCategory?) -> Void
    let onToggleHideShorts: () -> Void
    let onToggleHideLive: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: Theme.controlGap / 2) {
                HStack(spacing: Theme.controlGap) {
                    topicChip("All", category: nil)
                        .remoteFocused(allChipFocused)
                        .pageItem("home_chip_all")

                    ForEach(categories) { category in
                        topicChip(category.chipTitle, category: category)
                            .pageItem("home_chip_\(category.rawValue)")
                    }

                    filterChip("Hide Shorts", active: "Shorts Hidden", isOn: hideShorts, action: onToggleHideShorts)
                        .pageItem("home_toggle_hide_shorts")

                    filterChip("Hide Live", active: "Live Hidden", isOn: hideLive, action: onToggleHideLive)
                        .pageItem("home_toggle_hide_live")
                }
            }
        }
        .pageRowScroll()
        .focusSection()
        // Up from the videos lands on the topic being shown, not on the chip above the card.
        .pageEntryFocus("home_chip_\(selectedCategory?.rawValue ?? "all")")
    }

    private func topicChip(_ title: String, category: YouTubeBrowseCategory?) -> some View {
        let isSelected = selectedCategory == category
        return Button(title) {
            onSelectCategory(category)
        }
        .tvButtonStyle(TVPillButtonStyle(isPrimary: isSelected))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// A filter that is on says so in the past tense, like "Liked", with the glyph Settings shows
    /// for it; it is a setting, not an alarm, so it is never red.
    private func filterChip(_ title: String, active: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label {
                Text(isOn ? active : title)
            } icon: {
                SettingGlyph(on: "eye.slash.fill", off: "eye", isOn: isOn)
            }
        }
        .tvButtonStyle(TVPillButtonStyle(isPrimary: isOn))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// What a page of public videos shows when it has none: the filters hide them all, or they could
/// not be loaded. Home and signed-out Subscriptions.
struct BrowseEmptyOrOfflineState: View {
    let hasActiveFilters: Bool
    var retryIdentifier = "home_offline_retry"
    /// Named, so Back on the rail returns to the button when the rail was opened from it.
    var clearFiltersIdentifier = "home_clear_filters"
    /// True while Try Again's reload runs: the button stays, saying so, and keeps focus.
    var isRetrying = false
    let onClearFilters: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 36) {
            TVStateMessage(
                symbol: hasActiveFilters ? "eye.slash" : "wifi.exclamationmark",
                title: hasActiveFilters ? "All Videos Hidden by Filters" : "Unable to Load YouTube",
                message: hasActiveFilters
                    ? "Turn off Hide Shorts or Hide Live to show filtered items."
                    : "Check your network connection and try again."
            )
            if hasActiveFilters {
                Button("Clear Filters", action: onClearFilters)
                    .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                    .pageItem(clearFiltersIdentifier)
            }
            Button(isRetrying ? "Loading…" : "Try Again", action: onRetry)
                .tvButtonStyle(TVPillButtonStyle(isPrimary: !hasActiveFilters))
                .pageItem(retryIdentifier)
        }
        .frame(maxWidth: .infinity)
        .focusSection()
    }
}

struct PlaylistShelfRow: View {
    let title: String
    let playlists: [YouTubePlaylist]
    @Bindable var appState: AppState

    var body: some View {
        PageShelf(title: title) {
            ForEach(playlists) { playlist in
                NavigationLink {
                    PlaylistDetailView(appState: appState, playlist: playlist)
                } label: {
                    PlaylistCardLabel(playlist: playlist)
                }
                .tvButtonStyle(.borderless)
                .pageItem("playlist_\(playlist.id)")
            }
        }
    }
}

struct CustomPlaylistHomeView: View {
    @Bindable var appState: AppState
    let playlistID: String
    let title: String
    @State private var selectedVideoForDetails: YouTubeVideo?
    @State private var selectedChannel: YouTubeChannel?

    var body: some View {
        // The rail's pill carries the playlist's name.
        PageScroll {
            switch appState.filterShelf(appState.customHomePlaylistShelf) {
            case .pending:
                // Holds focus while the playlist loads, so launch does not leave it on the rail.
                ShelfSkeleton()
                    .holdsPageFocus("home_playlist_loading")
                    .accessibilityLabel("Loading playlist")
            case .loaded(let videos):
                RowGroupedVideoGrid(
                    gridID: "home_pl_\(playlistID)",
                    videos: videos,
                    progressLookup: { appState.progressByVideoID[$0] },
                    onSelect: { appState.startPlayback(video: $0, queue: videos) },
                    onPlayImmediate: { appState.startPlayback(video: $0, queue: videos) },
                    onOpenDetails: { selectedVideoForDetails = $0 },
                    onOpenChannel: { selectedChannel = $0 }
                )
            case .empty(let reason):
                PageUnavailableView.empty(reason) {
                    Task { await appState.loadCustomHomePlaylist(id: playlistID) }
                }
            case .failed:
                PageUnavailableView.failed(LoadFailure.message("this playlist")) {
                    Task { await appState.loadCustomHomePlaylist(id: playlistID) }
                }
            }
        }
        .navigationDestination(item: $selectedVideoForDetails) { video in
            VideoDetailView(appState: appState, video: video, queue: .videos(appState.filterVideos(appState.customHomePlaylistShelf.items)))
        }
        .navigationDestination(item: $selectedChannel) { channel in
            ChannelDetailView(appState: appState, channel: channel)
        }
        .task(id: playlistID) {
            if appState.customHomePlaylistShelf.items.isEmpty {
                await appState.loadCustomHomePlaylist(id: playlistID)
            }
        }
    }
}

/// Runs `action` when the player closes. The page itself does not read the playing video, so
/// starting playback does not update it under the player.
private struct PlayerClosed: ViewModifier {
    let appState: AppState
    let action: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: appState.activeVideo == nil) { _, closed in
            if closed { action() }
        }
    }
}

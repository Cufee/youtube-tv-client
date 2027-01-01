import Foundation
import AVFoundation
import SwiftUI
import Synchronization
import class TVPlayerKit.HeadphonePlayback
import class TVPlayerKit.PlayerUIModel
import YouTubeTVKit
#if os(tvOS)
import AVKit
#endif

enum HDRPreference: String, CaseIterable {
    case automatic = "Auto", on = "On", off = "Off"

    init(saved: Bool?) {
        self = saved.map { $0 ? .on : .off } ?? .automatic
    }

    func allowsHDR(output: DisplayOutput) -> Bool {
        switch self {
        case .automatic: output.hdr
        case .on: true
        case .off: false
        }
    }
}

/// tvOS reports matching in aggregate, not the individual Match Dynamic Range switch.
/// Only the idle screen's current headroom is evidence of an active HDR output.
struct DisplayOutput: Codable, Sendable {
    var headroom: Double?
    var matchingEnabled: Bool?
    var switching: Bool?

    var hdr: Bool { switching == false && (headroom ?? 0) > 1 }

    @MainActor static func current() -> Self {
        #if os(tvOS)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
              let window = scene.keyWindow, window.responds(to: NSSelectorFromString("avDisplayManager")) else { return Self() }
        let manager = window.avDisplayManager
        guard manager.preferredDisplayCriteria == nil else { return Self() }
        return Self(headroom: Double(scene.screen.currentEDRHeadroom), matchingEnabled: manager.isDisplayCriteriaMatchingEnabled,
                    switching: manager.isDisplayModeSwitchInProgress)
        #else
        return Self()
        #endif
    }
}

extension ProcessInfo {
    static let isTestRun = processInfo.arguments.contains("--fixture-url") || processInfo.environment["XCTestConfigurationFilePath"] != nil

    static func fixtureURL(in args: [String]) -> URL? {
        guard let index = args.firstIndex(of: "--fixture-url"), args.indices.contains(index + 1),
              let url = URL(string: args[index + 1]), url.scheme == "http",
              ["127.0.0.1", "localhost", "[::1]"].contains(url.host),
              url.user == nil, url.password == nil else { return nil }
        return url
    }
}

enum StillWatchingLimit: Int, CaseIterable {
    case two = 2, three = 3, five = 5, never = 0

    var title: String { self == .never ? "Never" : "\(rawValue) videos" }
}

extension UserDefaults {
    /// Where the app keeps its settings. Everything the app saves in defaults goes through here.
    ///
    /// A launch against the fixture server (`--fixture-url`) gets a store of its own, so a test
    /// run never reads or changes the viewer's settings. On a Mac those are the real user's:
    /// redirecting the home folder does not redirect defaults.
    ///
    /// `UserDefaults` is thread-safe, which the compiler cannot see.
    public nonisolated(unsafe) static let app: UserDefaults = {
        let name = fixtureSuiteName(isTestRun: ProcessInfo.isTestRun, bundleID: Bundle.main.bundleIdentifier)
        return name.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }()

    /// The fixture store's name, for a launch that uses one.
    static func fixtureSuiteName(isTestRun: Bool, bundleID: String?) -> String? {
        guard isTestRun, let bundleID else { return nil }
        return bundleID + ".fixture"
    }
}

/// Isolated catalog state for Search so typing doesn't invalidate Home or Library views.
@MainActor
@Observable
public final class SearchCatalog {
    public var query: String = ""
    public var results: ShelfLoadState<YouTubeVideo> = .empty(reason: "Search YouTube videos or channels.")
    public var channels: [YouTubeChannel] = []
    public var continuationToken: String?
    public var isLoadingMore: Bool = false
    /// What the system's keyboard offers under the field for the query so far.
    public var suggestions: [String] = []
    private var searchTask: Task<Void, Never>?
    @ObservationIgnored var receivedVideos: (([YouTubeVideo]) -> Void)?
    /// Bumped by each search, so a next page asked for under an earlier query is dropped.
    private var generation = 0
    private var suggestionTask: Task<Void, Never>?
    /// The query `suggestions` are for, or are being asked for.
    private var suggestedQuery = ""

    /// Asks for suggestions once the query has stood for a moment. The ones for the query before
    /// go at once: while a slow answer was awaited they stayed, and could be chosen, under
    /// results that were already for the new query. An answer for a query that has since changed
    /// is dropped.
    public func suggest(using browseClient: PublicYouTubeBrowseClient) {
        suggestionTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q != suggestedQuery {
            suggestedQuery = q
            suggestions = []
        }
        guard !q.isEmpty else { return }
        suggestionTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let found = await browseClient.searchSuggestions(for: q)
            guard !Task.isCancelled, query.trimmingCharacters(in: .whitespacesAndNewlines) == q else { return }
            suggestions = found
        }
    }

    public func search(using browseClient: PublicYouTubeBrowseClient,
                       visible: @escaping ([YouTubeVideo]) -> [YouTubeVideo] = { $0 }) {
        searchTask?.cancel()
        generation += 1
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            channels = []
            continuationToken = nil
            isLoadingMore = false
            results = .empty(reason: "Search YouTube videos or channels.")
            return
        }
        continuationToken = nil
        isLoadingMore = false
        results = .pending
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            do {
                let res = try await browseClient.search(query: q)
                guard !Task.isCancelled else { return }
                receivedVideos?(res.videos)
                channels = res.channels
                continuationToken = res.continuationToken
                if res.videos.isEmpty && res.channels.isEmpty {
                    results = .empty(reason: "No videos or channels matched “\(q)”.")
                } else if res.videos.isEmpty {
                    results = .empty(reason: "No videos matched “\(q)”.")
                } else {
                    results = .loaded(res.videos)
                }
                if res.continuationToken != nil, visible(res.videos).isEmpty {
                    await loadMore(using: browseClient, visible: visible)
                }
            } catch {
                guard !Task.isCancelled else { return }
                channels = []
                continuationToken = nil
                results = .failed(message: error.localizedDescription, retryCount: 1)
            }
        }
    }

    /// Adds the next page of results. The page is dropped when another search started while it
    /// was on its way: it belonged to the earlier query. A page that adds nothing `visible` lets
    /// focus rest on the same last card, which asks no more, so the next one is fetched at once
    /// (up to three).
    public func loadMore(
        using browseClient: PublicYouTubeBrowseClient,
        visible: ([YouTubeVideo]) -> [YouTubeVideo] = { $0 }
    ) async {
        guard !isLoadingMore, continuationToken != nil else { return }
        let started = generation
        isLoadingMore = true
        defer { if generation == started { isLoadingMore = false } }
        for _ in 0..<3 {
            guard let token = continuationToken else { return }
            do {
                let page = try await browseClient.fetchContinuation(endpoint: "search", token: token)
                guard generation == started else { return }
                receivedVideos?(page.videos)
                continuationToken = page.continuationToken == token ? nil : page.continuationToken
                var existing = results.items
                let added = existing.appendUniqueVideos(page.videos)
                if !existing.isEmpty {
                    results = .loaded(existing)
                }
                if !visible(added).isEmpty { return }
            } catch {
                // Keep existing results; focus on the last row asks again.
                return
            }
        }
    }
}

/// The signed-in account's recommendation feed, as the Home page shows it.
public struct RecommendationFeed: Equatable, Sendable {
    public private(set) var page: YouTubeTVPage
    private var followed: Set<YouTubeTVContinuation> = []
    private var cards: [String: [YouTubeTVVideo]]

    public init(page: YouTubeTVPage) {
        self.page = page
        cards = Dictionary(grouping: page.videos, by: \.id)
    }

    // Filtering happens before deduplication, so the first listing for an ID
    // might have been hidden. Only access restrictions are shared across copies.
    func card(for video: YouTubeVideo) -> YouTubeTVVideo? {
        cards[video.id]?.first {
            var candidate = YouTubeTVMapping.video($0)
            candidate.access = video.access
            return candidate == video
        }
    }

    var continuation: YouTubeTVContinuation? {
        page.continuation.flatMap { followed.contains($0) ? nil : $0 }
    }

    // Another copy in a different shelf can carry the only movie signal.
    var movieIDs: Set<String> { Set(page.videos.lazy.filter(\.isMovie).map(\.id)) }

    func videos(hidingMovies: Bool, matching isVisible: (YouTubeVideo) -> Bool) -> [YouTubeVideo] {
        var excluded = hidingMovies ? movieIDs : []
        return page.videos.map(YouTubeTVMapping.video).sharingAccess().compactMap { video in
            guard isVisible(video), excluded.insert(video.id).inserted else { return nil }
            return video
        }
    }

    mutating func append(_ more: YouTubeTVPage, after continuation: YouTubeTVContinuation) {
        followed.insert(continuation)
        page = page.appendingUniqueVideos(more)
        cards = Dictionary(grouping: page.videos, by: \.id)
    }
}

enum PlaybackQueue: Hashable {
    case videos([YouTubeVideo], listID: String? = nil)
    case recommended([YouTubeVideo])
    case current
}

/// Top-level app coordinator owning accounts, shelves, playback, Lounge pairing, and preferences.
@MainActor
@Observable
public final class AppState {
    public let publicBrowseClient: PublicYouTubeBrowseClient
    let numbers = VideoNumbers()
    /// YouTube sign-in and everything the app reads or changes for an account. The app has no
    /// other way to reach YouTube with an account.
    public var youTubeTV: any YouTubeTVClient
    public let streamResolver: any StreamResolver
    public let sponsorBlockClient: SponsorBlockClient
    public let progressEngine: WatchProgressEngine
    public let loungeReceiver: LoungeReceiver
    public var playbackEngine: PlaybackEngine
    private let nativePlaybackEngine: PlaybackEngine
    private var alternatePlaybackEngine: PlaybackEngine?
    public let searchCatalog = SearchCatalog()
    private let memberAccess = MemberVideoAccess()
    // A shelf can omit the badge shown on another copy, including in watch history.
    private var listingAccess: [String: YouTubeTVCardAccess] = [:]

    // Account & Configuration
    public private(set) var activeAccount: YouTubeTVAccount?
    public private(set) var savedAccounts: [YouTubeTVAccount] = []
    public var homeDestination: HomeDestination = .defaultHome

    // Viewing preferences (persisted in UserDefaults)
    public private(set) var autoplayQueue = false
    private(set) var hdrPreference: HDRPreference
    private(set) var displayOutput = DisplayOutput()
    var allowHDR: Bool { hdrPreference.allowsHDR(output: displayOutput) }
    private var playbackOptions: ResolvedStream.PlaybackOptions?
    var offersHDR: Bool { playbackOptions?.offersHDR == true }
    private(set) var stillWatchingLimit: StillWatchingLimit = .three
    public var hideShorts: Bool = false
    public var hideLiveContent: Bool = false
    private(set) var hideMovies: Bool
    public var sponsorBlockEnabled: Bool = true
    public private(set) var levelsVolume = true
    /// The channels whose videos play with level voices.
    private var voiceChannels: Set<String> = []
    public var sponsorBlockCategories: Set<SponsorBlockCategory> = SponsorBlockCategory.defaultEnabled

    // Home Public Browse Shelves (always available, signed out or signed in)
    public var selectedHomeCategory: YouTubeBrowseCategory? = nil
    public var browseShelves: [YouTubeBrowseCategory: ShelfLoadState<YouTubeVideo>] = Dictionary(
        uniqueKeysWithValues: YouTubeBrowseCategory.allCases.map { ($0, .pending) }
    )
    public var featuredChannels: [YouTubeChannel] = []

    // Personal Account Shelves (optional — populated when signed in)
    public var continueWatching: [WatchProgressRecord] = []
    public var subscriptionsShelf: ShelfLoadState<YouTubeVideo> = .pending
    /// The signed-in account's recommendation feed, in the rows YouTube gives it.
    public private(set) var homeRecommendations: ShelfLoadState<RecommendationFeed> =
        .empty(reason: "Sign in to see videos recommended for you.")
    private var dismissedRecommendations = Set<String>()
    private var pendingFeedback = Set<String>()
    private(set) var completedVideoIDs = Set<String>()
    var videoActionError: VideoActionError?
    public private(set) var isLoadingMoreRecommendations = false
    enum RecommendationPageStop { case failed, noNewVideos }
    private(set) var recommendationPageStop: RecommendationPageStop?
    public var recommendationPagingStopped: Bool { recommendationPageStop != nil }
    private var pagesWithoutNewRecommendations = 0
    private var recommendationPageDeferred = false
    /// Failed attempts in a row at the next recommendation page, and the retry scheduled after
    /// the last one. A viewer on the last row has no focus move left that would ask again.
    private var recommendationPageFailures = 0
    private var recommendationPageRetry: Task<Void, Never>?
    /// Automatic retries of a page that failed on the network or a server error: after 1, 2, 4,
    /// 8, 10 and 10 s, so about 35 s of outage, then Home offers Try Again.
    static let recommendationPageAutomaticRetries = 6
    public var likedVideosShelf: ShelfLoadState<YouTubeVideo> = .pending
    /// Keep the page cursor and its account list independent of plays saved during a request.
    @ObservationIgnored private var accountHistory: [YouTubeVideo] = []
    public var watchHistory: ShelfLoadState<YouTubeVideo> = .pending
    /// Loads the next part of `watchHistory`. Nil when all of it is loaded.
    public private(set) var watchHistoryContinuation: YouTubeTVContinuation?
    /// Counts the lists `watchHistory` has held: each refresh that brings one starts the next, as
    /// does clearing it. A request for more belongs to the list it was made for.
    public private(set) var watchHistoryList = 0
    /// The continuations the current list has already been loaded from. YouTube handing one back
    /// later ends the list rather than loading the same part again.
    @ObservationIgnored private var watchHistoryFollowed: Set<YouTubeTVContinuation> = []
    /// The list a request for more is running for. One for a list since replaced neither adds to
    /// the new list nor keeps it from asking for its own next part.
    private var watchHistoryListLoadingMore: Int?
    @ObservationIgnored private var failedHistoryPageList: Int?
    private var watchHistoryGeneration = 0
    @ObservationIgnored private var watchHistoryRefresh: (generation: Int, task: Task<Void, Never>)?
    /// True while the account is being changed and the new one is not yet published.
    private(set) var isChangingAccount = false
    @ObservationIgnored private var isCompletingSignIn = false
    @ObservationIgnored private var watchHistoryAskedDuringAccountChange = false
    public var playlistsShelf: ShelfLoadState<YouTubePlaylist> = .pending
    public var customHomePlaylistShelf: ShelfLoadState<YouTubeVideo> = .pending
    public var subscribedChannels: [YouTubeChannel] = []
    /// The progress each card shows: the newer of the place saved on this device and the place
    /// YouTube has for the account.
    public var progressByVideoID: [String: WatchProgressRecord] = [:]
    /// Every place saved on this device for the viewer, finished videos included.
    @ObservationIgnored private var savedPlaces: [WatchProgressRecord] = []
    @ObservationIgnored private var askedNames: Set<String> = []
    /// The episodes looked up for their numbers in this run, those still waiting for it, and the
    /// pages read of their shows.
    @ObservationIgnored private var askedNumbers: Set<String> = []
    @ObservationIgnored private var episodesWaiting: [(id: String, show: String, generation: Int)] = []
    @ObservationIgnored private var numberLookups = 0
    @ObservationIgnored private var showPages: [String: Task<Void, Error>] = [:]
    /// The place YouTube has for the active account in each video its pages have shown, this run
    /// and the ones before it: they are kept on the device with the places saved here.
    private var accountPlaces = AccountPlaces()
    /// The player is seeking and has not yet said where it landed.
    private var isAwaitingSeekLanding = false
    /// What the account's last video came to at YouTube's watch history, for Settings.
    public private(set) var watchHistoryReportStatus: WatchHistoryReportStatus = .nothingPlayedYet
    /// Counts the accounts in use: each sign-in, switch and sign-out starts the next. What was
    /// asked of YouTube under one is not shown or resumed from under another, also when the same
    /// account signs in again.
    private(set) var accountGeneration = 0
    @ObservationIgnored private var watchHistorySink: YouTubeWatchHistorySink?

    /// A page asked of YouTube: under which account, and when.
    private struct PageRequest {
        let accountGeneration: Int
        let at: Date
    }

    private func pageRequest() -> PageRequest {
        PageRequest(accountGeneration: accountGeneration, at: Date())
    }

    // Active Playback Presentation
    public var activeVideo: YouTubeVideo?
    /// Install a prepared player before constructing the full-screen controls. Otherwise
    /// rendering a loading screen holds up the handoff even when the picture is ready.
    private var installingPreparedPlayer = false
    var presentedVideo: YouTubeVideo? { installingPreparedPlayer && isResolvingPlayback ? nil : activeVideo }
    /// A phone can control playback before the player appears.
    @ObservationIgnored weak var playerControls: PlayerUIModel?
    public var activeQueue: [YouTubeVideo] = []
    private var isRecommendationQueue = false
    private var phoneQueueIDs: Set<String> = []
    public var activeStream: ResolvedStream?
    /// The Quality menu's choice for a video played one file at a time; nil is Auto.
    public var chosenQualityLabel: String?
    /// Keep the language through replacement items that fail before discovering their tracks.
    @ObservationIgnored private var lastSelectedAudio: PlaybackAudioTrack?
    public var activeSponsorSegments: [SponsorBlockSegment] = []
    public var playerSnapshot = PlaybackSnapshot()
    public var playerError: String?
    public var isResolvingPlayback = false

    // Lounge Remote Pairing (strictly separate from account sign-in)
    public var loungeState: LoungeConnectionState = .disconnected
    public var loungePairingCode: String?
    public var loungeConnectedRemotes: [String] = []

    // Diagnostics (visible only in Settings › Diagnostics)
    public var coldStartMs: Int?
    public var lastResolveMs: Int?
    public var lastFirstFrameMs: Int?
    public var recordedRemoteEvents: [RecordedRemoteEvent] = []
    public var traceFilePath: String = ""

    /// Counts requests to show Home, made by links opened from outside the app (see `open`).
    public private(set) var homeRequests = 0
    /// The video a link is playing, until any other playback starts.
    public private(set) var linkedVideoID: String?
    /// A link that arrived before the app knew its account; `bootstrap` plays it.
    private var pendingLink: WatchLink?
    private var isConfigured = false
    private var launchWork: Task<Void, Never>?

    private let appLaunchAt = Date()
    private var didRecordFirstPaint = false
    private let defaults: UserDefaults
    private var loadGeneration = 0
    private let loungeProgressTickInterval: TimeInterval
    @ObservationIgnored var debugLog = LocalDebugLog.shared
    @ObservationIgnored private var playbackAttempt = UUID()
    @ObservationIgnored private var playbackStage: LocalDebugLog.Operation = .resolve
    @ObservationIgnored private var playStartedAt: CFTimeInterval?
    @ObservationIgnored private var awaitingSessionFrame = false
    @ObservationIgnored private(set) var preparation: PlaybackPreparation?
    @ObservationIgnored private weak var claimedPreparation: PlaybackPreparation?
    @ObservationIgnored private var pendingBrowseFocus: UUID?
    private static let browsePreparationInterval: Duration = .seconds(10)
    @ObservationIgnored private var playbackOriginID: String?
    @ObservationIgnored private var returnedCard: (id: String, until: ContinuousClock.Instant)?
    @ObservationIgnored private var nextBrowsePreparation = ContinuousClock.now
    @ObservationIgnored private var queueExpiry: Task<Void, Never>?
    @ObservationIgnored private var renewQueueNearEnd = false
    @ObservationIgnored private var notedPlayerFailure = false
    enum PlaybackRetry { case refreshPair, last }
    @ObservationIgnored private var startupRecovery: (attempt: UUID, generation: Int, position: Double, next: PlaybackRetry)?
    private var activePlaybackCPN: String = LoungeWire.makeCPN()
    private var loungeListID: String?
    private var lastPublishedLoungeVideoID: String?
    private var lastPublishedLoungePhase: LoungePlaybackState?
    private var lastLoungeTickBroadcastAt: Date = .distantPast
    private var pendingLoungeSeekSeconds: Double?
    private let handoffHeadphones = HeadphonePlayback()
    private(set) var pauseRequested = false
    private var loungeCallbacksConfigured = false
    private var pairingGeneration = 0
    private var skippedSponsorSegmentIDs: Set<String> = []
    /// From this viewing's first answer, because what plays must not change volume.
    private var loudness: AudioLoudness?
    @ObservationIgnored private lazy var loudnessMemory = LoudnessMemory(defaults: defaults)
    #if os(macOS)
    @ObservationIgnored private var voices: VoiceFeed?
    #endif
    /// The one read of the playing track in this viewing, also once it is over.
    @ObservationIgnored private var loudnessScan: (track: AudioLoudness.Track, scan: LoudnessScan)?
    private var lastSponsorSkip: (end: Double, at: Date)?

    public init(
        defaults: UserDefaults = .app,
        playbackEngine: PlaybackEngine? = nil,
        loungeReceiver: LoungeReceiver? = nil,
        publicBrowseClient: PublicYouTubeBrowseClient? = nil,
        sponsorBlockClient: SponsorBlockClient? = nil,
        loungeProgressTickInterval: TimeInterval = 10.0,
        youTubeTV: (any YouTubeTVClient)? = nil,
        streamResolver: (any StreamResolver)? = nil
    ) {
        self.defaults = defaults
        let args = ProcessInfo.processInfo.arguments
        let fixtureURL = ProcessInfo.fixtureURL(in: args)
        // A malformed fixture argument must never fall back to a real service.
        let fixture = ProcessInfo.isTestRun ? (fixtureURL ?? URL(string: "http://127.0.0.1:1")!) : nil
        let client: any YouTubeTVClient
        if let youTubeTV {
            client = youTubeTV
        } else if let fixture {
            let account = args.firstIndex(of: "--auto-account").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
            client = FixtureYouTubeTVClient(baseURL: fixture, signedInAs: account)
        } else {
            #if os(macOS)
            // An app without a developer team loses its Keychain items to a permission dialog on every update.
            let sessionDirectory: URL? = .applicationSupportDirectory.appending(path: Bundle.main.bundleIdentifier ?? "YouTubeTV")
                .appending(path: "Sessions", directoryHint: .isDirectory)
            #else
            let sessionDirectory: URL? = nil
            #endif
            client = YouTubeTV.client(YouTubeTVConfiguration(
                sessionDirectory: sessionDirectory,
                playbackAccountPolicy: .accountFirst,
                startupSelection: { playback in
                    YouTubeTVStreamResolver.startupSelection(playback, allowHDR: YouTubeTVStreamResolver.startupAllowsHDR)
                },
                diagnostic: ResolutionTiming.observe
            ))
        }
        self.youTubeTV = client
        self.publicBrowseClient = publicBrowseClient ?? PublicYouTubeBrowseClient(
            baseURL: fixture ?? PublicYouTubeBrowseClient.defaultBaseURL, client: client
        )
        if let streamResolver {
            self.streamResolver = streamResolver
        } else if let fixtureURL {
            self.streamResolver = HTTPStreamResolver(baseURL: fixtureURL)
        } else {
            self.streamResolver = YouTubeTVStreamResolver(client: client)
        }
        self.sponsorBlockClient = sponsorBlockClient ?? SponsorBlockClient(baseURL: fixture ?? SponsorBlockClient.defaultBaseURL)
        self.progressEngine = WatchProgressEngine()
        // The fixture server stands in for YouTube. A run against it never reads or replaces the
        // pairing this device keeps.
        self.loungeReceiver = loungeReceiver
            ?? LoungeReceiver(baseURL: fixture?.appendingPathComponent("api/lounge") ?? LoungeWire.baseURL,
                              credentialStore: ProcessInfo.isTestRun ? InMemoryLoungeStore() : KeychainLoungeStore())
        let native = playbackEngine ?? AVPlayerPlaybackEngine()
        self.nativePlaybackEngine = native
        self.playbackEngine = native
        self.loungeProgressTickInterval = loungeProgressTickInterval

        // Load saved non-secret preferences
        if let rawHome = defaults.data(forKey: "home_destination"),
           let decoded = try? JSONDecoder().decode(HomeDestination.self, from: rawHome) {
            self.homeDestination = decoded
        }
        defaults.removeObject(forKey: "stream_resolver_url")
        self.autoplayQueue = defaults.bool(forKey: "autoplay_queue")
        // The former registered default was never written to disk. Only explicit choices remain.
        self.hdrPreference = HDRPreference(saved: defaults.object(forKey: "allow_hdr") as? Bool)
        if let saved = defaults.object(forKey: "still_watching_after") as? Int {
            stillWatchingLimit = StillWatchingLimit(rawValue: saved) ?? .three
        }
        self.hideShorts = defaults.bool(forKey: "filter_hide_shorts")
        self.hideLiveContent = defaults.bool(forKey: "filter_hide_live")
        self.hideMovies = defaults.object(forKey: "filter_hide_movies") as? Bool ?? true
        self.levelsVolume = defaults.object(forKey: "level_volume") as? Bool ?? true
        self.voiceChannels = Set(defaults.stringArray(forKey: "level_voices_channels") ?? [])
        if defaults.object(forKey: "sponsorblock_enabled") != nil {
            self.sponsorBlockEnabled = defaults.bool(forKey: "sponsorblock_enabled")
        } else {
            self.sponsorBlockEnabled = true
        }
        if let rawCats = defaults.array(forKey: "sponsorblock_categories") as? [String] {
            self.sponsorBlockCategories = Set(rawCats.compactMap(SponsorBlockCategory.init(rawValue:)))
        } else {
            self.sponsorBlockCategories = SponsorBlockCategory.defaultEnabled
        }

        searchCatalog.receivedVideos = { [weak self] in self?.remember($0) }
        configurePlaybackCallbacks()
    }

    private func configurePlaybackCallbacks() {
        let cpn = activePlaybackCPN
        (playbackEngine as? AVPlayerPlaybackEngine)?.recheckQualityPause = { [weak self] in
            guard let self, activePlaybackCPN == cpn else { return true }
            return recheckPauseRequested()
        }
        (playbackEngine as? AVPlayerPlaybackEngine)?.onQualityRefresh = { [weak self, accountGeneration] label in
            guard let self else { return false }
            return await renewQuality(label, cpn: cpn, generation: accountGeneration)
        }
        (playbackEngine as? MPVPlaybackEngine)?.onSlowNetwork = { [weak self] in
            guard let self, activePlaybackCPN == cpn else { return }
            playLighter()
        }
        playbackEngine.onSnapshotChange = { [weak self] snap in
            guard self?.activePlaybackCPN == cpn else { return }
            self?.handlePlaybackSnapshot(snap)
        }
        playbackEngine.onFirstFrame = { [weak self] ms in
            guard self?.activePlaybackCPN == cpn else { return }
            self?.handleFirstFrame(ms: ms)
        }
        playbackEngine.onDidSeek = { [weak self] seconds in
            guard self?.activePlaybackCPN == cpn else { return }
            self?.handlePlaybackDidSeek(seconds: seconds)
        }
        playbackEngine.onHeadphoneResume = { [weak self] in
            guard self?.activePlaybackCPN == cpn else { return }
            self?.pauseRequested = false
        }
    }

    /// Loads everything the app needs at launch, once. The window's task asks for it, and
    /// SwiftUI can start that task twice and cancel the first (it does on the Mac when a link
    /// launches the app), so the work is not that task's to cancel.
    public func bootstrap() async {
        if launchWork == nil { launchWork = Task { await loadAtLaunch() } }
        await launchWork?.value
    }

    private func loadAtLaunch() async {
        debugLog.record(.launch, .started)
        traceFilePath = await DiagnosticsTrace.shared.tracePath()

        let args = ProcessInfo.processInfo.arguments
        let fixtureBase = ProcessInfo.fixtureURL(in: args)

        // Guard: unit test host must never silently touch saved live accounts or remote servers.
        if ProcessInfo.isTestRun && fixtureBase == nil {
            for cat in YouTubeBrowseCategory.allCases {
                browseShelves[cat] = .empty(reason: "Unit test host isolated.")
            }
            subscriptionsShelf = .empty(reason: "Unit test host isolated.")
            likedVideosShelf = .empty(reason: "Unit test host isolated.")
            playlistsShelf = .empty(reason: "Unit test host isolated.")
            return
        }

        // Launch arguments for deterministic UI tests & fixture QA
        if fixtureBase != nil {
            await configureForFixtureServer(args: args)
        } else {
            await loadSavedConfiguration()
        }

        // A link that launched the app plays now that the account is known.
        isConfigured = true
        if let link = pendingLink {
            pendingLink = nil
            Task { await play(link) }
        }

        // Launch argument for QA against YouTube itself: `--play <video id>` starts that video.
        if let playIdx = args.firstIndex(of: "--play"), args.indices.contains(playIdx + 1) {
            let videoID = args[playIdx + 1]
            startPlayback(video: unnamedVideo(id: videoID))
        }

        await refreshAllShelves()
        AVPlayerPlaybackEngine.prepareAudioSession()
        debugLog.record(.launch, .finished)

        if !didRecordFirstPaint {
            didRecordFirstPaint = true
            let ms = max(1, Int(Date().timeIntervalSince(appLaunchAt) * 1000))
            coldStartMs = ms
            await DiagnosticsTrace.shared.recordColdStart(ms: ms)
        }
    }

    /// Has the progress engine report what the account watches to its YouTube watch history,
    /// through the client in use. A signed-out viewer's watching is reported to nobody.
    private func reportWatchesToYouTube() async {
        let engine = progressEngine
        let sink = YouTubeWatchHistorySink(
            youTube: WatchHistoryYouTube(youTubeTV),
            accountID: activeAccount?.id,
            onReported: { await engine.markReported($0, at: $1) },
            onStatus: { [weak self] status, accountID in await self?.noteWatchHistoryReport(status, accountID: accountID) }
        )
        watchHistorySink = sink
        await progressEngine.setRemoteSink(sink)
    }

    /// The app is in front again: a report made as it left may not have gone out.
    public func appBecameActive() {
        refreshDisplayOutput()
        if activeVideo != nil, playbackStage == .playback { prepareNextInQueue() }
        Task { await watchHistorySink?.retry() }
    }

    private func noteWatchHistoryReport(_ status: WatchHistoryReportStatus, accountID: String) {
        // A report of the account before this one says nothing about this one.
        guard activeAccount?.id == accountID else { return }
        let changed = watchHistoryReportStatus != status
        watchHistoryReportStatus = status
        if changed && status == .failed {
            Task { await DiagnosticsTrace.shared.addNote("watch history report failed") }
        }
        // A place YouTube took counts as the account's from here on, when weighed against the
        // places YouTube's pages carry.
        if status == .reported { Task { await refreshSavedPlaces() } }
    }

    private func refreshSavedPlaces() async {
        let generation = accountGeneration
        let viewer = activeAccount?.id
        let saved = await progressEngine.savedPlaces(accountID: viewer ?? "guest")
        guard generation == accountGeneration, viewer == activeAccount?.id, !isChangingAccount else { return }
        showPlaces(saved: saved)
        Task { await nameSavedVideos() }
    }

    /// One line for Settings, under the account: whether what plays here reaches the account's
    /// YouTube watch history, as far as the last video showed.
    public var watchHistoryReportLine: String {
        guard activeAccount != nil else { return "Watch history: off (signed out)" }
        switch watchHistoryReportStatus {
        case .nothingPlayedYet: return "Watch history: on, nothing played yet"
        case .reported: return "Watch history: reported"
        case .noTracking: return "Watch history: YouTube gave no tracking for the last video"
        case .failed: return "Watch history: the last report failed"
        }
    }

    /// Reads the accounts the library holds. The library is the only place the app keeps them.
    private func loadAccounts() async {
        let generation = accountGeneration
        let active = try? await youTubeTV.activeAccount()
        let saved = (try? await youTubeTV.accounts()) ?? []
        guard generation == accountGeneration else { return }
        memberAccess.reset(viewer: active?.id)
        activeAccount = active
        savedAccounts = saved
        await watchHistorySink?.accountChanged(to: activeAccount?.id)
        await loadAccountPlaces()
    }

    /// Reads the places YouTube's pages showed the account in earlier runs. A page that came
    /// while they were read is weighed against them, not they against it.
    private func loadAccountPlaces() async {
        guard let accountID = activeAccount?.id else { return }
        let generation = accountGeneration
        var places = await progressEngine.accountPlaces(accountID: accountID)
        guard generation == accountGeneration, activeAccount?.id == accountID else { return }
        places.note(accountPlaces)
        accountPlaces = places
        showPlaces()
    }

    private func loadSavedConfiguration() async {
        await loadAccounts()
        await reportWatchesToYouTube()
        await ensureLoungeCallbacksWired()
        let generation = pairingGeneration
        if await loungeReceiver.hasSavedIdentity() {
            Task { [weak self] in
                guard let self, self.pairingGeneration == generation else { return }
                try? await self.startLoungeListening()
            }
        }
    }

    private func configureForFixtureServer(args: [String]) async {
        await ensureLoungeCallbacksWired()
        await reportWatchesToYouTube()

        await loadAccounts()

        if args.contains("--reset-progress") {
            await progressEngine.clearAccountProgress(accountID: "guest")
            await progressEngine.clearAccountProgress(accountID: "acct_a")
            await progressEngine.clearAccountProgress(accountID: "acct_b")
            accountPlaces = AccountPlaces()
            setHideShorts(false)
            setHideLiveContent(false)
            setHideMovies(true)
        }

        if let homeIdx = args.firstIndex(of: "--home-playlist"), homeIdx + 1 < args.count {
            let plID = args[homeIdx + 1]
            setHomeDestination(.playlist(id: plID, title: "Weekend Queue"))
        } else if args.contains("--home-library") {
            setHomeDestination(.library)
        } else if args.contains("--home-default") {
            setHomeDestination(.defaultHome)
        }
    }

    // MARK: - Configuration Updates

    public func setHomeDestination(_ destination: HomeDestination) {
        if isChangingAccount, case .playlist = destination { return }
        if homeDestination != destination { invalidateHomePlaylist() }
        homeDestination = destination
        if let data = try? JSONEncoder().encode(destination) {
            defaults.set(data, forKey: "home_destination")
        }
        let generation = accountGeneration
        Task {
            guard generation == accountGeneration, homeDestination == destination else { return }
            await DiagnosticsTrace.shared.recordAccountState(
                signedIn: activeAccount != nil,
                homeDestination: destination.displayTitle
            )
            if generation == accountGeneration, case .playlist(let id, _) = destination {
                await loadCustomHomePlaylist(id: id)
            }
        }
    }

    // MARK: - Content Filters & SponsorBlock Preferences

    public func setHideShorts(_ hide: Bool) {
        hideShorts = hide
        defaults.set(hide, forKey: "filter_hide_shorts")
        recommendationFiltersChanged()
    }

    public func setHideLiveContent(_ hide: Bool) {
        hideLiveContent = hide
        defaults.set(hide, forKey: "filter_hide_live")
        if hide, selectedHomeCategory == .live {
            selectedHomeCategory = nil
        }
        recommendationFiltersChanged()
    }

    func setHideMovies(_ hide: Bool) {
        hideMovies = hide
        defaults.set(hide, forKey: "filter_hide_movies")
        removeUnavailableFromQueue()
        recommendationFiltersChanged()
    }

    private func recommendationFiltersChanged() {
        guard hasMoreRecommendations, recommendationPageRetry == nil else { return }
        pagesWithoutNewRecommendations = 0
        if recommendationPageStop == .noNewVideos { recommendationPageStop = nil }
        let generation = loadGeneration
        Task {
            guard generation == loadGeneration, recommendedVideos.isEmpty else { return }
            await loadMoreRecommendations()
        }
    }

    public func setAutoplayQueue(_ enabled: Bool) {
        autoplayQueue = enabled
        defaults.set(enabled, forKey: "autoplay_queue")
        if !enabled, activeVideo != nil { discardPlaybackPreparation() }
        if enabled, playbackStage == .playback { prepareNextInQueue() }
    }

    func refreshDisplayOutput() {
        guard activeVideo == nil else { return }
        displayOutput = .current()
        Task { [displayOutput] in await DiagnosticsTrace.shared.recordOutput(displayOutput) }
    }

    func setHDRPreference(_ preference: HDRPreference) {
        let previous = allowHDR
        hdrPreference = preference
        if preference == .automatic { defaults.removeObject(forKey: "allow_hdr") }
        else { defaults.set(preference == .on, forKey: "allow_hdr") }
        guard previous != allowHDR, offersHDR, !isResolvingPlayback,
              let stream = try? playbackOptions?.stream(allowHDR: allowHDR) else { return }
        continuePlayback(in: stream)
    }

    /// Goes on at the same place with the viewer's choices, in another player if this delivery needs one.
    private func continuePlayback(in stream: ResolvedStream) {
        guard let video = activeVideo else { return }
        let snapshot = playerSnapshot
        let oldEngine = playbackEngine
        activeStream = stream
        selectPlaybackBackend(for: stream)
        let language = lastSelectedAudio?.languageCode
        let fixed = chosenQualityLabel ?? snapshot.selectedQualityLabel
        if oldEngine !== playbackEngine {
            (playbackEngine as? MPVPlaybackEngine)?.setSeparateAudio(stream.separateAudio, preferredLanguage: language)
        }
        if let native = playbackEngine as? AVPlayerPlaybackEngine {
            native.audioFallbackLanguages = stream.audioFallbackLanguages
            native.nextAudioLanguage = language
            native.nextQualityLabel = stream.primaryFormat.isHLS ? fixed : nil
        }
        let choices = qualityChoices
        let retained = fixed.flatMap { PlaybackQualityOption.retainedLabel($0, in: choices.compactMap(\.qualityID)) }
        let twin = choices.first { $0.qualityID == retained }
        // Even a single file can carry a manual choice back to a multi-quality master.
        chosenQualityLabel = twin?.qualityID
        reload(twin ?? stream.primaryFormat, video: video, previous: snapshot, asset: stream.playbackAsset)
        if oldEngine !== playbackEngine { playbackEngine.setRate(snapshot.rate) }
    }

    func setStillWatchingLimit(_ limit: StillWatchingLimit) {
        stillWatchingLimit = limit
        defaults.set(limit.rawValue, forKey: "still_watching_after")
    }

    /// Whether the playing video's channel has level voices. Nil where they can't be levelled.
    public var levelsVoices: Bool? {
        #if os(macOS)
        guard let video = activeVideo, !video.isLive, !video.channelID.isEmpty,
              let stream = activeStream, stream.primaryFormat.url.host == "127.0.0.1",
              // HDR playlists stay in AVPlayer.
              stream.needsAlternateBackend || stream.primaryFormat.isHLS && !(allowHDR && offersHDR) else { return nil }
        return voiceChannels.contains(video.channelID)
        #else
        return nil
        #endif
    }

    private func levelsVoices(of stream: ResolvedStream, _ video: YouTubeVideo) -> Bool {
        // A shared video's card can name another of its channels.
        voiceChannels.contains(stream.metadata?.channelID ?? video.channelID)
    }

    public func setLevelsVoices(_ enabled: Bool) {
        #if os(macOS)
        guard let current = levelsVoices, current != enabled, let video = activeVideo, let stream = activeStream else { return }
        if enabled { voiceChannels.insert(video.channelID) } else { voiceChannels.remove(video.channelID) }
        defaults.set(voiceChannels.sorted(), forKey: "level_voices_channels")
        discardPlaybackPreparation()
        if playbackStage == .playback { prepareNextInQueue() }
        guard enabled, !stream.needsAlternateBackend else { return followVoices(playerSnapshot) }
        let attempt = playbackAttempt
        Task {
            let options = await (playbackOptions?.unrestricted ?? stream).playbackOptions(levelsVoices: true)
            guard attempt == playbackAttempt, !isResolvingPlayback, levelsVoices == true,
                  let separated = try? options.stream(allowHDR: allowHDR), separated.needsAlternateBackend else { return }
            playbackOptions = options
            let position = playerSnapshot.positionSeconds
            continuePlayback(in: separated)
            startVoices(in: separated, at: position)
        }
        #endif
    }

    public func setLevelsVolume(_ enabled: Bool) {
        levelsVolume = enabled
        defaults.set(enabled, forKey: "level_volume")
        updateVolume()
    }

    public func setSponsorBlockEnabled(_ enabled: Bool) {
        sponsorBlockEnabled = enabled
        defaults.set(enabled, forKey: "sponsorblock_enabled")
        if !enabled {
            if playerControls?.undoSkipTitle != nil { playerControls?.sourceChanged() }
        }
    }

    public func setSponsorBlockCategory(_ category: SponsorBlockCategory, enabled: Bool) {
        if enabled {
            sponsorBlockCategories.insert(category)
        } else {
            sponsorBlockCategories.remove(category)
        }
        defaults.set(sponsorBlockCategories.map(\.rawValue).sorted(), forKey: "sponsorblock_categories")
    }

    public var visibleHomeCategories: [YouTubeBrowseCategory] {
        YouTubeBrowseCategory.allCases.filter { !(hideLiveContent && $0 == .live) }
    }

    private func isVisible(_ video: YouTubeVideo) -> Bool {
        guard !(hideShorts && video.matchesShortFilter || hideLiveContent && video.isLive) else { return false }
        return isAvailable(video.id, access: video.access)
    }

    private func isAvailable(_ id: String, access: YouTubeTVCardAccess? = nil) -> Bool {
        if access == .offer { return false }
        switch listingAccess[id] ?? access {
        case .offer: return false
        case .membersOnly:
            guard let account = activeAccount, !isChangingAccount, !isCompletingSignIn else { return false }
            return memberAccess.allows(id, accountID: account.id, check: youTubeTV.canPlayMembersOnlyVideo)
        case nil: return true
        }
    }

    /// Keep numbers and restrictions shared by overlapping listings. A public listing never establishes
    /// whether the signed-in viewer can watch.
    private func remember(_ videos: [YouTubeVideo]) {
        for video in videos where !video.isLive && !video.isUpcoming {
            numbers.note(video.id, durationSeconds: video.durationSeconds, views: video.viewCountLabel, published: video.publishedLabel)
        }
        var changed = false
        for video in videos {
            guard let access = video.access, listingAccess[video.id] != .offer,
                  listingAccess[video.id] != access else { continue }
            listingAccess[video.id] = access
            changed = true
        }
        if changed { recheckAvailability() }
    }

    private func recheckAvailability() {
        if let id = preparation?.videoID, !isAvailable(id) { discardPlaybackPreparation() }
        removeUnavailableFromQueue()
    }

    public func filterVideos(_ videos: [YouTubeVideo]) -> [YouTubeVideo] {
        videos.sharingAccess().filter { isVisible($0) }
    }

    public func filterShelf(_ state: ShelfLoadState<YouTubeVideo>) -> ShelfLoadState<YouTubeVideo> {
        guard case .loaded(let items) = state else { return state }
        let filtered = filterVideos(items)
        if filtered.isEmpty && !items.isEmpty {
            return .empty(reason: "No videos match your filters or are available to watch.")
        }
        return .loaded(filtered)
    }

    /// The recommendation feed as one deduplicated grid, respecting the viewer's filters.
    public var recommendedVideos: [YouTubeVideo] {
        recommendations(hidingMovies: hideMovies)
    }

    private func recommendations(hidingMovies: Bool) -> [YouTubeVideo] {
        homeRecommendations.items.first?.videos(hidingMovies: hidingMovies) {
            !dismissedRecommendations.contains($0.id) && isVisible($0)
        } ?? []
    }

    public var hasMoreRecommendations: Bool {
        homeRecommendations.items.first?.continuation != nil
    }

    /// Blended, deduplicated YouTube Home feed across visible categories, respecting Hide Shorts / Hide Live.
    public var homeFeedVideos: [YouTubeVideo] {
        if let selected = selectedHomeCategory {
            return filterVideos(browseShelves[selected]?.items ?? [])
        }
        let buckets = visibleHomeCategories.map { filterVideos(browseShelves[$0]?.items ?? []) }
        let maxCount = buckets.map(\.count).max() ?? 0
        var out: [YouTubeVideo] = []
        var seen = Set<String>()
        for i in 0..<maxCount {
            for bucket in buckets where i < bucket.count {
                let video = bucket[i]
                if seen.insert(video.id).inserted {
                    out.append(video)
                }
            }
        }
        return out
    }

    // MARK: - Account Sign-In & Switching

    func requestSignInCode() async throws -> any YouTubeTVSignIn {
        try await youTubeTV.beginSignIn()
    }

    func finishSignIn(challenge: any YouTubeTVSignIn) async throws -> YouTubeTVAccount {
        guard !isCompletingSignIn, !isChangingAccount else { throw CancellationError() }
        discardPlaybackPreparation()
        isCompletingSignIn = true
        defer { isCompletingSignIn = false }
        let account = try await youTubeTV.completeSignIn(challenge)
        beginAccountChange()
        clearAccountState()
        await loadAccounts()
        endAccountChange()
        return account
    }

    public func switchAccount(to accountID: String) async {
        guard let target = try? await youTubeTV.accounts().first(where: { $0.id == accountID }),
              !isChangingAccount, !isCompletingSignIn else { return }
        beginAccountChange()
        do {
            try await youTubeTV.selectAccount(target)
        } catch {
            await recoverFailedAccountChange()
            return
        }
        clearAccountState()
        await loadAccounts()
        endAccountChange()
        await refreshAllShelves()
    }

    @discardableResult
    public func signOutActiveAccount() async -> Bool {
        guard !isChangingAccount, !isCompletingSignIn, let account = activeAccount else { return false }
        beginAccountChange()
        do {
            try await youTubeTV.signOut(account)
        } catch {
            await recoverFailedAccountChange()
            return false
        }
        clearAccountState()
        await progressEngine.clearAccountProgress(accountID: account.id)
        await loadAccounts()
        endAccountChange()
        await refreshAllShelves()
        return true
    }

    private func recoverFailedAccountChange() async {
        endAccountChange()
        if homeRecommendations.isPending {
            await refreshAllShelves()
        } else {
            let history = Task { await self.refreshWatchHistory() }
            if recommendationPageDeferred {
                recommendationPageDeferred = false
                await loadMoreRecommendations(viewerRetry: recommendationPagingStopped)
            }
            await history.value
        }
    }

    /// From here until `endAccountChange` the library may already answer for the next account
    /// while `activeAccount` still names the last. The history listed goes at once, and a load
    /// asked for meanwhile waits for the new account.
    private func beginAccountChange() {
        isChangingAccount = true
        discardPlaybackPreparation()
        invalidateWatchHistory()
    }

    /// The new account is published: a history load asked for during the change starts now.
    private func endAccountChange() {
        isChangingAccount = false
        guard watchHistoryAskedDuringAccountChange else { return }
        watchHistoryAskedDuringAccountChange = false
        Task { await refreshWatchHistory() }
    }

    /// Empties the history and ends the claim of any load or request for more on it.
    private func invalidateWatchHistory() {
        accountHistory = []
        continueWatching = []
        watchHistory = .pending
        watchHistoryContinuation = nil
        watchHistoryGeneration += 1
        watchHistoryList += 1
        watchHistoryFollowed = []
    }

    /// Only after a successful change, never when restoring the saved account at launch.
    private func clearAccountState() {
        memberAccess.reset(viewer: nil)
        listingAccess.removeAll()
        accountGeneration += 1
        loadGeneration += 1
        if case .playlist = homeDestination {
            setHomeDestination(.defaultHome)
        } else {
            invalidateHomePlaylist()
        }
        // An empty query cancels outstanding searches, suggestions and pagination.
        searchCatalog.query = ""
        searchCatalog.search(using: publicBrowseClient)
        searchCatalog.suggest(using: publicBrowseClient)
        if activeVideo != nil { exitPlayback() }
        returnedCard = nil
        activeQueue = []
        phoneQueueIDs = []
        recordedRemoteEvents = []
        #if os(macOS)
        TopShelfPublisher.shared?.clearAccount()
        #endif
        progressByVideoID = [:]
        completedVideoIDs = []
        dismissedRecommendations = []
        pendingFeedback = []
        videoActionError = nil
        savedPlaces = []
        accountPlaces = AccountPlaces()
        watchHistoryReportStatus = .nothingPlayedYet
        for lookup in channelLookups.values { lookup.cancel() }
        channelLookups.removeAll()
        resolvedChannels.removeAll()
        subscribedChannels = []
        subscriptionsShelf = .pending
        likedVideosShelf = .pending
        invalidateWatchHistory()
        playlistsShelf = .pending
        homeRecommendations = .empty(reason: "Sign in to see videos recommended for you.")
        resetRecommendationPaging()
    }

    // MARK: - Shelf Loading (explicit per-shelf Tasks — immune to Swift Release tuple bug)

    /// The channels of the public videos, in the order of `videos`, which lists each video once.
    /// Any copy of a channel's videos in any topic's list (`shelves`) may carry its avatar: the
    /// lists of some topics carry none, and the copy `videos` kept may be one of those.
    nonisolated static func featuredChannels(
        of videos: [YouTubeVideo],
        avatarsFrom shelves: [[YouTubeVideo]],
        limit: Int = 16
    ) -> [YouTubeChannel] {
        var avatars: [String: String] = [:]
        for video in shelves.joined() {
            if let avatar = video.channelAvatarURL, avatars[video.channelID] == nil { avatars[video.channelID] = avatar }
        }
        var seen = Set<String>()
        var list: [YouTubeChannel] = []
        for video in videos {
            guard !video.channelID.isEmpty,
                  !video.channelTitle.isEmpty,
                  seen.insert(video.channelID).inserted
            else { continue }
            list.append(YouTubeChannel(id: video.channelID, title: video.channelTitle, avatarURL: avatars[video.channelID]))
            if list.count >= limit { break }
        }
        return list
    }

    public var allBrowseVideos: [YouTubeVideo] {
        var seen = Set<String>()
        var result: [YouTubeVideo] = []
        for cat in YouTubeBrowseCategory.allCases {
            for video in browseShelves[cat]?.items ?? [] where seen.insert(video.id).inserted {
                result.append(video)
            }
        }
        return result
    }

    public func selectHomeCategory(_ category: YouTubeBrowseCategory?) {
        selectedHomeCategory = category
        if let category, case .failed = browseShelves[category] {
            Task { await retryBrowseCategory(category) }
        }
    }

    public func retryBrowseCategory(_ category: YouTubeBrowseCategory) async {
        debugLog.record(.browse, .retry)
        browseShelves[category] = .pending
        let start = Date()
        do {
            let videos = try await publicBrowseClient.fetchCategoryVideos(category, forceRefresh: true)
            remember(videos)
            browseShelves[category] = videos.isEmpty
                ? .empty(reason: "No videos available in \(category.chipTitle) right now.")
                : .loaded(videos)
            prefetchThumbnails(for: videos)
            rebuildFeaturedChannels()
            await DiagnosticsTrace.shared.recordShelf(
                name: "browse_\(category.rawValue)",
                status: "ok",
                itemCount: videos.count,
                durationMs: Int(Date().timeIntervalSince(start) * 1000)
            )
        } catch {
            browseShelves[category] = .failed(message: error.localizedDescription, retryCount: 1)
            await DiagnosticsTrace.shared.recordShelf(
                name: "browse_\(category.rawValue)",
                status: "failed",
                itemCount: 0,
                error: error.localizedDescription,
                durationMs: Int(Date().timeIntervalSince(start) * 1000)
            )
        }
    }

    private func rebuildFeaturedChannels() {
        featuredChannels = Self.featuredChannels(
            of: allBrowseVideos,
            avatarsFrom: YouTubeBrowseCategory.allCases.map { browseShelves[$0]?.items ?? [] }
        )
    }

    /// Reloads every shelf. `forceRefresh` also refetches the public topics, which are otherwise
    /// served from a few minutes' cache.
    public func refreshAllShelves(forceRefresh: Bool = false) async {
        guard !isChangingAccount else { return }
        loadGeneration += 1
        let gen = loadGeneration
        let asked = pageRequest()
        if activeAccount != nil { homeRecommendations = .pending }
        resetRecommendationPaging()

        await DiagnosticsTrace.shared.recordAccountState(
            signedIn: activeAccount != nil,
            homeDestination: homeDestination.displayTitle
        )
        guard gen == loadGeneration, !isChangingAccount else { return }

        // 1. Home and Library need history even when the viewer never opens its tab.
        let historyTask = Task { await self.refreshWatchHistory() }

        // 2. Always launch public YouTube Home browse shelves via explicit named Tasks
        //    (never `(Enum, Result)` tuples inside `withTaskGroup`, which miscompile under Swift Release `-O`).
        for cat in YouTubeBrowseCategory.allCases {
            if browseShelves[cat]?.items.isEmpty ?? true {
                browseShelves[cat] = .pending
            }
        }
        let newsTask = Task { try await self.publicBrowseClient.fetchCategoryVideos(.news, forceRefresh: forceRefresh) }
        let musicTask = Task { try await self.publicBrowseClient.fetchCategoryVideos(.music, forceRefresh: forceRefresh) }
        let gamingTask = Task { try await self.publicBrowseClient.fetchCategoryVideos(.gaming, forceRefresh: forceRefresh) }
        let learningTask = Task { try await self.publicBrowseClient.fetchCategoryVideos(.learning, forceRefresh: forceRefresh) }
        let sportsTask = Task { try await self.publicBrowseClient.fetchCategoryVideos(.sports, forceRefresh: forceRefresh) }
        let liveTask = Task { try await self.publicBrowseClient.fetchCategoryVideos(.live, forceRefresh: forceRefresh) }

        // 3. Launch personal account shelves when signed in
        var subscriptionsTask: Task<YouTubeTVPage, Error>?
        var playlistsTask: Task<YouTubeTVPage, Error>?
        var likedTask: Task<YouTubeTVPage, Error>?
        var channelsTask: Task<[YouTubeTVChannel], Error>?
        var recommendationsTask: Task<YouTubeTVPage, Error>?

        if activeAccount != nil {
            subscriptionsShelf = .pending
            likedVideosShelf = .pending
            playlistsShelf = .pending
            recommendationsTask = Task { try await self.youTubeTV.homeFeed() }
            subscriptionsTask = Task { try await self.youTubeTV.subscriptions() }
            playlistsTask = Task { try await self.youTubeTV.savedPlaylists() }
            likedTask = Task { try await self.youTubeTV.likedVideos() }
            channelsTask = Task { try await self.youTubeTV.subscribedChannels() }
        } else {
            subscribedChannels = []
            subscriptionsShelf = .empty(reason: "Sign in with your TV code to see your subscriptions.")
            likedVideosShelf = .empty(reason: "Sign in to browse your Liked Videos.")
            playlistsShelf = .empty(reason: "Sign in to access your YouTube playlists.")
            homeRecommendations = .empty(reason: "Sign in to see videos recommended for you.")
        }

        // The playlist Home opens is Home's whole page, so it loads alongside the rest.
        var homePlaylistTask: Task<Void, Never>?
        if case .playlist(let id, _) = homeDestination {
            homePlaylistTask = Task {
                guard gen == self.loadGeneration else { return }
                await self.loadCustomHomePlaylist(id: id)
            }
        }

        // Recommendations are the whole signed-in Home, so they are shown as soon as they
        // arrive, not after the public topics, which only its fallback needs.
        let recommendationsApplied = recommendationsTask.map { task in
            Task { await self.applyRecommendations(task, generation: gen, asked: asked) }
        }

        // Apply each public browse shelf explicitly under its own category key
        await applyBrowseTask(newsTask, category: .news, generation: gen)
        await applyBrowseTask(musicTask, category: .music, generation: gen)
        await applyBrowseTask(gamingTask, category: .gaming, generation: gen)
        await applyBrowseTask(learningTask, category: .learning, generation: gen)
        await applyBrowseTask(sportsTask, category: .sports, generation: gen)
        await applyBrowseTask(liveTask, category: .live, generation: gen)
        guard gen == loadGeneration else { return }
        rebuildFeaturedChannels()

        // Apply personal account shelves if signed in. Each shelf is shown as soon as its own
        // data has arrived, so a slow feed never holds back the others.
        if let subscriptionsTask, let playlistsTask, let likedTask, let channelsTask {
            let plStart = Date()
            do {
                let playlists = try await playlistsTask.value.playlists.compactMap(YouTubeTVMapping.libraryPlaylist)
                guard gen == loadGeneration else { return }
                debugLog.record(.playlists, .succeeded)
                playlistsShelf = playlists.isEmpty
                    ? .empty(reason: "No playlists found on this YouTube account.")
                    : .loaded(playlists)
                await DiagnosticsTrace.shared.recordShelf(
                    name: "playlists",
                    status: "ok",
                    itemCount: playlists.count,
                    durationMs: Int(Date().timeIntervalSince(plStart) * 1000)
                )
            } catch {
                guard gen == loadGeneration else { return }
                debugLog.failed(.playlists, error)
                playlistsShelf = .failed(message: error.localizedDescription, retryCount: 1)
                await DiagnosticsTrace.shared.recordShelf(
                    name: "playlists",
                    status: "failed",
                    itemCount: 0,
                    error: error.localizedDescription,
                    durationMs: Int(Date().timeIntervalSince(plStart) * 1000)
                )
            }

            let likesStart = Date()
            do {
                let likedPage = try await likedTask.value
                guard gen == loadGeneration else { return }
                notePlaces(in: likedPage.videos, from: asked, signedInPage: true)
                let liked = likedPage.videos.map(YouTubeTVMapping.video)
                debugLog.record(.likedVideos, .succeeded)
                likedVideosShelf = liked.isEmpty
                    ? .empty(reason: "No liked videos yet.")
                    : .loaded(liked)
                prefetchThumbnails(for: liked)
                await DiagnosticsTrace.shared.recordShelf(
                    name: "likedVideos",
                    status: "ok",
                    itemCount: liked.count,
                    durationMs: Int(Date().timeIntervalSince(likesStart) * 1000)
                )
            } catch {
                guard gen == loadGeneration else { return }
                debugLog.failed(.likedVideos, error)
                likedVideosShelf = .failed(message: error.localizedDescription, retryCount: 1)
                await DiagnosticsTrace.shared.recordShelf(
                    name: "likedVideos",
                    status: "failed",
                    itemCount: 0,
                    error: error.localizedDescription,
                    durationMs: Int(Date().timeIntervalSince(likesStart) * 1000)
                )
            }

            let subsStart = Date()
            do {
                let channels = try await channelsTask.value
                guard gen == loadGeneration else { return }
                subscribedChannels = channels.map(YouTubeTVMapping.channel)
                let latestPage = try await subscriptionsTask.value
                guard gen == loadGeneration else { return }
                notePlaces(in: latestPage.videos, from: asked, signedInPage: true)
                let latest = latestPage.videos.map(YouTubeTVMapping.video)
                debugLog.record(.subscriptions, .succeeded)
                subscriptionsShelf = latest.isEmpty
                    ? .empty(reason: "No recent uploads from your subscribed channels.")
                    : .loaded(latest)
                prefetchThumbnails(for: latest)
                await DiagnosticsTrace.shared.recordShelf(
                    name: "subscriptions",
                    status: "ok",
                    itemCount: subscriptionsShelf.items.count,
                    durationMs: Int(Date().timeIntervalSince(subsStart) * 1000)
                )
            } catch {
                guard gen == loadGeneration else { return }
                debugLog.failed(.subscriptions, error)
                subscriptionsShelf = .failed(message: error.localizedDescription, retryCount: 1)
                await DiagnosticsTrace.shared.recordShelf(
                    name: "subscriptions",
                    status: "failed",
                    itemCount: 0,
                    error: error.localizedDescription,
                    durationMs: Int(Date().timeIntervalSince(subsStart) * 1000)
                )
            }
        }

        await homePlaylistTask?.value
        await recommendationsApplied?.value
        await historyTask.value
    }

    private func applyRecommendations(_ task: Task<YouTubeTVPage, Error>, generation: Int, asked: PageRequest) async {
        do {
            let page = try await task.value
            guard generation == loadGeneration else { return }
            notePlaces(in: page.videos, from: asked, signedInPage: true)
            debugLog.record(.recommendations, .succeeded)
            homeRecommendations = page.items.isEmpty && page.continuation == nil
                ? .empty(reason: "No recommendations right now.")
                : .loaded([RecommendationFeed(page: page)])
            removeUnavailableFromQueue()
            if recommendedVideos.isEmpty { await loadMoreRecommendations() }
        } catch {
            guard generation == loadGeneration else { return }
            debugLog.failed(.recommendations, error)
            homeRecommendations = .failed(message: error.localizedDescription, retryCount: 1)
        }
    }

    private func applyBrowseTask(
        _ task: Task<[YouTubeVideo], Error>,
        category: YouTubeBrowseCategory,
        generation: Int
    ) async {
        let start = Date()
        do {
            let videos = try await task.value
            guard generation == loadGeneration else { return }
            remember(videos)
            browseShelves[category] = videos.isEmpty
                ? .empty(reason: "No videos available in \(category.chipTitle) right now.")
                : .loaded(videos)
            prefetchThumbnails(for: videos)
            // Not awaited: Home applies the topics that have already arrived in one update, and
            // waiting on the trace between them let each one rebuild the feed in its own frame.
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            Task {
                await DiagnosticsTrace.shared.recordShelf(
                    name: "browse_\(category.rawValue)", status: "ok", itemCount: videos.count, durationMs: ms
                )
            }
        } catch {
            guard generation == loadGeneration else { return }
            browseShelves[category] = .failed(message: error.localizedDescription, retryCount: 1)
            let message = error.localizedDescription
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            Task {
                await DiagnosticsTrace.shared.recordShelf(
                    name: "browse_\(category.rawValue)", status: "failed", itemCount: 0, error: message, durationMs: ms
                )
            }
        }
    }

    public func loadMoreRecommendations(viewerRetry: Bool = false) async {
        guard !isLoadingMoreRecommendations, recommendationPageRetry == nil,
              viewerRetry || !recommendationPagingStopped else { return }
        guard var feed = homeRecommendations.items.first, feed.continuation != nil else { return }
        let gen = loadGeneration
        let isRetry = recommendationPageFailures > 0
        debugLog.record(.recommendationPage, isRetry ? .retry : .started)
        if viewerRetry { pagesWithoutNewRecommendations = 0 }
        if recommendationPageStop == .noNewVideos { recommendationPageStop = nil }
        isLoadingMoreRecommendations = true
        defer { if gen == loadGeneration { isLoadingMoreRecommendations = false } }

        while let continuation = feed.continuation {
            guard !isChangingAccount else {
                recommendationPageDeferred = true
                return
            }
            let asked = pageRequest()
            do {
                let more = try await youTubeTV.loadMore(continuation)
                guard gen == loadGeneration else { return }
                notePlaces(in: more.videos, from: asked)
                let shown = Set(recommendedVideos.map(\.id))
                feed.append(more, after: continuation)
                homeRecommendations = .loaded([feed])
                removeUnavailableFromQueue()
                resetRecommendationPageRetry()
                if recommendedVideos.contains(where: { !shown.contains($0.id) }) {
                    pagesWithoutNewRecommendations = 0
                    break
                }
                // No new card can trigger paging. Count successful pages across network retries.
                pagesWithoutNewRecommendations += 1
                if pagesWithoutNewRecommendations >= 3, feed.continuation != nil {
                    recommendationPageStop = .noNewVideos
                    break
                }
            } catch {
                recommendationPageFailed(error, generation: gen)
                return
            }
        }
        debugLog.record(.recommendationPage, isRetry ? .recovered : .succeeded)
    }

    /// After a network or server error, tries the page again after a delay that doubles from 1 s
    /// with each failure in a row, up to 10 s, and stops paging after the last automatic retry.
    /// A page YouTube rejects stops paging at once. A failure of a feed that has since been
    /// replaced is ignored.
    private func recommendationPageFailed(_ error: Error, generation: Int) {
        guard generation == loadGeneration, !(error is CancellationError) else { return }
        debugLog.failed(.recommendationPage, error)
        recommendationPageFailures += 1
        // Once stopped, a failed Try Again leaves it stopped: the viewer asks again, not a timer.
        guard !recommendationPagingStopped, Self.isTransient(error),
              recommendationPageFailures <= Self.recommendationPageAutomaticRetries else {
            recommendationPageRetry?.cancel()
            recommendationPageRetry = nil
            recommendationPageStop = .failed
            debugLog.record(.recommendationPage, .stopped)
            Task { await DiagnosticsTrace.shared.addNote("recommendations stopped paging") }
            return
        }
        let seconds = recommendationPageFailures > 4 ? 10 : 1 << (recommendationPageFailures - 1)
        recommendationPageRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            self.recommendationPageRetry = nil
            guard generation == self.loadGeneration else { return }
            await self.loadMoreRecommendations()
        }
    }

    /// Whether a failed page may load if asked again: the network or YouTube's servers failed,
    /// rather than YouTube rejecting the request.
    nonisolated static func isTransient(_ error: Error) -> Bool {
        if error is URLError { return true }
        switch error as? YouTubeTVError {
        case .network?:
            return true
        case .requestFailed(let status, _)?:
            guard let status else { return true }
            return status >= 500 || status == 408 || status == 429
        default:
            return false
        }
    }

    private func resetRecommendationPaging() {
        isLoadingMoreRecommendations = false
        recommendationPageDeferred = false
        pagesWithoutNewRecommendations = 0
        resetRecommendationPageRetry()
    }

    /// Each cursor gets its own retry budget, even when the preceding page was hidden.
    private func resetRecommendationPageRetry() {
        recommendationPageFailures = 0
        recommendationPageRetry?.cancel()
        recommendationPageRetry = nil
        recommendationPageStop = nil
    }

    /// Retries only the recommendation request. Home shows its loading state meanwhile and the
    /// fallback again if the request fails.
    public func retryHomeRecommendations() async {
        guard !isChangingAccount, activeAccount != nil, case .failed = homeRecommendations else { return }
        debugLog.record(.recommendations, .retry)
        homeRecommendations = .pending
        let task = Task { try await self.youTubeTV.homeFeed() }
        await applyRecommendations(task, generation: loadGeneration, asked: pageRequest())
    }

    /// Loads the account's watch history from its start. What is already listed stays on screen
    /// meanwhile, and stays if the request fails. A load already running for the account is joined
    /// rather than repeated: selecting History again and the page it rebuilds both ask.
    public func refreshWatchHistory() async {
        guard !isChangingAccount else {
            watchHistoryAskedDuringAccountChange = true
            return
        }
        // Signing out or changing account ends a load's claim on the list (see `watchHistoryGeneration`).
        if let running = watchHistoryRefresh, running.generation == watchHistoryGeneration {
            await running.task.value
            return
        }
        watchHistoryGeneration += 1
        let generation = watchHistoryGeneration
        let task = Task { await self.fetchWatchHistory(generation: generation) }
        watchHistoryRefresh = (generation, task)
        await task.value
        if watchHistoryRefresh?.generation == generation { watchHistoryRefresh = nil }
    }

    private func fetchWatchHistory(generation: Int) async {
        guard generation == watchHistoryGeneration else { return }
        if !watchHistory.hasResult { watchHistory = .pending }
        await refreshSavedPlaces()
        guard generation == watchHistoryGeneration, activeAccount != nil else { return }
        do {
            var asked = pageRequest()
            var page = try await youTubeTV.watchHistory()
            guard generation == watchHistoryGeneration else { return }
            var seen = Set<String>()
            noteHistoryPage(page.videos, from: asked, seen: &seen, signedInPage: true)
            var videos: [YouTubeVideo] = []
            _ = videos.appendUniqueVideos(page.videos.map(YouTubeTVMapping.video))
            // A part can hold nothing this app shows and still lead to more: the list starts at
            // the first part that shows a video, or is empty when the history ends without one.
            var followed = Set<YouTubeTVContinuation>()
            while filterVideos(videos).isEmpty, let next = page.continuation, followed.insert(next).inserted {
                asked = pageRequest()
                page = try await youTubeTV.loadMore(next)
                guard generation == watchHistoryGeneration else { return }
                noteHistoryPage(page.videos, from: asked, seen: &seen)
                _ = videos.appendUniqueVideos(page.videos.map(YouTubeTVMapping.video))
            }
            watchHistoryList += 1
            watchHistoryFollowed = followed
            accountHistory = videos
            debugLog.record(.history, .succeeded)
            showPlaces(historyLoaded: true)
            watchHistoryContinuation = page.continuation.flatMap { followed.contains($0) ? nil : $0 }
            prefetchThumbnails(for: videos)
        } catch {
            debugLog.failed(.history, error)
            await DiagnosticsTrace.shared.addNote("watch history failed")
            // Checked after the await: the account can change during it.
            guard generation == watchHistoryGeneration, !watchHistory.hasResult else { return }
            watchHistory = .failed(message: error.localizedDescription, retryCount: 1)
        }
    }

    /// Adds the next part of the watch history, without repeating a video already listed. The
    /// request belongs to the list on screen when it was made: if a refresh replaces that list
    /// meanwhile, what comes back is dropped, and the new list can ask for its own next part at once.
    public func loadMoreWatchHistory() async {
        let list = watchHistoryList
        guard watchHistoryListLoadingMore != list, var continuation = watchHistoryContinuation else { return }
        watchHistoryListLoadingMore = list
        let retry = failedHistoryPageList == list
        debugLog.record(.historyPage, retry ? .retry : .started)
        defer { if watchHistoryListLoadingMore == list { watchHistoryListLoadingMore = nil } }
        do {
            var seen = Set(accountHistory.map(\.id))
            let listed = Set(watchHistory.items.map(\.id))
            var added: [YouTubeVideo] = []
            var next: YouTubeTVContinuation?
            // Kept with the list only once this attempt has brought its cards: a part that
            // fails further on is asked for again from the same continuation, and the ones
            // followed on the way to it must not end the list then.
            var followed = watchHistoryFollowed
            // As at the start: a part with nothing to show is followed to the next that has.
            while true {
                let asked = pageRequest()
                let more = try await youTubeTV.loadMore(continuation)
                guard list == watchHistoryList else { return }
                followed.insert(continuation)
                noteHistoryPage(more.videos, from: asked, seen: &seen)
                _ = added.appendUniqueVideos(more.videos.map(YouTubeTVMapping.video))
                next = more.continuation.flatMap { followed.contains($0) ? nil : $0 }
                guard filterVideos(added).allSatisfy({ listed.contains($0.id) }), let next else { break }
                continuation = next
            }
            _ = accountHistory.appendUniqueVideos(added)
            showPlaces(historyLoaded: true)
            watchHistoryContinuation = next
            watchHistoryFollowed = followed
            prefetchThumbnails(for: added)
            failedHistoryPageList = nil
            debugLog.record(.historyPage, retry ? .recovered : .succeeded)
        } catch {
            // Focus reaching the end again tries again.
            guard list == watchHistoryList, !(error is CancellationError) else { return }
            failedHistoryPageList = list
            debugLog.failed(.historyPage, error)
            await DiagnosticsTrace.shared.addNote("more watch history failed")
        }
    }

    /// Loads the playlist Home opens. A load already running for it is joined rather than
    /// repeated: launch, the playlist page appearing, and selecting Home again can all ask at once.
    ///
    /// A page can appear before launch knows the account. Never ask as a guest until configured.
    public func loadCustomHomePlaylist(id: String) async {
        guard !isChangingAccount, isConfigured || activeAccount != nil,
              case .playlist(let selected, _) = homeDestination, selected == id else { return }
        if let running = customHomePlaylistLoad, running.id == id {
            await running.task.value
            return
        }
        let token = UUID()
        let task = Task { await self.fetchCustomHomePlaylist(id: id, token: token) }
        customHomePlaylistLoad = (id, token, task)
        await task.value
        if customHomePlaylistLoad?.token == token { customHomePlaylistLoad = nil }
    }

    @ObservationIgnored private var customHomePlaylistLoad: (id: String, token: UUID, task: Task<Void, Never>)?

    private func invalidateHomePlaylist() {
        customHomePlaylistLoad?.task.cancel()
        customHomePlaylistLoad = nil
        customHomePlaylistShelf = .pending
    }

    private func fetchCustomHomePlaylist(id: String, token: UUID) async {
        guard customHomePlaylistLoad?.token == token else { return }
        let retry = if case .failed = customHomePlaylistShelf { true } else { false }
        customHomePlaylistShelf = .pending
        do {
            let items = try await playlistVideos(id: id, retry: retry)
            guard customHomePlaylistLoad?.token == token else { return }
            customHomePlaylistShelf = items.isEmpty
                ? .empty(reason: "This playlist has no playable videos.")
                : .loaded(items)
            prefetchThumbnails(for: items)
        } catch {
            guard customHomePlaylistLoad?.token == token else { return }
            customHomePlaylistShelf = .failed(message: error.localizedDescription, retryCount: 1)
        }
    }

    func playlistVideos(id: String, retry: Bool = false) async throws -> [YouTubeVideo] {
        guard !isChangingAccount else { throw CancellationError() }
        debugLog.record(.playlist, retry ? .retry : .started)
        do {
            let videos = try await fetchPlaylistVideos(id: id)
            debugLog.record(.playlist, retry ? .recovered : .succeeded)
            return videos
        } catch {
            debugLog.failed(.playlist, error)
            throw error
        }
    }

    private func fetchPlaylistVideos(id: String) async throws -> [YouTubeVideo] {
        let asked = pageRequest()
        if activeAccount != nil {
            let page = try await youTubeTV.playlist(id: id)
            guard asked.accountGeneration == accountGeneration else { throw CancellationError() }
            notePlaces(in: page.videos, from: asked)
            return page.videos.map(YouTubeTVMapping.video)
        }
        let items = try await publicBrowseClient.fetchPublicPlaylist(playlistID: id)
        guard asked.accountGeneration == accountGeneration else { throw CancellationError() }
        remember(items)
        return items
    }

    /// A nil key cancels the page load until the client and the visible account agree again.
    func detailKey(for id: String) -> String? {
        isChangingAccount ? nil : "\(accountGeneration):\(id)"
    }

    /// Metadata can be incomplete or refused independently of the related feed and rating.
    func videoContext(for video: YouTubeVideo) async throws -> VideoContext {
        guard !isChangingAccount else { throw CancellationError() }
        let asked = pageRequest()
        let client = youTubeTV
        async let metadata = try? client.videoMetadata(id: video.id)
        async let next = try? client.video(id: video.id)
        let (record, details) = await (metadata, next)
        try Task.checkCancellation()
        guard !isChangingAccount, asked.accountGeneration == accountGeneration else { throw CancellationError() }
        let enriched = YouTubeTVMapping.enriched(video, metadata: record, details: details)
        if !enriched.isLive { numbers.note(enriched.id, durationSeconds: enriched.durationSeconds) }
        let related = details.map { details in
            notePlaces(in: details.related.videos, from: asked)
            let videos = YouTubeTVMapping.videos(details.relatedCards, page: details.related)
            remember(videos)
            return videos.filter { $0.id != video.id }
        }
        let owner = YouTubeTVMapping.owner(metadata: record, details: details)
        if let owner { resolvedChannels[video.id] = owner }
        return VideoContext(video: enriched, owner: owner, rating: details?.rating, relatedVideos: related)
    }

    func channelPage(for channel: YouTubeChannel) async throws -> ChannelPage {
        guard !isChangingAccount else { throw CancellationError() }
        let generation = accountGeneration
        let client = youTubeTV
        async let metadata = try? client.channelMetadata(id: channel.id)
        async let listing = try? client.uploads(id: channel.id)
        let (header, uploads) = await (metadata, listing)
        try Task.checkCancellation()
        guard !isChangingAccount, generation == accountGeneration else { throw CancellationError() }
        let page = YouTubeTVMapping.channelPage(channel, header: header, uploads: uploads)
        remember(page.videos ?? [])
        return page
    }

    func moreUploads(_ continuation: String, for channel: YouTubeChannel) async throws
        -> (videos: [YouTubeVideo], continuation: String?) {
        guard !isChangingAccount else { throw CancellationError() }
        let generation = accountGeneration
        let page = try await youTubeTV.uploads(id: channel.id, continuation: continuation)
        try Task.checkCancellation()
        guard !isChangingAccount, generation == accountGeneration else { throw CancellationError() }
        let videos = YouTubeTVMapping.videos(page.cards, owner: channel)
        remember(videos)
        return (videos, page.continuation)
    }

    /// Signed-in cards often name the channel without its ID. Share one lookup per missing owner.
    func channel(for video: YouTubeVideo) async -> YouTubeChannel? {
        guard !isChangingAccount else { return nil }
        if let channel = video.channel { return channel }
        if let known = resolvedChannels[video.id] { return known }
        if let running = channelLookups[video.id] {
            let result = await running.value
            return running.isCancelled || isChangingAccount ? nil : result
        }
        let client = youTubeTV
        let lookup = Task { () -> YouTubeChannel? in
            let metadata = try? await client.videoMetadata(id: video.id, parts: [.player])
            if Task.isCancelled { return nil }
            if let channel = YouTubeTVMapping.owner(metadata: metadata) { return channel }
            if let owner = try? await client.video(id: video.id).channel, !owner.id.isEmpty, !Task.isCancelled {
                return YouTubeTVMapping.channel(owner)
            }
            return nil
        }
        channelLookups[video.id] = lookup
        let channel = await lookup.value
        guard !lookup.isCancelled else { return nil }
        channelLookups[video.id] = nil
        guard !isChangingAccount else { return nil }
        if let channel { resolvedChannels[video.id] = channel }
        return channel
    }

    @ObservationIgnored private var resolvedChannels: [String: YouTubeChannel] = [:]
    @ObservationIgnored private var channelLookups: [String: Task<YouTubeChannel?, Never>] = [:]

    func videoRating(id: String) async -> YouTubeTVRating {
        guard activeAccount != nil, !isChangingAccount else { return .none }
        let generation = accountGeneration
        guard let details = try? await youTubeTV.video(id: id), generation == accountGeneration, !isChangingAccount else { return .none }
        return details.rating ?? .none
    }

    func rateVideo(id: String, rating: YouTubeTVRating) async throws {
        guard !isChangingAccount else { throw CancellationError() }
        try await youTubeTV.setRating(rating, forVideo: id)
    }

    enum VideoActionError: String, Identifiable {
        case save = "Couldn’t mark this video as watched on this device."
        case unavailable = "YouTube doesn’t offer Not interested for this video."
        case feedback = "YouTube didn’t confirm your feedback. Try again later."
        var id: Self { self }
    }

    /// Capture the viewer and the exact card when the menu opens. The account may
    /// have switched away and back before a command runs or its response arrives.
    struct VideoActions {
        fileprivate let video: YouTubeVideo
        fileprivate let accountID: String?
        fileprivate let generation: Int
        fileprivate let recommendation: YouTubeTVVideo?
        let canMarkWatched: Bool
        var canMarkNotInterested: Bool { recommendation != nil }
    }

    func videoActions(for video: YouTubeVideo, recommended: Bool = false) -> VideoActions {
        let available = !isChangingAccount && !isCompletingSignIn && isAvailable(video.id, access: video.access)
        var card: YouTubeTVVideo?
        if recommended, available, activeAccount != nil, !pendingFeedback.contains(video.id),
           !dismissedRecommendations.contains(video.id), let item = homeRecommendations.items.first?.card(for: video),
           youTubeTV.supportsRecommendationFeedback(for: item) {
            card = item
        }
        return VideoActions(video: video, accountID: activeAccount?.id, generation: accountGeneration,
                            recommendation: card, canMarkWatched: available && !video.isLive && !video.isUpcoming
                                && activeVideo?.id != video.id && !completedVideoIDs.contains(video.id))
    }

    private func isCurrentViewer(_ actions: VideoActions) -> Bool {
        !isChangingAccount && !isCompletingSignIn && actions.generation == accountGeneration
            && actions.accountID == activeAccount?.id
    }

    func markWatched(_ actions: VideoActions) async {
        let video = actions.video
        guard isCurrentViewer(actions), actions.canMarkWatched, videoActions(for: video).canMarkWatched else { return }
        let saved = await progressEngine.markWatchedLocally(accountID: actions.accountID ?? "guest", video: video)
        guard isCurrentViewer(actions) else { return }
        guard saved else { videoActionError = .save; return }
        if preparation?.videoID == video.id { discardPlaybackPreparation() }
        await refreshSavedPlaces()
    }

    func markNotInterested(_ actions: VideoActions) async {
        guard isCurrentViewer(actions), let accountID = actions.accountID, let card = actions.recommendation,
              !dismissedRecommendations.contains(card.id), homeRecommendations.items.first?.card(for: actions.video) == card,
              isAvailable(card.id, access: actions.video.access),
              pendingFeedback.insert(card.id).inserted else { return }
        defer { if accountGeneration == actions.generation { pendingFeedback.remove(card.id) } }
        do {
            let processed = try await youTubeTV.markNotInterested(in: card, accountID: accountID)
            guard isCurrentViewer(actions) else { return }
            guard processed else { videoActionError = .unavailable; return }
            dismissedRecommendations.insert(card.id)
            if preparation?.videoID == card.id, activeVideo == nil { discardPlaybackPreparation() }
            removeUnavailableFromQueue()
            recommendationFiltersChanged()
        } catch {
            if isCurrentViewer(actions) { videoActionError = .feedback }
        }
    }

    public func prefetchThumbnails(for videos: [YouTubeVideo]) {
        // Do not request artwork or trigger eligibility checks for hidden listings.
        let urls = videos.lazy.filter { $0.access == nil && self.listingAccess[$0.id] == nil }
            .prefix(12).compactMap { $0.thumbnailURL.flatMap(URL.init(string:)) }
        let batch = Array(urls)
        Task { await ImagePipeline.shared.prefetch(urls: batch, maxPixelSize: ArtworkSize.thumbnail) }
    }

    // MARK: - Playback Lifecycle

    /// Cards and details share one limit. Focus changes replace the pending
    /// request, so a fast scroll never queues work for cards already passed.
    /// Play and the single autoplay successor do not wait for this timer.
    func prepareAfterDwell(_ video: YouTubeVideo) async {
        guard !Task.isCancelled, activeVideo == nil, !video.isLive, video.durationSeconds > 0 else { return }
        // Dismissing the player restores focus to its card. Reopening it would
        // spend the next preparation on the video the viewer just left.
        if let returnedCard, returnedCard.id == video.id, .now < returnedCard.until {
            pendingBrowseFocus = nil
            return
        }
        let focus = UUID()
        pendingBrowseFocus = focus
        let earliest = max(ContinuousClock.now.advanced(by: .milliseconds(500)), nextBrowsePreparation)
        do { try await Task.sleep(until: earliest, clock: .continuous) } catch { return }
        guard pendingBrowseFocus == focus, !Task.isCancelled, activeVideo == nil,
              !isChangingAccount, !isCompletingSignIn else { return }
        pendingBrowseFocus = nil
        returnedCard = nil
        nextBrowsePreparation = .now.advanced(by: Self.browsePreparationInterval)
        await prepareWhileFocused(video)
    }

    /// Bound the work to the focused card or Details page. A focus task can finish after
    /// another one took its place, or after Play took ownership of the paused player.
    func prepareWhileFocused(_ video: YouTubeVideo, start: Double? = nil) async {
        guard !Task.isCancelled, activeVideo == nil else { return }
        let owner = UUID()
        guard beginPreparation(video, owner: owner, start: start) else { return }
        try? await Task.sleep(for: .seconds(PlaybackPreparation.lifetime))
        if preparation?.owner == owner { preparation = nil }
    }

    @discardableResult
    private func beginPreparation(_ video: YouTubeVideo, owner: UUID, start: Double? = nil) -> Bool {
        guard !video.isLive, video.durationSeconds > 0, !isChangingAccount, !isCompletingSignIn,
              isAvailable(video.id, access: video.access),
              nativePlaybackEngine is AVPlayerPlaybackEngine else { return false }
        preparation = PlaybackPreparation(
            video: video, accountID: activeAccount?.id, accountGeneration: accountGeneration, owner: owner,
            resolver: streamResolver, progress: progressEngine,
            accountPlace: activeAccount == nil ? nil : accountPlaces[video.id],
            explicitStart: start, displayedProgress: progressByVideoID[video.id], allowHDR: allowHDR, raisesVolume: raisesVolume,
            levelsVoices: { [weak self] in self?.levelsVoices(of: $0, video) ?? false }
        )
        ProfileTrace.event("preparing")
        return true
    }

    func discardPlaybackPreparation() {
        pendingBrowseFocus = nil
        preparation = nil
        queueExpiry?.cancel()
        queueExpiry = nil
        renewQueueNearEnd = false
    }

    private func takePreparation(for video: YouTubeVideo) -> PlaybackPreparation? {
        claimedPreparation?.source.cancel()
        defer { discardPlaybackPreparation() }
        guard let preparation, preparation.videoID == video.id,
              preparation.accountID == activeAccount?.id, preparation.accountGeneration == accountGeneration,
              !isCompletingSignIn, !preparation.failedBeforePlay else { return nil }
        preparation.claim()
        claimedPreparation = preparation
        return preparation
    }

    func recheckPauseRequested() -> Bool {
        handoffHeadphones.recheckRoute()
        return pauseRequested
    }

    private func routeInterrupted() {
        // A queued EOF can replace the engine's paused snapshot. Keep the veto through the countdown.
        pauseRequested = true
        guard playbackStage == .load, !isResolvingPlayback else { return }
        // A loss queued during activation can predate the new engine's observer. Let the engine
        // own normal headphone return if it received the same event.
        Task { [weak self, playbackAttempt] in
            guard let self, self.playbackAttempt == playbackAttempt, pauseRequested,
                  activeVideo != nil, playerSnapshot.phase != .paused else { return }
            playbackEngine.pause()
        }
    }

    private func setPlayingVideo(_ video: YouTubeVideo) {
        activeVideo = video
        // Details or playback can reveal a Short. Keep its position for Next and filter it on advance.
        for index in activeQueue.indices where activeQueue[index].id == video.id {
            activeQueue[index] = video
        }
    }

    // Paging can reveal a restriction after Details opens. Preserve the current video.
    // A phone request can override Hide Movies, but cannot grant membership.
    private func removeUnavailableFromQueue(prepareReplacement: Bool = true) {
        guard !activeQueue.isEmpty else { return }
        var excluded = isRecommendationQueue ? dismissedRecommendations : []
        if isRecommendationQueue && hideMovies { excluded.formUnion(homeRecommendations.items.first?.movieIDs ?? []) }
        let remaining = activeQueue.filter { video in
            video.id == activeVideo?.id || (isAvailable(video.id, access: video.access)
                && (!excluded.contains(video.id) || phoneQueueIDs.contains(video.id)))
        }
        guard remaining.count != activeQueue.count else { return }
        activeQueue = remaining
        if prepareReplacement, playbackStage == .playback { prepareNextInQueue() }
    }

    public func startPlayback(video: YouTubeVideo, queue: [YouTubeVideo] = [], explicitStartPosition: Double? = nil) {
        startPlayback(video: video, queue: .videos(queue), explicitStartPosition: explicitStartPosition)
    }

    func startPlayback(video: YouTubeVideo, queue: PlaybackQueue, explicitStartPosition: Double? = nil,
                       retry: PlaybackRetry? = nil) {
        guard !isChangingAccount, isAvailable(video.id, access: video.access) else { return }
        let video = numbers.filled(video)
        let retryQuality = retry == nil ? nil : chosenQualityLabel ?? playerSnapshot.selectedQualityLabel
        let retryAudio = retryQuality == nil ? nil : lastSelectedAudio
        let retryPaused = retryQuality != nil && (recheckPauseRequested() || playerSnapshot.phase == .paused)
        awaitingSessionFrame = true
        playStartedAt = CACurrentMediaTime()
        ProfileTrace.event("play")
        startupRecovery = nil
        if retry != nil { discardPlaybackPreparation() }
        let prepared = takePreparation(for: video)
        installingPreparedPlayer = activeVideo == nil && prepared?.readyToPlay == true
        pauseRequested = retryPaused
        if activeVideo == nil {
            playbackOriginID = video.id
            handoffHeadphones.startPauseOnly { [weak self] in self?.routeInterrupted() }
        }
        playerControls?.cancelScrub()
        playerControls?.sourceChanged()
        // Stop can itself emit a snapshot. Retire the old callbacks before changing the video
        // and keep its last position even if resolving the replacement fails.
        let previous = isResolvingPlayback ? nil : activeStream.map {
            (playerSnapshot.positionSeconds, max(playerSnapshot.durationSeconds, $0.durationSeconds))
        }
        activePlaybackCPN = LoungeWire.makeCPN()
        if previous != nil { playbackEngine.stop() }
        playbackAttempt = UUID()
        playbackStage = .resolve
        debugLog.record(.resolve, .started, attempt: playbackAttempt)
        playerSnapshot = PlaybackSnapshot()
        // Until a new item publishes its own snapshot, another Retry must retain the
        // viewer's choice even if this attempt never gets a response.
        playerSnapshot.selectedQualityLabel = retryQuality
        if retryQuality != nil { playerSnapshot.positionSeconds = explicitStartPosition ?? 0 }
        lastSelectedAudio = retryAudio
        if retry == nil { loudness = nil }
        stopLoudnessScan()
        #if os(macOS)
        voices = nil
        #endif
        linkedVideoID = nil
        refreshDisplayOutput()
        playbackOptions = nil
        switch queue {
        case .videos(let videos, let listID):
            activeQueue = videos
            loungeListID = listID
            isRecommendationQueue = false
            phoneQueueIDs = []
        case .recommended(let videos):
            activeQueue = videos
            loungeListID = nil
            isRecommendationQueue = true
            phoneQueueIDs = []
        case .current: break
        }
        activeQueue = activeQueue.sharingAccess().filter { $0.id == video.id || isVisible($0) }.map(numbers.filled)
        setPlayingVideo(video)
        removeUnavailableFromQueue()
        activeStream = nil
        chosenQualityLabel = nil
        activeSponsorSegments = []
        skippedSponsorSegmentIDs = []
        lastSponsorSkip = nil
        playerError = nil
        isResolvingPlayback = true
        lastPublishedLoungeVideoID = nil
        lastPublishedLoungePhase = nil
        lastLoungeTickBroadcastAt = .distantPast
        pendingLoungeSeekSeconds = nil

        if sponsorBlockEnabled {
            let targetID = video.id
            let categories = sponsorBlockCategories
            Task {
                let segments = await sponsorBlockClient.fetchSegments(videoID: targetID, categories: categories)
                guard activeVideo?.id == targetID else { return }
                activeSponsorSegments = segments
            }
        }

        let cpn = activePlaybackCPN
        let generation = accountGeneration
        Task {
            let accountID = activeAccount?.id ?? "guest"
            /// Whether this start is still the one in hand, asked after each wait. Not when the
            /// video was left, or started again: the newer start's seek and player are its own,
            /// and an older one that went on took the seek and loaded over it. When the account
            /// changed, the video starts again for the one now in use, from its place and under
            /// its name: the player takes a video only for the account it was started for.
            @MainActor func isStillThisStart() -> Bool {
                guard activeVideo?.id == video.id, activePlaybackCPN == cpn else { return false }
                // Kit can already be serving the new viewer before the UI publishes it.
                guard !isChangingAccount else {
                    exitPlayback()
                    return false
                }
                guard generation == accountGeneration else {
                    startPlayback(video: video, queue: .current, explicitStartPosition: explicitStartPosition)
                    return false
                }
                return true
            }
            // Read before anything is waited for: after that the places may be another account's.
            let accountPlace = activeAccount == nil ? nil : accountPlaces[video.id]
            if retry != nil {
                guard isStillThisStart() else { return }
                await streamResolver.invalidateCache(videoID: video.id)
                guard isStillThisStart() else { return }
            }
            if let (position, duration) = previous {
                await progressEngine.endSession(position: position, duration: duration, reason: "transition")
                guard isStillThisStart() else { return }
            }
            let savedPlace = explicitStartPosition == nil
                ? await progressEngine.resumeRecord(accountID: accountID, videoID: video.id)
                : nil
            @MainActor func startupPosition() -> Double {
                guard !isCompletingSignIn else { return 0 }
                return pendingLoungeSeekSeconds ?? explicitStartPosition ?? ResumePoint.seconds(
                    local: savedPlace, account: accountPlace, duration: video.durationSeconds
                )
            }

            // Resolution may be shared with a warm-up or another play. Keep this caller's report
            // until the same attempt check that protects the player and the private failure log.
            let failure = Mutex<YouTubeTVPlaybackFailure?>(nil)
            do {
                let resolving = CACurrentMediaTime()
                let candidate = try await prepared?.source.value
                guard isStillThisStart() else { return }
                var source = candidate?.isCurrent() == true && prepared?.accountID == activeAccount?.id
                    && !isChangingAccount && !isCompletingSignIn ? candidate : nil
                var resolved: ResolvedStream
                var options: ResolvedStream.PlaybackOptions
                if let source {
                    resolved = source.resolved
                    options = source.options
                } else {
                    installingPreparedPlayer = false
                    resolved = try await streamResolver.resolve(
                        videoID: video.id, allowHDR: allowHDR, startingAt: startupPosition()
                    ) { report in
                        failure.withLock { $0 = report }
                    }
                    guard isStillThisStart() else { return }
                    // After a failure, AVPlayer plays a quiet video too.
                    options = await resolved.playbackOptions(raisesVolume: raisesVolume && retry == nil,
                                                            levelsVoices: levelsVoices(of: resolved, video) && retry == nil)
                }
                guard isStillThisStart() else { return }
                // An expired playlist can still have valid SDR variants. Renew a failed read
                // once, on Play only. A known HDR-only source never enters this recovery path.
                if !allowHDR, options.needsSDRRefresh, retry == nil, streamResolver.supportsDeliveryRecovery {
                    source = nil
                    installingPreparedPlayer = false
                    await streamResolver.invalidateCache(videoID: video.id)
                    guard isStillThisStart() else { return }
                    resolved = try await streamResolver.resolve(
                        videoID: video.id, allowHDR: allowHDR, startingAt: startupPosition()
                    ) { report in
                        failure.withLock { $0 = report }
                    }
                    guard isStillThisStart() else { return }
                    options = await resolved.playbackOptions(raisesVolume: raisesVolume, levelsVoices: levelsVoices(of: resolved, video))
                    guard isStillThisStart() else { return }
                }
                let resolveMs = Int((CACurrentMediaTime() - resolving) * 1000)
                if allowHDR || !options.needsSDRRefresh {
                    playbackStage = .selectFormat
                    debugLog.record(.selectFormat, .started, attempt: playbackAttempt)
                }
                // The newer of the place saved here and the one YouTube has for the account,
                // weighed against the stream's length now that it is known.
                let resumePos = explicitStartPosition ?? ResumePoint.seconds(
                    local: savedPlace,
                    account: accountPlace,
                    duration: video.durationSeconds,
                    streamDuration: resolved.durationSeconds
                )
                var streamToPlay = try options.stream(allowHDR: allowHDR)
                if let retryQuality, let selected = streamToPlay.selectingQuality(retryQuality, replacingUnavailable: true) {
                    streamToPlay = selected
                    chosenQualityLabel = selected.primaryFormat.qualityID
                }
                playbackOptions = options
                activeStream = streamToPlay
                lastResolveMs = resolveMs
                ProfileTrace.event("resolved", ["ms": resolveMs])

                // The playback response already has the player metadata. Never wait for a second
                // lookup before starting an unknown video from a link or phone.
                let named = YouTubeTVMapping.enriched(activeVideo ?? video, metadata: resolved.metadata)
                setPlayingVideo(named)
                let duration = max(resolved.durationSeconds, named.durationSeconds)
                if !named.isLive { numbers.note(named.id, durationSeconds: duration) }

                let effectiveStart: Double
                if let pendingSeek = pendingLoungeSeekSeconds {
                    effectiveStart = pendingSeek
                    pendingLoungeSeekSeconds = nil
                } else if linkedVideoID == video.id {
                    effectiveStart = WatchLink.startPosition(resumePos, duration: duration)
                } else if explicitStartPosition == nil, retry == nil, !video.isLive {
                    effectiveStart = streamToPlay.automaticResumePosition(resumePos)
                } else {
                    effectiveStart = resumePos
                }

                let sessionNote: StaticString = source == nil ? "beginning playback session" : "beginning prepared playback session"
                Task { await DiagnosticsTrace.shared.addNote(sessionNote) }
                await progressEngine.beginSession(
                    accountID: accountID,
                    video: named,
                    startPosition: effectiveStart,
                    duration: duration,
                    discardIfUnplayed: true
                )
                // The session's start is another wait.
                guard isStillThisStart() else { return }
                // A seek from the phone during that wait came after the one above was taken, and
                // is for this video all the same. The session starts there too: nothing played
                // from the place it was begun at, and the stretch between was reported as watched.
                var startPosition = effectiveStart
                while let seek = pendingLoungeSeekSeconds {
                    pendingLoungeSeekSeconds = nil
                    startPosition = seek
                    await progressEngine.moveSessionStart(to: seek)
                    guard isStillThisStart() else { return }
                }
                isAwaitingSeekLanding = false
                let matched = source != nil && prepared?.matches(streamToPlay, startPosition: startPosition) == true
                    && prepared?.accountID == activeAccount?.id && !isChangingAccount && !isCompletingSignIn
                let warmedMPV = matched && prepared?.alternate?.canPromote == true ? prepared?.alternate : nil
                let rate = alternatePlaybackEngine?.snapshot.rate ?? 1
                if let warmedMPV { alternatePlaybackEngine = warmedMPV }
                selectPlaybackBackend(for: streamToPlay)
                let mpv = playbackEngine is MPVPlaybackEngine
                Task { [allowHDR] in
                    await DiagnosticsTrace.shared.recordBackend(mpv: mpv, format: streamToPlay.primaryFormat, allowHDR: allowHDR)
                }
                notePlayerLoad()
                let signedPair = streamToPlay.selectedPrimedFiles?.signedIn == true
                if !video.isLive, streamResolver.supportsDeliveryRecovery, streamToPlay.primaryFormat.url.host == "127.0.0.1",
                   retry == nil || (retry == .refreshPair && signedPair) {
                    let next: PlaybackRetry = retry == nil && signedPair ? .refreshPair : .last
                    startupRecovery = (playbackAttempt, generation, startPosition, next)
                }
                if let warmedMPV {
                    ProfileTrace.event("adopt")
                    #if os(macOS)
                    voices = prepared?.voices
                    warmedMPV.voices = voices?.leveler
                    #endif
                    warmedMPV.promote(title: named.title, channel: named.channelTitle, rate: rate,
                                      shouldStartPaused: recheckPauseRequested)
                } else {
                    if let native = playbackEngine as? AVPlayerPlaybackEngine {
                        native.audioFallbackLanguages = streamToPlay.audioFallbackLanguages
                        native.nextPreparedPlayer = matched ? prepared?.native : nil
                        native.nextQualityLabel = streamToPlay.primaryFormat.isHLS ? retryQuality : nil
                        native.nextAudioLanguage = retryAudio?.languageCode
                    }
                    (playbackEngine as? MPVPlaybackEngine)?.setSeparateAudio(
                        streamToPlay.separateAudio, preferredLanguage: retryAudio?.languageCode, primedFiles: streamToPlay.selectedPrimedFiles
                    )
                    #if os(macOS)
                    if levelsVoices(of: resolved, video) { startVoices(in: streamToPlay, at: startPosition) }
                    #endif
                    playbackEngine.load(
                        url: streamToPlay.primaryFormat.url,
                        headers: streamToPlay.primaryFormat.headers,
                        startPosition: startPosition,
                        title: named.title,
                        channel: named.channelTitle,
                        // A playlist's top step is not what plays; its own qualities replace this once read.
                        qualityLabel: streamToPlay.primaryFormat.isHLS ? "Auto" : (streamToPlay.primaryFormat.menuLabel ?? streamToPlay.primaryFormat.qualityLabel),
                        asset: streamToPlay.playbackAsset,
                        shouldStartPaused: recheckPauseRequested
                    )
                }
                if pauseRequested, playerSnapshot.phase != .paused { playbackEngine.pause() }
                isResolvingPlayback = false
                installingPreparedPlayer = false
                playbackEngine.setSidecarCaptionTracks(resolved.captions)
                if playbackStage == .playback { prepareNextInQueue() }
            } catch {
                guard isStillThisStart() else { return }
                // A resolution that failed while Play was waiting is this attempt's result.
                // Retrying here would silently spend a second full network deadline.
                let preparedFailure = error as? PlaybackPreparation.ResolutionFailure
                let error = preparedFailure?.original ?? error
                if error is CancellationError || Task.isCancelled {
                    exitPlayback()
                    return
                }
                isResolvingPlayback = false
                installingPreparedPlayer = false
                let reason = playbackStage == .selectFormat ? .noSDR : LocalDebugLog.resolutionResult(error)
                debugLog.playbackFailed(playbackStage, reason, attempt: playbackAttempt, videoID: video.id,
                                        resolution: preparedFailure?.report ?? failure.withLock { $0 })
                playerError = error.localizedDescription
                ProfileTrace.event("playError")
                await loungeReceiver.postNowPlaying(.idle)
                await DiagnosticsTrace.shared.addNote("no stream")
            }
        }
    }

    /// Uses the native player where possible and a codec-capable alternate backend only where
    /// the selected stream needs VP9/AV1. This is app policy, not a library assumption.
    private func selectPlaybackBackend(for stream: ResolvedStream) {
        let previous = playbackEngine
        let needsAlternate = stream.needsAlternateBackend
        if needsAlternate, let alternate = alternatePlaybackEngine {
            playbackEngine = alternate
        } else if needsAlternate {
            // The alternate backend is installed at app composition time when MPVKit is present.
            if let alternate = Self.makeAlternatePlaybackEngine() {
                alternatePlaybackEngine = alternate
                playbackEngine = alternate
            }
        } else {
            playbackEngine = nativePlaybackEngine
        }
        applyLoudness(of: stream)
        if previous !== playbackEngine {
            previous.onSnapshotChange = nil
            previous.onFirstFrame = nil
            previous.onDidSeek = nil
            previous.onHeadphoneResume = nil
            if !isResolvingPlayback { previous.stop() }
        }
        configurePlaybackCallbacks()
    }

    private func applyLoudness(of stream: ResolvedStream) {
        // Copies of one track are numbered, so another list can give the same name to another copy.
        let known = loudness?.tracks.map(\.name), new = stream.loudness.tracks.map(\.name)
        if known == nil || known != [] && new != [] && known != new {
            var measured = stream.loudness
            for track in measured.tracks {
                if let result = loudnessMemory.result(video: stream.videoID, track: track) { measured.add(result, to: track) }
            }
            loudness = measured
        }
        updateVolume()
    }

    private func updateVolume(gliding: Bool = false) {
        var playing = levelsVolume ? loudness ?? AudioLoudness() : AudioLoudness()
        if let format = activeStream?.primaryFormat { playing = playing.playing(format) }
        playbackEngine.setLoudness(playing, gliding: gliding)
    }

    private var networkWasSlowAt: Date?
    private var raisesVolume: Bool {
        #if os(macOS)
        // AVPlayer follows a slow network better.
        levelsVolume && (networkWasSlowAt.map { $0.timeIntervalSinceNow < -600 } ?? true)
        #else
        false
        #endif
    }

    /// YouTube gives no peak, which a raise without a limiter needs, and no loudness for some videos.
    private func measureLoudness(_ snap: PlaybackSnapshot) {
        guard !isResolvingPlayback, let video = activeVideo, !video.isLive, let stream = activeStream, let loudness,
              let track = playbackEngine.playingLoudness, loudness.isWorthMeasuring(track, limited: playbackEngine.limitsPeaks) else {
            loudnessScan?.scan.setAllowed(false)
            return
        }
        // Without a limiter, a raise needs the peak, which a scan for the loudness alone doesn't give.
        if loudnessScan?.track != track || !playbackEngine.limitsPeaks && loudnessScan?.scan.isWhole == false {
            stopLoudnessScan()
            guard let source = stream.audioSource(track.name) else { return }
            loudnessScan = (track, LoudnessScan(source, isWhole: !playbackEngine.limitsPeaks) { [weak self] result in
                guard let self, let result else { return }
                loudnessMemory.save(result, video: stream.videoID, track: track)
                self.loudness?.add(result, to: track)
                updateVolume(gliding: true)
            })
        }
        loudnessScan?.scan.setAllowed([.playing, .paused].contains(snap.phase) && !snap.isSeeking && playbackEngine.hasSpareBuffer)
    }

    #if os(macOS)
    private func startVoices(in stream: ResolvedStream, at position: Double) {
        guard let mpv = playbackEngine as? MPVPlaybackEngine else { return }
        voices = VoiceFeed(stream, track: mpv.separateAudioChoice?.label, from: position)
        mpv.voices = voices?.leveler
    }

    private func followVoices(_ snap: PlaybackSnapshot) {
        guard let mpv = playbackEngine as? MPVPlaybackEngine else {
            voices = nil
            return
        }
        if levelsVoices == true, let stream = activeStream {
            if let track = snap.audioTracks.first(where: { $0.id == snap.selectedAudioTrackID })?.label, track != voices?.track {
                voices = VoiceFeed(stream, track: track, from: snap.positionSeconds)
            }
            voices?.follow(snap.positionSeconds)
        } else {
            voices = nil
        }
        if mpv.voices !== voices?.leveler { mpv.voices = voices?.leveler }
    }
    #endif

    private func stopLoudnessScan() {
        loudnessScan?.scan.cancel()
        loudnessScan = nil
    }

    private static func makeAlternatePlaybackEngine() -> PlaybackEngine? { MPVPlaybackEngine() }

    /// Keep the current player, watch session and controls alive while replacing an expired
    /// delivery. The user can still pause, seek, change quality again or leave the video.
    private func renewQuality(_ label: String?, cpn: String, generation: Int) async -> Bool {
        guard let video = activeVideo, let native = playbackEngine as? AVPlayerPlaybackEngine,
              streamResolver.supportsDeliveryRecovery else { return false }
        let hdr = allowHDR
        func current() -> Bool {
            !Task.isCancelled && activePlaybackCPN == cpn && accountGeneration == generation &&
                !isChangingAccount && !isResolvingPlayback && playbackEngine === native && allowHDR == hdr
        }
        guard current() else { return false }
        await streamResolver.invalidateCache(videoID: video.id)
        guard current(), let resolved = try? await streamResolver.resolve(
            videoID: video.id, allowHDR: hdr, startingAt: isCompletingSignIn ? 0 : playerSnapshot.positionSeconds,
            onFailure: { _ in }
        ),
              current(), resolved.videoID == video.id else { return false }
        let options = await resolved.playbackOptions()
        guard current(), var stream = try? options.stream(allowHDR: hdr) else { return false }
        if stream.primaryFormat.isHLS {
            guard await native.installRenewedQuality(stream, label: label, stillCurrent: current) else { return false }
            playbackOptions = options
            activeStream = stream
            applyLoudness(of: stream)
            native.setSidecarCaptionTracks(stream.captions)
        } else {
            // A fresh response can provide individual files in place of the expired master.
            if let label {
                guard let selected = stream.selectingQuality(label, replacingUnavailable: native.needsQualityReplacement)
                else { return false }
                stream = selected
            }
            let previous = playerSnapshot
            let language = lastSelectedAudio?.languageCode
            playbackOptions = options
            activeStream = stream
            chosenQualityLabel = label == nil ? nil : stream.primaryFormat.qualityID
            selectPlaybackBackend(for: stream)
            if let mpv = playbackEngine as? MPVPlaybackEngine {
                mpv.setSeparateAudio(stream.separateAudio, preferredLanguage: language, primedFiles: stream.selectedPrimedFiles)
            }
            reload(stream.primaryFormat, video: video, previous: previous, asset: stream.playbackAsset)
            playbackEngine.setRate(previous.rate)
        }
        return true
    }

    /// The Quality menu for a video played one file at a time, best first: one entry per
    /// picture, each the file the backend in use plays best. Empty for an adaptive stream,
    /// whose player lists its own qualities.
    public var qualityChoices: [PlaybackFormat] {
        guard let stream = activeStream, !stream.primaryFormat.isHLS else { return [] }
        return PlaybackFormat.menuChoices(
            [stream.primaryFormat] + stream.alternateFormats,
            alternateBackend: playbackEngine is MPVPlaybackEngine,
            hdrCapable: true // The session's formats were filtered at load time.
        )
    }

    /// Plays the menu entry `label` from where the video is, or the best one for Auto (nil).
    public func switchQuality(label: String?) {
        let choices = qualityChoices
        guard !choices.isEmpty, label != chosenQualityLabel, let video = activeVideo,
              let format = label.map({ label in choices.first { $0.qualityID == label } }) ?? choices.first
        else { return }
        let previous = playerSnapshot
        chosenQualityLabel = label
        guard choices.count > 1, format.menuLabel != previous.activeQualityLabel else { return }
        reload(format, video: video, previous: previous, asset: nil)
    }

    /// In Auto, a video the network is too slow for goes on in a clearly lower bit rate.
    private func playLighter() {
        guard chosenQualityLabel == nil, let video = activeVideo else { return }
        networkWasSlowAt = Date()
        discardPlaybackPreparation()
        let previous = playerSnapshot, choices = qualityChoices
        guard let current = choices.first(where: { $0.menuLabel == previous.activeQualityLabel })?.bitrate,
              let lighter = choices.first(where: { $0.bitrate.map { $0 * 5 <= current * 3 } ?? false }) else { return }
        reload(lighter, video: video, previous: previous, asset: nil)
    }

    private func notePlayerLoad() {
        playbackStage = .load
        notedPlayerFailure = false
        debugLog.record(.load, .started, attempt: playbackAttempt)
    }

    private func reload(_ format: PlaybackFormat, video: YouTubeVideo, previous: PlaybackSnapshot, asset: AVURLAsset?) {
        playStartedAt = CACurrentMediaTime()
        playerControls?.sourceChanged()
        let mpv = playbackEngine is MPVPlaybackEngine
        Task { [allowHDR] in await DiagnosticsTrace.shared.recordBackend(mpv: mpv, format: format, allowHDR: allowHDR) }
        playbackAttempt = UUID()
        notePlayerLoad()
        playbackEngine.load(
            url: format.url,
            headers: format.headers,
            startPosition: previous.positionSeconds,
            title: video.title,
            channel: video.channelTitle,
            qualityLabel: format.isHLS ? "Auto" : (format.menuLabel ?? format.qualityLabel),
            asset: asset,
            shouldStartPaused: { recheckPauseRequested() || previous.phase == .paused }
        )
        playbackEngine.setSidecarCaptionTracks(activeStream?.captions ?? [])
        if let captions = previous.selectedCaptionTrackID {
            playbackEngine.selectCaptionTrack(id: captions)
        }
    }

    public func seekPlayback(to targetSeconds: Double) {
        playerControls?.cancelScrub()
        let from = playerSnapshot.positionSeconds
        let dur = max(playerSnapshot.durationSeconds, activeStream?.durationSeconds ?? activeVideo?.durationSeconds ?? 0)
        let clamped = max(0, dur > 0 ? min(dur, targetSeconds) : targetSeconds)
        startupRecovery?.position = clamped
        ProfileTrace.event("seek", ["from": from, "to": clamped])
        let beforeFirstFrame = awaitingSessionFrame
        playbackEngine.seek(to: clamped)
        Task {
            if beforeFirstFrame {
                await progressEngine.moveSessionStart(to: clamped)
                return
            }
            await progressEngine.recordSeek(from: from, to: clamped, duration: dur)
            await refreshContinueWatchingOnly()
        }
    }

    public func resumePlayback() {
        pauseRequested = false
        playbackEngine.play()
    }

    public func pausePlayback() {
        if playbackStage == .load { pauseRequested = true }
        let pos = playerSnapshot.positionSeconds
        let dur = max(playerSnapshot.durationSeconds, activeStream?.durationSeconds ?? activeVideo?.durationSeconds ?? 0)
        playbackEngine.pause()
        guard !awaitingSessionFrame else { return }
        Task {
            await progressEngine.recordPause(position: pos, duration: dur)
            await refreshContinueWatchingOnly()
        }
    }

    public func setPlaybackRate(_ rate: Float) {
        playbackEngine.setRate(rate)
        let snap = currentLoungeSnapshot()
        Task {
            await loungeReceiver.postPlaybackSpeedChanged(rate)
            if !snap.isIdle {
                await loungeReceiver.postStateChange(snap)
            }
        }
    }

    public func exitPlayback() {
        if let playbackOriginID {
            returnedCard = (playbackOriginID, .now.advanced(by: Self.browsePreparationInterval))
            self.playbackOriginID = nil
        }
        awaitingSessionFrame = false
        claimedPreparation?.source.cancel()
        discardPlaybackPreparation()
        startupRecovery = nil
        installingPreparedPlayer = false
        playStartedAt = nil
        // Capture the playhead before stopping the engine resets it.
        let pos = playerSnapshot.positionSeconds
        let dur = max(playerSnapshot.durationSeconds, activeStream?.durationSeconds ?? activeVideo?.durationSeconds ?? 0)
        activePlaybackCPN = LoungeWire.makeCPN()
        handoffHeadphones.stop()
        playbackEngine.stop()
        stopLoudnessScan()
        #if os(macOS)
        voices = nil
        #endif
        playerSnapshot = PlaybackSnapshot()
        lastSelectedAudio = nil
        activeVideo = nil
        activeQueue = []
        isRecommendationQueue = false
        phoneQueueIDs = []
        activeStream = nil
        playbackOptions = nil
        activeSponsorSegments = []
        playerControls?.sourceChanged()
        skippedSponsorSegmentIDs = []
        playerError = nil
        isResolvingPlayback = false
        loungeListID = nil
        lastPublishedLoungeVideoID = nil
        lastPublishedLoungePhase = nil
        pendingLoungeSeekSeconds = nil

        Task { await loungeReceiver.postNowPlaying(.idle) }
        Task {
            await progressEngine.endSession(position: pos, duration: dur, reason: "exit")
            await refreshContinueWatchingOnly()
        }
    }

    /// Starts again after a failed stream, with a fresh resolution and AVFoundation loader.
    public func retryPlayback(explicitStartPosition: Double? = nil) {
        retryPlayback(explicitStartPosition: explicitStartPosition, retry: .last)
    }

    private func retryPlayback(explicitStartPosition: Double?, retry: PlaybackRetry) {
        guard !isChangingAccount, let video = activeVideo else { return }
        let fixedPosition = (chosenQualityLabel ?? playerSnapshot.selectedQualityLabel) == nil ? nil : playerSnapshot.positionSeconds
        startPlayback(video: video, queue: .current, explicitStartPosition: explicitStartPosition ?? fixedPosition, retry: retry)
        debugLog.record(.playback, .retry, attempt: playbackAttempt)
    }

    public func playNextInQueue() {
        removeUnavailableFromQueue(prepareReplacement: false)
        guard let current = activeVideo,
              let idx = activeQueue.firstIndex(where: { $0.id == current.id }),
              idx + 1 < activeQueue.count else { return }
        startPlayback(video: activeQueue[idx + 1], queue: .current, explicitStartPosition: 0)
    }

    var previousVideoForRestartCommand: YouTubeVideo? {
        guard playerSnapshot.positionSeconds <= 5, let current = activeVideo,
              let idx = activeQueue.firstIndex(where: { $0.id == current.id }),
              idx > 0 else { return nil }
        return activeQueue[idx - 1]
    }

    public func playPreviousOrRestart() {
        guard let previous = previousVideoForRestartCommand else {
            seekPlayback(to: 0)
            return
        }
        startPlayback(video: previous, queue: .current, explicitStartPosition: 0)
    }

    private func undoSponsorSkip(_ notice: SponsorBlockSkipNotice) {
        // The undone segment stays in `skippedSponsorSegmentIDs`, and so does every other segment overlapping
        // the stretch being restored (SponsorBlock often returns several submissions for one sponsor read),
        // so playing it back does not trigger another skip.
        for seg in activeSponsorSegments
        where seg.startSeconds < notice.segment.endSeconds && seg.endSeconds > notice.skippedFromSeconds {
            skippedSponsorSegmentIDs.insert(seg.id)
        }
        lastSponsorSkip = (notice.segment.endSeconds, Date())
        seekPlayback(to: notice.skippedFromSeconds)
    }

    private func handlePlaybackSnapshot(_ snap: PlaybackSnapshot) {
        if ProfileTrace.isEnabled, snap.phase != playerSnapshot.phase {
            ProfileTrace.event("phase", ["phase": "\(snap.phase)", "position": snap.positionSeconds])
        }
        playerSnapshot = snap
        guard let video = activeVideo else { return }
        if !snap.audioTracks.isEmpty {
            lastSelectedAudio = snap.audioTracks.first { $0.id == snap.selectedAudioTrackID }
        }

        measureLoudness(snap)
        #if os(macOS)
        followVoices(snap)
        #endif

        // While the player seeks, its place is the one it was asked for. The first place it
        // gives after that is where it landed, and what is watched next counts from there.
        if snap.isSeeking {
            isAwaitingSeekLanding = true
        } else if isAwaitingSeekLanding, snap.durationSeconds > 0 {
            isAwaitingSeekLanding = false
            Task {
                await progressEngine.recordSeekLanding(at: snap.positionSeconds, duration: snap.durationSeconds)
            }
        }

        if !notedPlayerFailure, activeStream != nil {
            let failure: LocalDebugLog.Result? = switch snap.phase {
            case .failed: playbackEngine is MPVPlaybackEngine ? .mpvFailed : .avPlayerFailed
            case .ended(.networkInterruption): .network
            default: nil
            }
            if let failure {
                notedPlayerFailure = true
                debugLog.playbackFailed(playbackStage, failure, attempt: playbackAttempt, videoID: video.id)
                Task { await DiagnosticsTrace.shared.addNote("player failed") }
                // A primed signed-in pair can be refreshed once, then fall back.
                // All other deliveries get at most one retry, before the first frame.
                if playbackStage == .load, let recovery = startupRecovery,
                   recovery.attempt == playbackAttempt, recovery.generation == accountGeneration {
                    Task { [weak self] in
                        guard let self, playbackAttempt == recovery.attempt, playbackStage == .load,
                              accountGeneration == recovery.generation, activeVideo?.id == video.id,
                              !isChangingAccount, let position = startupRecovery?.position else { return }
                        let pressedAt = playStartedAt
                        let keepPaused = pauseRequested
                        retryPlayback(explicitStartPosition: position, retry: recovery.next)
                        pauseRequested = keepPaused
                        playStartedAt = pressedAt
                    }
                }
            }
        }

        if case .playing = snap.phase, snap.durationSeconds > 0 {
            if renewQueueNearEnd, !snap.isSeeking,
               snap.durationSeconds - snap.positionSeconds <= 30 * Double(snap.rate) {
                prepareNextInQueue()
            }
            if sponsorBlockEnabled, !isResolvingPlayback, !snap.isSeeking,
               !activeSponsorSegments.isEmpty,
               let seg = SponsorBlockClient.nextSegmentToSkip(
                    at: snap.positionSeconds,
                    segments: activeSponsorSegments,
                    enabledCategories: sponsorBlockCategories,
                    alreadySkippedIDs: skippedSponsorSegmentIDs
               ) {
                skippedSponsorSegmentIDs.insert(seg.id)
                lastSponsorSkip = (seg.endSeconds, Date())
                let skipTarget = min(snap.durationSeconds, seg.endSeconds)
                Task { await DiagnosticsTrace.shared.addNote("SponsorBlock skip") }
                let notice = SponsorBlockSkipNotice(
                    segment: seg,
                    skippedFromSeconds: snap.positionSeconds
                )
                playerControls?.offerSkipUndo(
                    title: "Undo Skip: \(seg.category.displayName)", for: 5
                ) { [weak self, videoID = activeVideo?.id] in
                    guard let self, self.activeVideo?.id == videoID else { return }
                    self.undoSponsorSkip(notice)
                }
                seekPlayback(to: skipTarget)
                return
            }

            if !awaitingSessionFrame { recordPlayingPosition(snap) }
        } else if case .ended(let reason) = snap.phase {
            if playerControls?.undoSkipTitle != nil { playerControls?.sourceChanged() }
            if !awaitingSessionFrame, reason == .verifiedAudioVideoEnd {
                let dur = max(snap.durationSeconds, activeStream?.durationSeconds ?? video.durationSeconds)
                Task {
                    await progressEngine.endSession(position: dur, duration: dur, reason: "ended")
                    await refreshContinueWatchingOnly()
                }
            }
        }

        broadcastLoungeStateIfNeeded(for: video, snap: snap)
    }

    private func recordPlayingPosition(_ snap: PlaybackSnapshot) {
        Task {
            await progressEngine.tick(position: snap.positionSeconds, duration: snap.durationSeconds, isSeeking: snap.isSeeking)
        }
    }

    private func handlePlaybackDidSeek(seconds: Double) {
        ProfileTrace.event("seekDone", ["to": seconds])
        guard let video = activeVideo else { return }
        let loungeSnap = currentLoungeSnapshot(overridePosition: seconds)
        lastLoungeTickBroadcastAt = Date()
        if lastPublishedLoungeVideoID != video.id {
            lastPublishedLoungeVideoID = video.id
            lastPublishedLoungePhase = loungeSnap.state
            Task { await loungeReceiver.postNowPlaying(loungeSnap) }
        } else {
            lastPublishedLoungePhase = loungeSnap.state
            Task { await loungeReceiver.postStateChange(loungeSnap) }
        }
    }

    private func broadcastLoungeStateIfNeeded(for video: YouTubeVideo, snap: PlaybackSnapshot) {
        let mappedState: LoungePlaybackState?
        switch snap.phase {
        case .playing:
            mappedState = .playing
        case .paused:
            mappedState = .paused
        case .buffering:
            mappedState = .buffering
        case .ended(let reason) where reason == .verifiedAudioVideoEnd:
            mappedState = .ended
        case .loading, .idle, .failed, .ended:
            mappedState = nil
        }

        guard let state = mappedState else { return }
        let now = Date()

        // First ready transition for this video -> emit full `nowPlaying` snapshot.
        if lastPublishedLoungeVideoID != video.id {
            guard state == .playing || state == .paused else { return }
            lastPublishedLoungeVideoID = video.id
            lastPublishedLoungePhase = state
            lastLoungeTickBroadcastAt = now
            let loungeSnap = currentLoungeSnapshot()
            Task { await loungeReceiver.postNowPlaying(loungeSnap) }
            return
        }

        // Phase transitions (play, pause, buffering, verified end) -> immediate `onStateChange`.
        if lastPublishedLoungePhase != state {
            lastPublishedLoungePhase = state
            lastLoungeTickBroadcastAt = now
            let loungeSnap = currentLoungeSnapshot()
            Task { await loungeReceiver.postStateChange(loungeSnap) }
            return
        }

        // Periodic playing progress heartbeat so remotes track live playhead even without polling.
        if state == .playing,
           snap.durationSeconds > 0,
           now.timeIntervalSince(lastLoungeTickBroadcastAt) >= loungeProgressTickInterval {
            lastLoungeTickBroadcastAt = now
            let loungeSnap = currentLoungeSnapshot()
            Task { await loungeReceiver.postStateChange(loungeSnap) }
        }
    }

    public func currentLoungeSnapshot(overridePosition: Double? = nil) -> LoungePlaybackSnapshot {
        guard let video = activeVideo, playerError == nil else {
            return .idle
        }
        let duration = max(playerSnapshot.durationSeconds, activeStream?.durationSeconds ?? video.durationSeconds)
        let state: LoungePlaybackState
        let rawPosition: Double
        switch playerSnapshot.phase {
        case .playing:
            state = .playing
            rawPosition = overridePosition ?? playerSnapshot.positionSeconds
        case .paused:
            state = .paused
            rawPosition = overridePosition ?? playerSnapshot.positionSeconds
        case .buffering, .loading:
            state = .buffering
            rawPosition = overridePosition ?? playerSnapshot.positionSeconds
        case .ended(let reason):
            if reason == .userStopped {
                return .idle
            }
            state = .ended
            rawPosition = duration > 0 ? duration : (overridePosition ?? playerSnapshot.positionSeconds)
        case .idle, .failed:
            state = .unstarted
            rawPosition = overridePosition ?? playerSnapshot.positionSeconds
        }

        let position = duration > 0 ? min(max(0, rawPosition), duration) : max(0, rawPosition)
        let queueIdx = activeQueue.firstIndex(where: { $0.id == video.id })

        return LoungePlaybackSnapshot(
            videoID: video.id,
            currentTime: position,
            duration: duration,
            loadedTime: playerSnapshot.bufferedSeconds,
            state: state,
            listID: loungeListID,
            currentIndex: queueIdx,
            cpn: activePlaybackCPN
        )
    }

    private func handleFirstFrame(ms engineMs: Int) {
        // A prepared player can already be playing offscreen. Start history at
        // display even if the engine needs no further phase change.
        if awaitingSessionFrame, playerSnapshot.phase == .playing {
            recordPlayingPosition(playerSnapshot)
        }
        awaitingSessionFrame = false
        startupRecovery = nil
        let ms = playStartedAt.map { max(1, Int((CACurrentMediaTime() - $0) * 1000)) } ?? engineMs
        playStartedAt = nil
        ProfileTrace.event("displayedFrame", ["ms": ms])
        playbackStage = .playback
        debugLog.record(.playback, .firstFrame, attempt: playbackAttempt)
        lastFirstFrameMs = ms
        ProfileTrace.event("firstFrame", ["ms": ms])
        let resolveMs = lastResolveMs ?? 0
        let libraryMs = activeStream?.resolveLatencyMs
        let mpvTiming = (playbackEngine as? MPVPlaybackEngine)?.startupTiming
        let avTiming = (playbackEngine as? AVPlayerPlaybackEngine)?.startupTiming
        let engineName = mpvTiming == nil ? "avplayer" : "mpv"
        Task {
            await DiagnosticsTrace.shared.recordPlayback(
                resolveMs: resolveMs,
                libraryMs: libraryMs,
                firstFrameMs: ms,
                engine: engineName,
                engineMs: engineMs,
                mpv: mpvTiming,
                avPlayer: avTiming
            )
        }
        prepareNextInQueue()
    }

    /// Next and autoplay both start at zero, even if this video has a saved place.
    private func prepareNextInQueue() {
        // The frame belongs to the start in hand only once its stream is in the player.
        guard autoplayQueue, !isResolvingPlayback, let current = activeVideo else { return }
        guard
              let index = activeQueue.firstIndex(where: { $0.id == current.id }),
              index + 1 < activeQueue.count else { discardPlaybackPreparation(); return }
        let next = numbers.filled(activeQueue[index + 1])
        guard preparation?.videoID != next.id else { return }
        discardPlaybackPreparation()
        // The library reports no length for live and upcoming streams; neither has a stream to warm.
        let owner = UUID()
        guard next.id != current.id, beginPreparation(next, owner: owner, start: 0) else { return }
        // Keep Next responsive early on. On a long video release the paused player,
        // then warm the successor again with time for a full probe before autoplay.
        queueExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(PlaybackPreparation.lifetime))
            guard !Task.isCancelled, let self, preparation?.owner == owner else { return }
            preparation = nil
            renewQueueNearEnd = true
        }
    }

    public func refreshContinueWatchingOnly() async {
        await refreshSavedPlaces()
    }

    // Preserve the first watch position while using access badges from every occurrence.
    private func noteHistoryPage(_ videos: [YouTubeTVVideo], from request: PageRequest,
                                 seen: inout Set<String>, signedInPage: Bool = false) {
        let first = videos.filter { seen.insert($0.id).inserted }
        notePlaces(in: videos, from: request, signedInPage: signedInPage, progress: first)
    }

    /// Notes the place YouTube has for the account in each of a page's videos, and shows it on
    /// the cards where it is the newer one. A page asked for under another account than the one
    /// now in use says nothing about this one.
    private func notePlaces(in videos: [YouTubeTVVideo], from request: PageRequest,
                            signedInPage: Bool = false, progress: [YouTubeTVVideo]? = nil) {
        for video in videos where !video.isLive && !video.isUpcoming {
            numbers.note(video.id, durationSeconds: video.durationSeconds, views: video.viewCountLabel, published: video.publishedLabel)
        }
        guard let accountID = activeAccount?.id, request.accountGeneration == accountGeneration else { return }
        findEpisodeNumbers(in: videos)
        var recheck = false
        for video in videos {
            guard let access = video.access, listingAccess[video.id] != .offer else { continue }
            listingAccess[video.id] = access
            recheck = true
            // Catalog endpoints that can fall back to a public response carry no proof of access.
            if signedInPage, access == .membersOnly, let allowed = video.isPlayable {
                memberAccess.record(allowed, videoID: video.id, accountID: accountID)
            }
        }
        if recheck { recheckAvailability() }
        guard accountPlaces.note(progress ?? videos, requestedAt: request.at) else { return }
        showPlaces()
        if let accountID = activeAccount?.id {
            let places = accountPlaces
            let generation = accountGeneration
            Task {
                // Signing out forgets the account's places; one noted just before must not bring them back.
                guard generation == accountGeneration else { return }
                await progressEngine.keepAccountPlaces(places, accountID: accountID)
            }
        }
    }

    /// Looks up the length, views and date of episodes whose cards stand for their show, three at a
    /// time. The page that YouTube's TV app opens for a show often has them.
    private func findEpisodeNumbers(in videos: [YouTubeTVVideo]) {
        for video in videos {
            guard let show = video.showPlaylistID, numbers.lacksNumbers(video.id), askedNumbers.insert(video.id).inserted else { continue }
            episodesWaiting.append((video.id, show, accountGeneration))
        }
        for _ in 0..<min(3 - numberLookups, episodesWaiting.count) {
            numberLookups += 1
            Task {
                while !episodesWaiting.isEmpty {
                    let episode = episodesWaiting.removeFirst()
                    await findNumbers(of: episode.id, show: episode.show, generation: episode.generation)
                }
                numberLookups -= 1
            }
        }
    }

    private func findNumbers(of id: String, show: String, generation: Int) async {
        if generation == accountGeneration {
            let page = showPages[show] ?? Task { _ = try await fetchPlaylistVideos(id: show) }
            showPages[show] = page
            if case .failure = await page.result, showPages[show] == page { showPages[show] = nil }
        }
        guard numbers.lacksNumbers(id) else { return }
        do {
            guard generation == accountGeneration else { throw CancellationError() }
            if let video = try await publicBrowseClient.card(id: id) { remember([video]) }
        } catch {
            // Its card can ask again when it comes back.
            askedNumbers.remove(id)
        }
    }

    /// Apply the same resume decision to the grid, both shelves and every progress bar.
    private func showPlaces(saved: [WatchProgressRecord]? = nil, historyLoaded: Bool = false) {
        guard !isChangingAccount else { return }
        if let saved { savedPlaces = saved }
        let merged = MergedWatchHistory(accountID: activeAccount?.id, saved: savedPlaces,
                                        history: accountHistory, places: accountPlaces)
        if merged.progress != progressByVideoID { progressByVideoID = merged.progress }
        if merged.completedVideoIDs != completedVideoIDs { completedVideoIDs = merged.completedVideoIDs }
        if merged.continuing != continueWatching { continueWatching = merged.continuing }
        if !merged.videos.isEmpty {
            if watchHistory.items != merged.videos { watchHistory = .loaded(merged.videos) }
        } else if historyLoaded || (saved != nil && activeAccount == nil) {
            watchHistory = .empty(reason: "Videos you watch will show up here.")
        }
    }

    var continueWatchingVideos: [YouTubeVideo] {
        let ids = Set(continueWatching.map(\.videoID))
        let catalog = Dictionary((allBrowseVideos + subscriptionsShelf.items + likedVideosShelf.items + customHomePlaylistShelf.items)
            .map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return filterVideos(watchHistory.items.filter { ids.contains($0.id) }.map { item in
            var video = catalog[item.id] ?? item
            if video.access == nil || item.access == .offer { video.access = item.access }
            return video
        })
    }

    // MARK: - Links From Outside & the Top Shelf

    /// Opens a link from outside the app, such as a Top Shelf card: Home, with the link's video
    /// playing over it, so Back from that player lands on Home. Anything that is not a watch
    /// link only shows Home.
    public func open(_ url: URL) {
        homeRequests += 1
        guard let link = WatchLink(url: url) else { return }
        if isConfigured {
            Task { await play(link) }
        } else {
            pendingLink = link
        }
    }

    func play(_ link: WatchLink) async {
        let id = link.videoID
        // A card can show a video this run has not loaded. One the viewer has started is among
        // the saved places.
        if lookupKnownVideo(id: id) == nil { await refreshContinueWatchingOnly() }
        guard !isChangingAccount, isAvailable(id) else { return }
        if let known = lookupKnownVideo(id: id) {
            startPlayback(video: known, explicitStartPosition: link.startSeconds)
            linkedVideoID = id
            return
        }
        startPlayback(video: unnamedVideo(id: id), explicitStartPosition: link.startSeconds)
        linkedVideoID = id
        await nameVideo(id: id)
    }

    /// A video of which only the ID is known. It has its thumbnail, and its title once YouTube
    /// answers.
    private func unnamedVideo(id: String) -> YouTubeVideo {
        let thumbnail = PublicYouTubeBrowseClient.standardYouTubeThumbnail(videoID: id, hd: false)
        return YouTubeVideo(id: id, title: "", channelTitle: "", thumbnailURL: thumbnail)
    }

    /// Names an unnamed video where it plays or waits in the queue, unless playback named it first.
    private func nameVideo(id: String) async {
        guard let metadata = try? await youTubeTV.videoMetadata(id: id, parts: [.player]),
              let video = ([activeVideo].compactMap { $0 } + activeQueue).first(where: { $0.id == id && $0.title.isEmpty })
        else { return }
        let named = YouTubeTVMapping.enriched(video, metadata: metadata)
        guard !named.title.isEmpty else { return }
        if activeVideo?.id == id {
            setPlayingVideo(named)
            await progressEngine.nameSessionVideo(named)
        } else {
            for index in activeQueue.indices where activeQueue[index].id == id { activeQueue[index] = named }
            // Only a video with a known length is prepared.
            if playbackStage == .playback { prepareNextInQueue() }
        }
    }

    /// Names the places saved without their names. Each is asked for once.
    private func nameSavedVideos() async {
        let generation = accountGeneration
        var named = false
        for place in savedPlaces where place.needsNames {
            guard generation == accountGeneration else { return }
            guard askedNames.insert("\(place.accountID)::\(place.videoID)").inserted else { continue }
            let metadata = try? await youTubeTV.videoMetadata(id: place.videoID, parts: [.player])
            var video = YouTubeTVMapping.enriched(unnamedVideo(id: place.videoID), metadata: metadata)
            // YouTube can refuse the player's answer where a search still finds the video.
            if video.title.isEmpty, let found = try? await publicBrowseClient.card(id: place.videoID) { video = found }
            guard !video.title.isEmpty else { continue }
            await progressEngine.nameSavedVideo(video, accountID: place.accountID)
            named = true
        }
        if named { await refreshSavedPlaces() }
    }

    /// The place the video now playing has reached, once it has one.
    private var playbackPlace: (position: Double, duration: Double)? {
        let duration = max(playerSnapshot.durationSeconds, activeStream?.durationSeconds ?? 0)
        guard !awaitingSessionFrame, activeVideo != nil, duration > 0, playerSnapshot.positionSeconds > 0 else { return nil }
        return (playerSnapshot.positionSeconds, duration)
    }

    /// Saves the place the playing video has reached, for when the app may not come back to it.
    /// On macOS the app can lose focus without pausing playback.
    public func savePlaybackPlace() async {
        guard let place = playbackPlace else { return }
        await progressEngine.recordPause(position: place.position, duration: place.duration)
        await refreshContinueWatchingOnly()
    }

    /// The same when the app is quitting: it returns once the place is on disk, or after a second.
    public func savePlaybackPlaceBeforeQuitting() {
        guard let place = playbackPlace else { return }
        let engine = progressEngine
        let saved = DispatchSemaphore(value: 0)
        Task.detached {
            await engine.recordPause(position: place.position, duration: place.duration)
            saved.signal()
        }
        _ = saved.wait(timeout: .now() + 1)
    }

    var availableContinueWatching: [WatchProgressRecord] {
        continueWatching.filter { isAvailable($0.videoID) }
    }

    /// Continue Watching for the Top Shelf: the saved list, with the video now playing first at
    /// the place it has reached, because its saved place can be some seconds old.
    var topShelfContinueWatching: [WatchProgressRecord] {
        let available = availableContinueWatching
        // The floor the saved list has too: a video only just started is not one to continue.
        guard let video = activeVideo, isAvailable(video.id, access: video.access),
              let (position, duration) = playbackPlace, position >= 5 else {
            return available
        }
        let others = available.filter { $0.videoID != video.id }
        guard !WatchProgressEngine.isCompleted(position: position, duration: duration) else { return others }
        let playing = WatchProgressRecord(
            accountID: "",
            videoID: video.id,
            title: video.title,
            channelTitle: video.channelTitle,
            channelID: video.channelID,
            thumbnailURL: video.thumbnailURL,
            positionSeconds: position,
            durationSeconds: duration,
            isCompleted: false,
            origin: .localDeviceOnly
        )
        return [playing] + others
    }

    /// What Home offers next, for the Top Shelf: the account's recommendations, or its
    /// subscriptions when it has none; signed out, the videos Home shows. Nil while they are
    /// loading or could not be loaded, so neither a launch nor an outage empties the shelf.
    var topShelfUpNext: [YouTubeVideo]? {
        guard activeAccount != nil else {
            let home = homeFeedVideos
            let known = visibleHomeCategories.allSatisfy { browseShelves[$0]?.hasResult ?? false }
            return home.isEmpty && !known ? nil : home
        }
        guard homeRecommendations.hasResult else { return nil }
        let recommended = recommendations(hidingMovies: false)
        if !recommended.isEmpty { return recommended }
        return subscriptionsShelf.hasResult ? filterVideos(subscriptionsShelf.items) : nil
    }

    // MARK: - Lounge Phone Pairing & Live Player Control

    public func ensureLoungeCallbacksWired() async {
        guard !loungeCallbacksConfigured else { return }
        loungeCallbacksConfigured = true

        await loungeReceiver.setSnapshotProvider { [weak self] in
            await MainActor.run {
                self?.currentLoungeSnapshot() ?? .idle
            }
        }
        await loungeReceiver.setStateChangeHandler { [weak self] state, remotes in
            await MainActor.run {
                self?.loungeState = state
                self?.loungeConnectedRemotes = remotes
            }
        }
        await loungeReceiver.setCommandHandler { [weak self] command in
            await MainActor.run {
                self?.handleLoungeCommand(command)
            }
        }
    }

    public func startLoungeListening() async throws {
        let generation = pairingGeneration
        await ensureLoungeCallbacksWired()
        guard generation == pairingGeneration else { return }
        debugLog.record(.listen, .started)
        do {
            try await loungeReceiver.startListening(screenName: PlaybackPlatform.deviceName)
        } catch {
            debugLog.failed(.listen, error)
            throw error
        }
    }

    public func requestLoungePairingCode() async {
        let generation = pairingGeneration
        await ensureLoungeCallbacksWired()
        guard generation == pairingGeneration else { return }
        loungeState = .connecting
        debugLog.record(.pairing, .started)
        do {
            let code = try await loungeReceiver.requestPairingCode(screenName: PlaybackPlatform.deviceName)
            guard generation == pairingGeneration else { return }
            debugLog.record(.pairing, .succeeded)
            loungePairingCode = code
        } catch is CancellationError {
            return
        } catch {
            guard generation == pairingGeneration else { return }
            debugLog.failed(.pairing, error)
            loungeState = .error(error.localizedDescription)
        }
    }

    public func unlinkLoungeRemotes() async {
        pairingGeneration += 1
        loungeState = await loungeReceiver.unlinkAll()
        recordedRemoteEvents.removeAll()
        loungePairingCode = nil
        loungeConnectedRemotes = []
    }

    public func handleLoungeCommand(_ command: LoungeCommand) {
        guard !isChangingAccount else { return }
        // Phone transport presses that bypass the player router count too, unlike status polls.
        switch command {
        case .setPlaylist, .addVideo, .seekTo, .next, .previous, .setPlaybackSpeed:
            playerControls?.noteActivity()
        case .play, .pause:
            if isResolvingPlayback || playerControls?.mode == .loading { playerControls?.noteActivity() }
        default: break
        }
        switch command {
        case .setPlaylist(let videoID, let currentTime, let listID):
            guard !videoID.isEmpty, isAvailable(videoID) else { return }
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "setPlaylist"))
            let video = lookupKnownVideo(id: videoID) ?? unnamedVideo(id: videoID)
            defer { if video.title.isEmpty { Task { await nameVideo(id: videoID) } } }
            let playlist = listID.flatMap { $0.isEmpty ? nil : $0 }
            if playlist != loungeListID {
                startPlayback(video: video, queue: .videos([video], listID: playlist), explicitStartPosition: currentTime)
                return
            }
            phoneQueueIDs.insert(videoID)
            if !activeQueue.contains(where: { $0.id == videoID }) {
                let next = activeQueue.firstIndex { $0.id == activeVideo?.id }.map { $0 + 1 } ?? 0
                // A new cast outside a playlist replaces the TV's upcoming videos, not the phone's.
                if playlist == nil {
                    activeQueue[next...].removeAll { !phoneQueueIDs.contains($0.id) }
                }
                activeQueue.insert(video, at: next)
            }
            startPlayback(video: video, queue: .current, explicitStartPosition: currentTime)

        case .addVideo(let videoID):
            guard !videoID.isEmpty, isAvailable(videoID) else { return }
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "addVideo"))
            phoneQueueIDs.insert(videoID)
            if !activeQueue.contains(where: { $0.id == videoID }) {
                let video = lookupKnownVideo(id: videoID) ?? unnamedVideo(id: videoID)
                activeQueue.append(video)
                if video.title.isEmpty { Task { await nameVideo(id: videoID) } }
                if playbackStage == .playback { prepareNextInQueue() }
            }

        case .play:
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "play"))
            if isResolvingPlayback {
                pauseRequested = false
            } else if let playerControls, playerControls.mode != .loading {
                playerControls.handle(.play)
            } else {
                resumePlayback()
            }

        case .pause:
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "pause"))
            if isResolvingPlayback {
                pauseRequested = true
            } else if let playerControls, playerControls.mode != .loading {
                playerControls.handle(.pause)
            } else {
                // The loading screen ignores remote presses, but the phone can pause before the first frame.
                pausePlayback()
            }

        case .seekTo(let seconds):
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "seekTo"))
            // A paired remote can skip sponsors too. Its seek arrives after ours and would replay
            // the segment's end, or cancel Undo.
            if let skip = lastSponsorSkip, Date().timeIntervalSince(skip.at) < 5,
               abs(seconds - skip.end) < 0.5 { return }
            lastSponsorSkip = nil
            if isResolvingPlayback {
                pendingLoungeSeekSeconds = max(0, seconds)
            } else if activeVideo != nil {
                seekPlayback(to: seconds)
            }

        case .stopVideo:
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "stopVideo"))
            exitPlayback()

        case .next:
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "next"))
            playNextInQueue()

        case .previous:
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "previous"))
            playPreviousOrRestart()

        case .setPlaybackSpeed(let speed):
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "setPlaybackSpeed"))
            setPlaybackRate(Float(speed))

        case .getNowPlaying:
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "getNowPlaying"))

        case .remoteConnected:
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "remoteConnected"))

        case .remoteDisconnected:
            recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "remoteDisconnected"))

        case .loungeStatus, .noop, .unknown:
            break
        }
    }

    private func lookupKnownVideo(id: String) -> YouTubeVideo? {
        if activeVideo?.id == id { return activeVideo }
        if let v = activeQueue.first(where: { $0.id == id }) { return v }
        if let v = subscriptionsShelf.items.first(where: { $0.id == id }) { return v }
        if let v = likedVideosShelf.items.first(where: { $0.id == id }) { return v }
        if let v = customHomePlaylistShelf.items.first(where: { $0.id == id }) { return v }
        if let v = allBrowseVideos.first(where: { $0.id == id }) { return v }
        if let v = recommendations(hidingMovies: false).first(where: { $0.id == id }) { return v }
        if let saved = progressByVideoID[id], !saved.title.isEmpty {
            return YouTubeVideo(
                id: id,
                title: saved.title,
                channelID: saved.channelID ?? "",
                channelTitle: saved.channelTitle,
                thumbnailURL: saved.thumbnailURL,
                durationSeconds: saved.durationSeconds
            )
        }
        return nil
    }

    public func recordRemoteEvent(_ event: RecordedRemoteEvent) {
        recordedRemoteEvents.insert(event, at: 0)
        if recordedRemoteEvents.count > 50 {
            recordedRemoteEvents.removeLast(recordedRemoteEvents.count - 50)
        }
    }
}

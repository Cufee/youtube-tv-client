import SwiftUI
import TVPlayerKit
import TVUIKit

struct PlayerView: View {
    @State private var session: YouTubePlayerSession
    @Environment(\.scenePhase) private var scenePhase

    init(appState: AppState, video: YouTubeVideo, openChannel: @escaping (YouTubeChannel) -> Void) {
        _session = State(initialValue: YouTubePlayerSession(app: appState, video: video, openChannel: openChannel))
    }

    var body: some View {
        PlayerScreen(session: session) { panel, model in
            if case .custom(let id) = panel, let selection = YouTubePanel(rawValue: id) {
                YouTubePlayerPanel(panel: selection, appState: session.app, chapters: session.chapters, model: model)
            }
        } overlay: { model in
            YouTubePlayerOverlay(appState: session.app, model: model)
                .onAppear { session.app.playerControls = model }
                .task(id: session.nextVideo?.id) { await session.countDown() }
                .task(id: session.isAwaitingFirstFrame ? nil : session.playingItemID) {
                    if !session.isAwaitingFirstFrame { await session.loadChannelIcon() }
                }
        }
        // Reveal the picture on the first frame instead of fading the opaque loading artwork over it for 400 ms.
        #if os(tvOS)
        // The controls live in a separate hosting controller.
        .environment(\.playerOverlayEnvironment, PlayerOverlayEnvironment { overlay in
            overlay.modifier(VideoReveal(session: session))
        })
        #else
        .modifier(VideoReveal(session: session))
        #endif
        .environment(\.tvAccent, Theme.youtubeRed)
        .environment(\.tvArtwork, TVArtworkProvider(id: "youtube") { request in
            AnyView(Artwork(url: request.artwork.url, maxPixelSize: request.maxPixelSize,
                            tintHex: request.artwork.tintHex, placeholderSymbol: request.placeholderSymbol))
        })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player_screen")
        // A replacement video surface may have missed the original background transition.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { session.appActiveChanged(true) }
        }
        .onDisappear {
            session.app.playerControls = nil
            session.setKeepAwake(false)
        }
    }
}

private struct VideoReveal: ViewModifier {
    let session: YouTubePlayerSession

    func body(content: Content) -> some View {
        content.transaction(value: session.isStartingStream || session.isAwaitingFirstFrame) {
            $0.disablesAnimations = true
        }
    }
}

/// AppState publishes snapshots for either backend and owns watch progress and SponsorBlock.
@MainActor @Observable
final class YouTubePlayerSession: PlayerSession, PlayerEngine {
    let app: AppState
    private let initialVideo: YouTubeVideo
    private let openChannel: ((YouTubeChannel) -> Void)?
    private var loadedChannel: (videoID: String, channel: YouTubeChannel)?
    private let commands = PlayerMediaCommands()
    private var pauseOnStart = false
    private var backgrounded = false
    private var keepAwake = false
    #if os(macOS)
    @ObservationIgnored private var awakeActivity: (any NSObjectProtocol)?
    #endif
    private(set) var autoNextPhase: PlayerAutoNextPhase = .idle

    init(app: AppState, video: YouTubeVideo, openChannel: ((YouTubeChannel) -> Void)? = nil) {
        self.app = app
        initialVideo = video
        self.openChannel = openChannel
    }

    private var video: YouTubeVideo { app.activeVideo ?? initialVideo }
    private var snapshot: PlaybackSnapshot { app.playerSnapshot }
    var engine: any PlayerEngine { self }
    var videoSurfaceID: ObjectIdentifier { ObjectIdentifier(app.playbackEngine) }
    var status: PlaybackStatus {
        switch snapshot.phase {
        case .idle: .idle
        case .loading: .loading
        case .playing: .playing
        case .paused: .paused
        case .buffering: .buffering
        case .ended: .ended
        case .failed(let message): .failed(message)
        }
    }
    var currentTime: Double { snapshot.positionSeconds }
    var displayDuration: Double { max(snapshot.durationSeconds, app.activeStream?.durationSeconds ?? video.durationSeconds) }
    var isPaused: Bool { snapshot.phase == .paused }
    var isAwaitingFirstFrame: Bool {
        switch status {
        case .idle, .loading: true
        // An engine can play or be paused before its first picture is on screen.
        case .playing, .paused, .buffering: snapshot.firstFrameMs == nil
        case .ended, .failed: false
        }
    }
    var eofReached: Bool {
        // With a successor the kit resumes a rewind when EOF clears, after the seek lands.
        // Without one, clear EOF immediately to cancel the player's auto-close timer.
        app.playerError == nil && PlayerUXLogic.isOver(
            phase: snapshot.phase, isSeekingOrRecovering: isStartingStream || (snapshot.isSeeking && autoplaySuccessor == nil)
        )
    }
    var audioTracks: [MediaTrack] {
        snapshot.audioTracks.map {
            MediaTrack(id: $0.id, title: $0.label, languageCode: $0.languageCode,
                       isSelected: $0.id == snapshot.selectedAudioTrackID, isSubtitle: false)
        }
    }
    var subtitleTracks: [MediaTrack] {
        snapshot.captionTracks.map {
            MediaTrack(id: $0.id, title: $0.label, languageCode: $0.languageCode,
                       isSelected: $0.id == snapshot.selectedCaptionTrackID, isSubtitle: true)
        }
    }
    func makeVideoSurface() -> PlatformView { app.playbackEngine.makePlayerView() }
    // YouTube counts down only after playback ends. Holding and releasing that countdown
    // must not turn the ended item into a paused one or replay it from the beginning.
    func play() { if status != .ended { app.resumePlayback() } }
    func pause() { if !autoNextHeld || nextVideo == nil { app.pausePlayback() } }
    func togglePlayPause() { isPaused ? play() : pause() }
    func seek(to seconds: Double) {
        let target = displayDuration > 0 ? min(seconds, displayDuration - 1) : seconds
        app.seekPlayback(to: max(0, target))
    }
    func seekRelative(by deltaSeconds: Double) { seek(to: currentTime + deltaSeconds) }
    func selectAudioTrack(id: String) { app.playbackEngine.selectAudioTrack(id: id) }
    func selectSubtitleTrack(id: String?) { app.playbackEngine.selectCaptionTrack(id: id) }
    var playbackRate: Float { snapshot.rate }
    func setPlaybackRate(_ rate: Float) { app.setPlaybackRate(rate) }
    var levelsVoices: Bool? { app.levelsVoices }
    func setLevelsVoices(_ on: Bool) { app.setLevelsVoices(on) }

    var startingTitles: PlayerTitles { PlayerTitles(title: video.channelTitle, subtitle: video.title) }
    var playingItemID: String? { video.id }
    var playingTitles: PlayerTitles? {
        let chapter = PlayerUXLogic.currentChapter(at: currentTime, in: chapters)?.title
        let detail = [chapter, PlayerUXLogic.qualityStatus(snapshot), PlayerUXLogic.rateLabel(playbackRate)]
            .compactMap { $0 }.joined(separator: " · ")
        return PlayerTitles(title: video.channelTitle, subtitle: video.title, detail: detail)
    }
    var backdrop: TVArtwork? { TVArtwork(url: video.thumbnailURL ?? video.bannerURL, tintHex: video.accentHex) }
    var isStartingStream: Bool { app.isResolvingPlayback }
    var loadingStatus: PlaybackWaitStatus {
        PlaybackWaitStatus(title: isStartingStream ? "Starting video…" : "Starting playback…", detail: nil)
    }
    var bufferingStatus: PlaybackWaitStatus { PlaybackWaitStatus(title: "Buffering", detail: nil) }
    var errorTitle: String { "Couldn’t Play This Video" }
    var errorContext: String? { video.title }
    var errorMessage: String? {
        if isStartingStream { return nil }
        if let error = app.playerError { return error }
        if case .failed(let message) = status { return message }
        return nil
    }
    func retry() { app.retryPlayback(explicitStartPosition: app.playerError == nil ? currentTime : nil) }

    var canChangeSource: Bool { false }
    var hasEpisodes: Bool { false }
    var quality: PlayerQuality? {
        var choices: [PlayerQuality.Choice] = []
        if app.offersHDR {
            let mode = app.hdrPreference == .automatic ? "Auto (\(app.allowHDR ? "HDR" : "SDR"))" : app.hdrPreference.rawValue
            choices.append(.init(id: "hdr", title: "HDR: \(mode)"))
        }
        if !snapshot.qualityOptions.isEmpty {
            return PlayerQuality(
                choices: choices + snapshot.qualityOptions.map { .init(id: $0.label, title: $0.label) },
                selectedID: snapshot.selectedQualityLabel,
                autoDetail: snapshot.playingQualityLabel.map { "Playing \($0)" }
            )
        }
        let formats = app.qualityChoices
        if formats.count > 1 || app.chosenQualityLabel != nil || app.offersHDR {
            choices += formats.compactMap { format in
                guard let id = format.qualityID, let title = format.menuLabel else { return nil }
                return PlayerQuality.Choice(id: id, title: title)
            }
        }
        guard !choices.isEmpty else { return nil }
        return PlayerQuality(choices: choices, selectedID: app.chosenQualityLabel)
    }
    func selectQuality(id: String?) {
        if id == "hdr", app.offersHDR {
            switch app.hdrPreference {
            case .automatic: app.setHDRPreference(.on)
            case .on: app.setHDRPreference(.off)
            case .off: app.setHDRPreference(.automatic)
            }
        } else if snapshot.qualityOptions.isEmpty {
            app.switchQuality(label: id)
        } else {
            app.playbackEngine.selectQuality(label: id, shouldStartPaused: app.recheckPauseRequested)
        }
    }
    var chapters: [VideoChapter] {
        let chapters = app.activeStream?.chapters ?? []
        return chapters.isEmpty ? video.chapters : chapters
    }
    func seekPreview(at seconds: Double) -> AnyView? {
        guard let frame = app.activeStream?.storyboard?.frame(at: seconds) else { return nil }
        return AnyView(StoryboardFrameView(frame: frame))
    }

    private var channel: YouTubeChannel? {
        if let loadedChannel, loadedChannel.videoID == video.id,
           video.channelID.isEmpty || video.channelID == loadedChannel.channel.id {
            return loadedChannel.channel
        }
        return video.channel
    }

    /// Some cards omit the avatar or even the owner. Do extra lookups only after the first frame.
    func loadChannelIcon() async {
        let item = video
        guard channel?.avatarURL == nil, let owner = await app.channel(for: item), !Task.isCancelled else { return }
        loadedChannel = (item.id, owner)
        guard owner.avatarURL == nil else { return }
        if let known = app.subscribedChannels.first(where: { $0.id == owner.id && $0.avatarURL != nil })
            ?? app.featuredChannels.first(where: { $0.id == owner.id && $0.avatarURL != nil }) {
            loadedChannel = (item.id, known)
            return
        }
        guard let header = try? await app.youTubeTV.channelMetadata(id: owner.id), !Task.isCancelled else { return }
        loadedChannel = (item.id, YouTubeTVMapping.channelPage(owner, header: header, uploads: nil).channel)
    }

    var leadingAction: PlayerActionButton? {
        guard let channel, let openChannel else { return nil }
        let artwork = channel.avatarURL(pixels: 120).map { TVArtwork(url: $0) }
        return PlayerActionButton(title: "Open Channel", symbol: "person.crop.circle", artwork: artwork) {
            openChannel(channel)
        }
    }

    private var hasQueue: Bool { app.activeQueue.contains { $0.id != video.id } }
    var downPanel: PlayerPanel? {
        if hasQueue { return .custom("queue") }
        return chapters.isEmpty ? nil : .custom("chapters")
    }
    var extraPanels: [PlayerPanelButton] {
        var panels: [PlayerPanelButton] = []
        if hasQueue { panels.append(.init(id: "queue", title: "Queue", symbol: "rectangle.stack")) }
        if !chapters.isEmpty { panels.append(.init(id: "chapters", title: "Chapters", symbol: "list.bullet.rectangle")) }
        return panels
    }
    var skipMode: PlayerSkipMode { .off }
    var skipSegments: [PlayerSkipSegment] { [] }
    var timelineMarkers: [PlayerTimelineMarker] {
        var markers = chapters.filter { $0.startSeconds > 0 }.map {
            PlayerTimelineMarker(start: $0.startSeconds, end: $0.startSeconds, colorHex: "000000")
        }
        if app.sponsorBlockEnabled {
            markers += app.activeSponsorSegments.map {
                PlayerTimelineMarker(start: $0.startSeconds, end: $0.endSeconds, colorHex: $0.category.markerHex)
            }
        }
        return markers
    }

    var stillWatchingAfter: Int? {
        app.stillWatchingLimit == .never ? nil : app.stillWatchingLimit.rawValue
    }
    private var autoplaySuccessor: YouTubeVideo? {
        guard app.autoplayQueue, !app.pauseRequested, !backgrounded, app.playerError == nil else { return nil }
        return PlayerUXLogic.upNextVideo(phase: snapshot.phase, currentVideoID: app.activeVideo?.id,
                                        queue: app.activeQueue, isSeekingOrRecovering: isStartingStream)
    }
    var nextVideo: YouTubeVideo? { snapshot.isSeeking ? nil : autoplaySuccessor }
    var upNext: PlayerUpNext? {
        // During playback the system Next command is independent of autoplay.
        guard !eofReached || nextVideo != nil,
              let index = app.activeQueue.firstIndex(where: { $0.id == video.id }),
              index + 1 < app.activeQueue.count else { return nil }
        let nextVideo = app.activeQueue[index + 1]
        return PlayerUpNext(title: nextVideo.title, shortLabel: nextVideo.title,
                            artwork: TVArtwork(url: nextVideo.thumbnailURL, tintHex: nextVideo.accentHex))
    }
    var previousShortLabel: String? { app.previousVideoForRestartCommand?.title }
    func playNext() { app.playNextInQueue() }
    func playPreviousOrRestart() { app.playPreviousOrRestart() }
    func dismissAutoNext() { autoNextPhase = .dismissed }
    func autoNextRewound() { if eofReached { dismissAutoNext() } }
    func autoNextSeekSent() {}
    private var autoNextHeld = false
    func autoNextHeldChanged(_ held: Bool) { autoNextHeld = held }
    func countDown() async {
        autoNextPhase = .idle
        guard let id = nextVideo?.id else { return }
        for remaining in (1...PlayerUXLogic.upNextCountdownSeconds).reversed() {
            autoNextPhase = .countdown(secondsRemaining: remaining)
            repeat {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, nextVideo?.id == id, autoNextPhase != .dismissed else { return }
            } while autoNextHeld
        }
        guard !app.recheckPauseRequested() else { return }
        autoNextPhase = .advancing
        playNext()
    }

    func noteViewerActivity() {}
    func closePlayer() { app.exitPlayback() }
    func activateRemoteCommands(_ handler: @escaping @MainActor (RemoteCommand) -> Void) { commands.activate(handler) }
    func deactivateRemoteCommands() { commands.deactivate() }
    // Each backend already publishes Now Playing with its own transport clock.
    func updateNowPlaying(currentTime: Double, duration: Double, isPlaying: Bool) {}
    func setKeepAwake(_ awake: Bool) {
        keepAwake = awake
        #if os(tvOS)
        UIApplication.shared.isIdleTimerDisabled = awake && !backgrounded
        ProfileTrace.event("idleTimer", ["disabled": UIApplication.shared.isIdleTimerDisabled])
        #else
        if awake && !backgrounded {
            guard awakeActivity == nil else { return }
            awakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Playing video"
            )
        } else if let activity = awakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            awakeActivity = nil
        }
        #endif
    }
    func appActiveChanged(_ isActive: Bool) {
        guard backgrounded == isActive else { return }
        backgrounded = !isActive
        setKeepAwake(keepAwake)
        guard !isActive else { return }
        pauseOnStart = isStartingStream || status == .idle || status == .loading || (status == .buffering && isAwaitingFirstFrame)
        if !pauseOnStart && (status == .playing || status == .buffering) { pause() }
        PlaybackPlatform.releaseAudio()
    }
    func playbackDidStart() {
        guard pauseOnStart || backgrounded else { return }
        pauseOnStart = false
        pause()
        if backgrounded { PlaybackPlatform.releaseAudio() }
    }
}

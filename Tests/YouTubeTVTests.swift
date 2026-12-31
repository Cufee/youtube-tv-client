import AVFoundation
import Foundation
import UIKit
import XCTest
import YouTubeTVKit
@testable import YouTubeTV

final class YouTubeTVTests: XCTestCase {

    func testLibraryExcludesHistoryShortcutsWithoutMatchingPartialTitles() {
        func playlist(_ id: String, _ title: String) -> YouTubeTVPlaylist {
            YouTubeTVPlaylist(id: id, title: title, videoCount: nil, thumbnailURL: nil, channelTitle: nil)
        }
        let items = [
            playlist("FEhistory", "Verlauf"), playlist("HL", ""), playlist("VLHL", ""),
            playlist("FEshortcut", " HISTORY "), playlist("", "Watch History"),
            playlist("PL_history", "History of Music"), playlist("PL_class", "History"),
            playlist("VLPL_saved", "Watch History"), playlist("OLAK5uy_album", "History")
        ]
        XCTAssertEqual(items.compactMap(YouTubeTVMapping.libraryPlaylist).map(\.id),
                       ["PL_history", "PL_class", "VLPL_saved", "OLAK5uy_album"])
    }

    func testRailOrderForEveryHome() {
        XCTAssertEqual(MainTab.visible(for: .defaultHome), [.home, .subscriptions, .library, .history, .settings, .search])
        XCTAssertEqual(MainTab.visible(for: .library), [.home, .recommended, .subscriptions, .history, .settings, .search])
        XCTAssertEqual(MainTab.visible(for: .playlist(id: "PL_weekend", title: "Weekend")),
                       [.home, .recommended, .subscriptions, .library, .history, .settings, .search])
    }

    private var fixtureBaseURL: URL {
        let port = UInt16(ProcessInfo.processInfo.environment["YT_FIXTURE_PORT"] ?? "") ?? 44199
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    nonisolated(nonsending) private func isFixtureReachable() async -> Bool {
        let url = fixtureBaseURL.appendingPathComponent("healthz")
        guard let (_, resp) = try? await URLSession.shared.data(from: url),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    nonisolated(nonsending) private func resetFixture() async {
        var req = URLRequest(url: fixtureBaseURL.appendingPathComponent("debug/reset"))
        req.httpMethod = "POST"
        _ = try? await URLSession.shared.data(for: req)
    }

    nonisolated(nonsending) private func injectFault(path: String, status: Int? = nil, body: [String: Any]? = nil, delayMs: Int? = nil, clear: Bool = false) async {
        var req = URLRequest(url: fixtureBaseURL.appendingPathComponent("debug/fault"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = ["path": path, "clear": clear]
        if let status { payload["status"] = status }
        if let delayMs { payload["delayMs"] = delayMs }
        if let body { payload["body"] = body }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await URLSession.shared.data(for: req)
    }

    nonisolated(nonsending) private func requestCount(_ path: String) async -> Int {
        guard let (data, _) = try? await URLSession.shared.data(from: fixtureBaseURL.appendingPathComponent("debug/requests")),
              let counts = try? JSONSerialization.jsonObject(with: data) as? [String: Int] else { return -1 }
        return counts[path] ?? 0
    }

    @MainActor func testRewindingFromNaturalEndDoesNotRestartAutoplay() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let engine = AVPlayerPlaybackEngine()
        defer { engine.stop() }
        let url = fixtureBaseURL.appendingPathComponent("media/sample.mp4")
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        engine.load(url: url, startPosition: max(0, duration - 3),
                    title: "Rewind", channel: "Fixture", qualityLabel: "Auto")
        for _ in 0..<200 where engine.snapshot.phase != .ended(.verifiedAudioVideoEnd) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(engine.snapshot.phase, .ended(.verifiedAudioVideoEnd))
        engine.seek(to: 0)
        for _ in 0..<100 where engine.snapshot.isSeeking { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(engine.snapshot.isSeeking)
        XCTAssertEqual(engine.snapshot.positionSeconds, 0, accuracy: 0.1)
        XCTAssertEqual(engine.snapshot.phase, .paused)
    }

    @MainActor func testHLSQualityChangeRechecksTheRouteBeforeRestoringPlayback() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let engine = AVPlayerPlaybackEngine()
        defer { engine.stop() }
        engine.load(url: fixtureBaseURL.appendingPathComponent("media/hls/master.m3u8"),
                    title: "Quality", channel: "Fixture", qualityLabel: "Auto")
        for _ in 0..<200 where engine.snapshot.qualityOptions.isEmpty || engine.snapshot.phase != .playing {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(engine.snapshot.phase, .playing)
        let option = try XCTUnwrap(engine.snapshot.qualityOptions.first)
        engine.selectQuality(label: option.label, shouldStartPaused: { true })
        XCTAssertEqual(engine.snapshot.phase, .paused)
        engine.selectQuality(label: nil, shouldStartPaused: { false })
        XCTAssertEqual(engine.snapshot.phase, .paused, "Auto must preserve the pause")
    }

    @MainActor func testDisconnectDuringLoadStaysPausedUntilPlayOnBothEngines() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        let mpv = MPVPlaybackEngine()
        defer { mpv.shutdown() }
        for engine: any PlaybackEngine in [AVPlayerPlaybackEngine(), mpv] {
            let surface = engine.makePlayerView()
            window.addSubview(surface)
            surface.frame = window.bounds
            defer { engine.stop(); surface.removeFromSuperview() }
            engine.load(url: fixtureBaseURL.appendingPathComponent("media/sample.mp4"), headers: [:],
                        startPosition: 0, title: "Pending loss", channel: "Fixture", qualityLabel: "Auto", asset: nil,
                        shouldStartPaused: { true })
            XCTAssertEqual(engine.snapshot.phase, .paused)
            for _ in 0..<200 where engine.snapshot.firstFrameMs == nil { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertNotNil(engine.snapshot.firstFrameMs)
            XCTAssertEqual(engine.snapshot.phase, .paused)
            XCTAssertLessThan(engine.snapshot.positionSeconds, 0.5)
            engine.stop()
            engine.load(url: fixtureBaseURL.appendingPathComponent("media/sample.mp4"), headers: [:],
                        startPosition: 0, title: "Disconnect", channel: "Fixture", qualityLabel: "Auto", asset: nil,
                        shouldStartPaused: { false })
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            for _ in 0..<200 where engine.snapshot.firstFrameMs == nil { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertNotNil(engine.snapshot.firstFrameMs)
            XCTAssertEqual(engine.snapshot.phase, .paused)
            engine.pause()
            try await Task.sleep(for: .seconds(1))
            XCTAssertLessThan(engine.snapshot.positionSeconds, 0.5)
            engine.play()
            for _ in 0..<100 where engine.snapshot.positionSeconds < 0.5 { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertGreaterThanOrEqual(engine.snapshot.positionSeconds, 0.5)
        }
    }

    @MainActor func testMediaResetDuringLoadStaysFailedUntilRetry() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let engine = AVPlayerPlaybackEngine()
        defer { engine.stop() }
        func load() {
            engine.load(url: fixtureBaseURL.appendingPathComponent("media/sample.mp4"),
                        title: "Retry", channel: "Fixture", qualityLabel: "Auto")
        }
        load()
        engine.pause()
        engine.handleMediaServicesReset()
        try await Task.sleep(for: .seconds(1))
        guard case .failed = engine.snapshot.phase else { return XCTFail("Only Retry can replace the failed item") }
        load()
        for _ in 0..<100 where engine.snapshot.positionSeconds < 0.5 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThanOrEqual(engine.snapshot.positionSeconds, 0.5)
    }

    @MainActor func testSplitPlaybackWaitsForAudioWithoutLosingTheStart() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let engine = MPVPlaybackEngine()
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        let surface = engine.makePlayerView()
        window.addSubview(surface)
        surface.frame = window.bounds
        defer { engine.stop(); surface.removeFromSuperview(); engine.shutdown() }

        let audio = fixtureBaseURL.appendingPathComponent("media/split-audio.mp4")
        await injectFault(path: audio.path, delayMs: 1500)
        engine.setSeparateAudio([.init(id: "en", url: audio, label: "English", languageCode: "en")])
        engine.load(url: fixtureBaseURL.appendingPathComponent("media/split-video.mp4"),
                    title: "Delayed audio", channel: "Fixture", qualityLabel: "720p")
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertEqual(engine.snapshot.phase, .loading)
        XCTAssertEqual(engine.snapshot.positionSeconds, 0)
        await injectFault(path: audio.path, clear: true)
        for _ in 0..<200 where engine.snapshot.firstFrameMs == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(engine.snapshot.firstFrameMs)
        XCTAssertLessThan(engine.snapshot.positionSeconds, 0.5)
        XCTAssertFalse(engine.snapshot.audioTracks.isEmpty)
        try await Task.sleep(for: .seconds(1))
        XCTAssertGreaterThan(engine.snapshot.positionSeconds, 0.5)
    }

    @MainActor func testPendingAudioChoiceSurvivesQualityReloadButNotAnotherVideo() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let engine = MPVPlaybackEngine()
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        let surface = engine.makePlayerView()
        window.addSubview(surface)
        surface.frame = window.bounds
        defer { engine.stop(); surface.removeFromSuperview(); engine.shutdown() }

        let audio = fixtureBaseURL.appendingPathComponent("media/split-audio.mp4")
        let options = ["en", "es"].map { code in
            MPVSeparateAudio(id: code, url: audio.appending(queryItems: [.init(name: "language", value: code)]),
                             label: code, languageCode: code)
        }
        func load(_ quality: String) {
            engine.load(url: fixtureBaseURL.appendingPathComponent("media/split-video.mp4"),
                        title: "Audio switch", channel: "Fixture", qualityLabel: quality)
        }
        func expectAudio(_ id: String) async throws {
            for _ in 0..<200 where engine.snapshot.selectedAudioTrackID != id { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(engine.snapshot.selectedAudioTrackID, id)
        }
        engine.setSeparateAudio(options)
        load("720p")
        try await expectAudio("separate:en")
        engine.selectAudioTrack(id: "separate:es")
        load("360p")
        try await expectAudio("separate:es")
        engine.setSeparateAudio(options)
        load("720p")
        try await expectAudio("separate:en")
    }

    // MARK: 1. Sign-In and Account Isolation Through the Client

    /// The app has no sign-in code and holds no tokens: signing in, switching and signing out all
    /// go through the client. The fixture client needs no credentials.
    func testSignInSwitchingAndSignOutGoThroughTheClient() async throws {
        guard await isFixtureReachable() else {
            throw XCTSkip("Fixture server not running on \(fixtureBaseURL)")
        }
        await resetFixture()

        let client = FixtureYouTubeTVClient(baseURL: fixtureBaseURL)
        let browse = PublicYouTubeBrowseClient()
        await browse.updateBaseURL(fixtureBaseURL)
        let appState = await MainActor.run {
            AppState(
                defaults: UserDefaults(suiteName: "YouTubeTVTests.SignIn.\(UUID().uuidString)")!,
                publicBrowseClient: browse,
                youTubeTV: client
            )
        }
        let signedOut = await appState.activeAccount
        XCTAssertNil(signedOut)

        let challenge = try await appState.requestSignInCode()
        XCTAssertEqual(challenge.userCode, FixtureYouTubeTVClient.userCode)
        XCTAssertEqual(challenge.verificationURL.absoluteString, "https://example.org/device")

        let accountA = try await appState.finishSignIn(challenge: challenge)
        XCTAssertEqual(accountA.id, "acct_a")
        var active = await appState.activeAccount
        XCTAssertEqual(active?.id, "acct_a")

        // Add Account B, then go back to A: the app asks the client, never a stored token.
        _ = try await client.signInAs("acct_b")
        await appState.switchAccount(to: "acct_a")
        active = await appState.activeAccount
        XCTAssertEqual(active?.id, "acct_a")
        let guestRating = await appState.videoRating(id: "vid_guest_only")
        XCTAssertEqual(guestRating, .none, "Account A must not see Account B's rating")

        await appState.switchAccount(to: "acct_b")
        active = await appState.activeAccount
        XCTAssertEqual(active?.id, "acct_b")

        // Signing the active account out never switches to another one on the user's behalf.
        await appState.signOutActiveAccount()
        active = await appState.activeAccount
        XCTAssertNil(active)
        let remaining = try await client.accounts()
        XCTAssertEqual(remaining.map(\.id), ["acct_a"], "Account A stays signed in")

        await appState.switchAccount(to: "acct_a")
        active = await appState.activeAccount
        XCTAssertEqual(active?.id, "acct_a")
    }

    // MARK: 2. Watch Progress: Pause, Seek, Exit, Relaunch, Cross-Device Resume & Account Isolation

    func testWatchProgressPauseSeekExitRelaunchAndCrossDeviceResume() async throws {
        guard await isFixtureReachable() else {
            throw XCTSkip("Fixture server not running on \(fixtureBaseURL)")
        }
        await resetFixture()

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("yt-progress-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let video = YouTubeVideo(id: "vid_alpine_4k", title: "Dolomites", channelTitle: "Alpine Frame", durationSeconds: 860)

        // Device 1 (Apple TV) with deterministic remote fixture sink
        let device1Store = LocalDeviceProgressStore(fileURL: tmpFile)
        let sink = HTTPAccountWatchProgressSink(baseURL: fixtureBaseURL)
        let device1Engine = WatchProgressEngine(localStore: device1Store, remoteSink: sink)

        await device1Engine.beginSession(accountID: "acct_a", video: video, startPosition: 0, duration: 860)
        await device1Engine.tick(position: 95, duration: 860)
        await device1Engine.recordPause(position: 120, duration: 860)
        await device1Engine.recordSeek(from: 120, to: 310, duration: 860)
        await device1Engine.endSession(position: 342, duration: 860, reason: "exit")

        // Verify relaunch on same Apple TV (fresh WatchProgressEngine reading persisted file)
        let relaunchedStore = LocalDeviceProgressStore(fileURL: tmpFile)
        let relaunchedEngine = WatchProgressEngine(localStore: relaunchedStore, remoteSink: UnsupportedOfficialYouTubeProgressSink())
        let localResume = await relaunchedEngine.resumeRecord(accountID: "acct_a", videoID: "vid_alpine_4k")
        XCTAssertNotNil(localResume)
        XCTAssertEqual(localResume?.positionSeconds ?? 0, 342, accuracy: 0.5)

        // Verify Cross-Device Resume on Device 2 (empty local store, reading from remote fixture sink)
        let device2Engine = WatchProgressEngine(localStore: LocalDeviceProgressStore(fileURL: nil), remoteSink: sink)
        let crossDeviceResume = await device2Engine.resumeRecord(accountID: "acct_a", videoID: "vid_alpine_4k")
        XCTAssertNotNil(crossDeviceResume)
        XCTAssertEqual(crossDeviceResume?.positionSeconds ?? 0, 342, accuracy: 0.5)
        XCTAssertEqual(crossDeviceResume?.origin, .verifiedRemoteAccount)

        // Verify Strict Account Isolation: Account B must see ZERO progress from Account A
        let accountBResume = await device2Engine.resumeRecord(accountID: "acct_b", videoID: "vid_alpine_4k")
        XCTAssertNil(accountBResume)
        let accountBContinue = await device2Engine.continueWatching(accountID: "acct_b")
        XCTAssertTrue(accountBContinue.isEmpty)

        // Verify Completion (>=95%) & Rewatch reset when seeking back out of tail
        await device1Engine.beginSession(accountID: "acct_a", video: video, startPosition: 342, duration: 860)
        await device1Engine.tick(position: 830, duration: 860) // 96.5% -> completed
        let completedRec = await device1Engine.resumeRecord(accountID: "acct_a", videoID: "vid_alpine_4k")
        XCTAssertEqual(completedRec?.isCompleted, true)

        await device1Engine.recordSeek(from: 830, to: 45, duration: 860) // rewatch!
        let rewatchedRec = await device1Engine.resumeRecord(accountID: "acct_a", videoID: "vid_alpine_4k")
        XCTAssertEqual(rewatchedRec?.isCompleted, false)
        XCTAssertEqual(rewatchedRec?.positionSeconds ?? 0, 45, accuracy: 0.5)
    }

    // MARK: 3. Stream Resolver Seam: Credential-Free Invariant, TTL Cache & Circuit Breaker

    /// A Continue Watching card read "4 min left" beside a 3:24 badge: the time left was rounded up.
    func testTimeLeftRoundsToTheNearestMinuteAndNeverPastTheVideosLength() {
        func left(_ position: Double, of duration: Double) -> String {
            WatchProgressRecord(
                accountID: "acct", videoID: "v", title: "T", channelTitle: "C",
                positionSeconds: position, durationSeconds: duration, isCompleted: false, origin: .localDeviceOnly
            ).remainingLabel
        }
        XCTAssertEqual(left(4, of: 204), "3 min left", "3:20 left of 3:24")
        XCTAssertEqual(left(5, of: 220), "3 min left", "3:35 left of 3:40 rounds to 4, more than the video has")
        XCTAssertEqual(left(0, of: 329), "5 min left", "5:29 rounds down")
        XCTAssertEqual(left(60, of: 400), "6 min left", "5:40 rounds up")
        XCTAssertEqual(left(10, of: 55), "1 min left", "Under a minute is still one")
        XCTAssertEqual(left(175, of: 204), "Watched", "Under 30 s left")
    }

    func testStreamResolverCredentialFreeCacheAndCircuitBreaker() async throws {
        guard await isFixtureReachable() else {
            throw XCTSkip("Fixture server not running on \(fixtureBaseURL)")
        }
        await resetFixture()

        let adapter = HTTPStreamResolver(baseURL: fixtureBaseURL, failureThreshold: 3, cooldownSeconds: 30)
        let t0 = Date()

        // First resolve hits server
        let resolved1 = try await adapter.resolve(videoID: "vid_alpine_4k", preferredMaxHeight: 1080, now: t0)
        XCTAssertEqual(resolved1.videoID, "vid_alpine_4k")
        XCTAssertEqual(resolved1.primaryFormat.height, 1080)

        // Second resolve within TTL uses cache
        let resolved2 = try await adapter.resolve(videoID: "vid_alpine_4k", preferredMaxHeight: 1080, now: t0.addingTimeInterval(60))
        XCTAssertEqual(resolved2.videoID, "vid_alpine_4k")

        // Verify server saw exactly 1 call and ZERO Authorization/Cookie headers
        let (statsData, _) = try await URLSession.shared.data(from: fixtureBaseURL.appendingPathComponent("debug/stats"))
        let stats = try XCTUnwrap(try JSONSerialization.jsonObject(with: statsData) as? [String: Any])
        let calls = try XCTUnwrap(stats["resolveCalls"] as? [[String: Any]])
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?["hadAuthHeader"] as? Bool, false)

        // Typed domain errors (age_restricted) do not trip transport circuit breaker
        await injectFault(path: "/v1/resolve/vid_synth_lab", status: 422, body: ["code": "age_restricted", "message": "Age gate"])
        do {
            _ = try await adapter.resolve(videoID: "vid_synth_lab", preferredMaxHeight: 1080, now: t0)
            XCTFail("Expected ageRestricted")
        } catch let err as StreamResolverError {
            XCTAssertEqual(err, .ageRestricted)
        }

        // 3 consecutive 503s trip circuit breaker -> 4th call fails fast with .circuitOpen
        await injectFault(path: "/v1/resolve/vid_tokyo_night", status: 503, body: ["code": "down"])
        for _ in 0..<3 {
            do {
                _ = try await adapter.resolve(videoID: "vid_tokyo_night", preferredMaxHeight: 1080, now: t0)
                XCTFail("Expected resolverUnavailable")
            } catch let err as StreamResolverError {
                if case .resolverUnavailable = err { } else { XCTFail("Unexpected error \(err)") }
            }
        }
        do {
            _ = try await adapter.resolve(videoID: "vid_tokyo_night", preferredMaxHeight: 1080, now: t0.addingTimeInterval(5))
            XCTFail("Expected circuitOpen")
        } catch let err as StreamResolverError {
            if case .circuitOpen = err { } else { XCTFail("Expected circuitOpen, got \(err)") }
        }
        await injectFault(path: "", clear: true)
    }

    // MARK: 4. Release-Safe Multi-Shelf Loading Through the Client

    func testReleaseSafeMultiShelfLoadAndAccountIsolation() async throws {
        let v = YouTubeVideo(id: "x", title: "T", channelTitle: "C", publishedYear: 2026)
        XCTAssertEqual(v.yearLabel, "2026") // Must never contain locale comma "2,026"

        guard await isFixtureReachable() else {
            throw XCTSkip("Fixture server not running on \(fixtureBaseURL)")
        }
        await resetFixture()

        // Two accounts are signed in, with B active.
        let client = FixtureYouTubeTVClient(baseURL: fixtureBaseURL, signedInAs: "acct_a")
        _ = try await client.signInAs("acct_b")
        let browse = PublicYouTubeBrowseClient()
        await browse.updateBaseURL(fixtureBaseURL)
        let appState = await MainActor.run {
            AppState(
                defaults: UserDefaults(suiteName: "YouTubeTVTests.Shelves.\(UUID().uuidString)")!,
                publicBrowseClient: browse,
                youTubeTV: client
            )
        }

        // Account A vs Account B load distinct shelves cleanly under Release (-O) optimization.
        await appState.switchAccount(to: "acct_a")
        let (subsA, plA, likesA, channelsA) = await MainActor.run {
            (appState.subscriptionsShelf.items, appState.playlistsShelf.items, appState.likedVideosShelf.items, appState.subscribedChannels)
        }
        XCTAssertGreaterThanOrEqual(subsA.count, 4, "Account A subscriptions must populate under Release -O")
        XCTAssertEqual(plA.count, 2, "Account A playlists must populate under Release -O")
        XCTAssertEqual(likesA.count, 3, "Account A liked videos must populate under Release -O")
        XCTAssertEqual(channelsA.count, 4)
        XCTAssertFalse(subsA.contains { $0.id == "vid_guest_only" })
        let playlist = try await appState.playlistVideos(id: "PL_weekend")
        XCTAssertEqual(playlist.map(\.id), ["vid_alpine_4k", "vid_tokyo_night", "vid_espresso_eng"])
        try await appState.rateVideo(id: "vid_swift_tvos", rating: .like)
        let swift = try XCTUnwrap(subsA.first { $0.id == "vid_swift_tvos" })
        let detailsA = try await appState.videoContext(for: swift)
        XCTAssertEqual(detailsA.rating, .like)
        XCTAssertFalse(detailsA.video.descriptionText.isEmpty)
        XCTAssertFalse(try XCTUnwrap(detailsA.relatedVideos).isEmpty)

        // Switch to Account B -> Account A's shelves must NOT leak into Account B
        await appState.switchAccount(to: "acct_b")
        let (subsB, plB, likesB, channelsB) = await MainActor.run {
            (appState.subscriptionsShelf.items, appState.playlistsShelf.items, appState.likedVideosShelf.items, appState.subscribedChannels)
        }
        XCTAssertEqual(subsB.map(\.id), ["vid_guest_only"])
        XCTAssertEqual(plB.map(\.id), ["PL_guest"])
        XCTAssertEqual(likesB.map(\.id), ["vid_guest_only"])
        XCTAssertEqual(channelsB.map(\.id), ["UC_guitar_fixture_000006"])
        let detailsB = try await appState.videoContext(for: swift)
        XCTAssertEqual(detailsB.rating, YouTubeTVRating.none, "Reading a rating after switching must use the new account")
    }

    /// The Home recommendation feed follows the account and appends continuations without
    /// repeating the video where two pages overlap.
    func testHomeRecommendationFeedFollowsTheAccount() async throws {
        guard await isFixtureReachable() else {
            throw XCTSkip("Fixture server not running on \(fixtureBaseURL)")
        }
        await resetFixture()
        let client = FixtureYouTubeTVClient(baseURL: fixtureBaseURL)
        let defaults = UserDefaults(suiteName: "YouTubeTVTests.Recommendations.\(UUID().uuidString)")!
        let browse = PublicYouTubeBrowseClient(baseURL: fixtureBaseURL)
        let appState = await MainActor.run { AppState(defaults: defaults, publicBrowseClient: browse, youTubeTV: client) }

        var feed = await appState.homeRecommendations
        XCTAssertEqual(feed, .empty(reason: "Sign in to see videos recommended for you."))

        await appState.refreshAllShelves()
        feed = await appState.homeRecommendations
        XCTAssertEqual(feed, .empty(reason: "Sign in to see videos recommended for you."), "Signed out, nothing is requested")

        _ = try await client.signInAs("acct_a")
        await appState.switchAccount(to: "acct_a")
        feed = await appState.homeRecommendations
        guard case .loaded = feed else { return XCTFail("Expected recommendations, got \(feed)") }
        var videos = await appState.recommendedVideos
        XCTAssertEqual(videos.count, 8)
        XCTAssertEqual(videos.first?.id, "vid_alpine_4k")

        await appState.loadMoreRecommendations()
        videos = await appState.recommendedVideos
        XCTAssertEqual(videos.count, 15)
        XCTAssertEqual(Set(videos.map(\.id)).count, videos.count)

        // A page that fails is tried again by itself once the network is back: a viewer already
        // on the last row has no focus move left that would ask for it.
        await injectFault(path: "/fixture/recommendations", status: 503)
        await appState.loadMoreRecommendations()
        videos = await appState.recommendedVideos
        XCTAssertEqual(videos.count, 15)
        await injectFault(path: "", clear: true)
        var waited = 0
        while await appState.recommendedVideos.count == 15, waited < 50 {
            try await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        videos = await appState.recommendedVideos
        XCTAssertEqual(videos.count, 22, "The failed page loads without another focus move")
        XCTAssertEqual(Set(videos.map(\.id)).count, videos.count)

        // A page YouTube rejects is not asked for again, by a timer or by focus, until the
        // viewer chooses Try Again.
        await injectFault(path: "/fixture/recommendations?page=3", status: 410)
        let before = await requestCount("/fixture/recommendations")
        await appState.loadMoreRecommendations()
        var stopped = await appState.recommendationPagingStopped
        XCTAssertTrue(stopped)
        try await Task.sleep(for: .milliseconds(1500))
        await appState.loadMoreRecommendations()
        let after = await requestCount("/fixture/recommendations")
        XCTAssertEqual(after - before, 1, "A rejected page is requested once")
        await injectFault(path: "", clear: true)
        await appState.loadMoreRecommendations(viewerRetry: true)
        stopped = await appState.recommendationPagingStopped
        XCTAssertFalse(stopped)
        videos = await appState.recommendedVideos
        XCTAssertEqual(videos.count, 24)
        XCTAssertEqual(Set(videos.map(\.id)).count, videos.count)
        let hasMore = await appState.hasMoreRecommendations
        XCTAssertFalse(hasMore)

        _ = try await client.signInAs("acct_b")
        await appState.switchAccount(to: "acct_b")
        feed = await appState.homeRecommendations
        guard case .empty = feed else { return XCTFail("Expected Account B's empty feed, got \(feed)") }
    }

    @MainActor private func recommendationState() async throws -> (AppState, UserDefaults) {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        await resetFixture()
        let client = FixtureYouTubeTVClient(baseURL: fixtureBaseURL, signedInAs: "acct_a")
        let name = "YouTubeTVTests.MovieFilter.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let browse = PublicYouTubeBrowseClient(baseURL: fixtureBaseURL, client: client)
        return (AppState(defaults: defaults, publicBrowseClient: browse, youTubeTV: client), defaults)
    }

    @MainActor func testEpisodesThatStandForTheirShowGetTheirNumbersOnce() async throws {
        let (state, _) = try await recommendationState()
        func item(_ id: String, show: String?) -> [String: Any] {
            var item: [String: Any] = ["id": id, "snippet": ["title": "Episode", "channelTitle": "Channel"]]
            item["fixtureShow"] = show
            return item
        }
        func found(_ id: String) -> [String: Any] {
            ["videoRenderer": ["videoId": id, "title": ["simpleText": "Other title"], "lengthText": ["simpleText": "15:06"],
                               "viewCountText": ["simpleText": "1.4M views"], "publishedTimeText": ["simpleText": "3 weeks ago"]]]
        }
        func shown(_ id: String) throws -> [String] {
            let video = state.numbers.filled(try XCTUnwrap(state.recommendedVideos.first { $0.id == id }))
            return [video.title, "\(Int(video.durationSeconds))", video.viewCountLabel, video.publishedLabel]
        }
        func waitForSearches(_ count: Int) async throws {
            for _ in 0..<100 where await requestCount("POST /youtubei/v1/search") < count { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(200))
            let searches = await requestCount("POST /youtubei/v1/search")
            XCTAssertEqual(searches, count)
        }
        await injectFault(path: "/fixture/recommendations?page=0", status: 200, body: ["items": [
            item("vid_alpine_4k", show: "PL_weekend"), item("dLED8z8tMhQ", show: "PL_other"), item("0V-4lQYNugA", show: "PL_other"),
            item("cTsWB9QfGIU", show: nil), item("vid_tokyo_night", show: "PL_weekend"),
        ]])
        await injectFault(path: "/youtubei/v1/search", status: 503)
        await state.switchAccount(to: "acct_a")
        // The show's page has the first one and the last one.
        try await waitForSearches(2)
        XCTAssertNotEqual(try shown("vid_tokyo_night")[1], "0")
        XCTAssertNotEqual(try shown("vid_alpine_4k")[1], "0")
        XCTAssertEqual(try shown("dLED8z8tMhQ"), ["Episode", "0", "", ""])

        await injectFault(path: "/youtubei/v1/search", status: 200, body: ["contents": ["items": [found("dLED8z8tMhQ")]]])
        await state.refreshAllShelves(forceRefresh: true)
        try await waitForSearches(4)
        XCTAssertEqual(try shown("dLED8z8tMhQ"), ["Episode", "906", "1.4M", "3w ago"])
        for id in ["0V-4lQYNugA", "cTsWB9QfGIU"] { XCTAssertEqual(try shown(id), ["Episode", "0", "", ""]) }

        await state.refreshAllShelves(forceRefresh: true)
        try await waitForSearches(4)
    }

    @MainActor func testMarkWatchedBelongsToOneViewerAndNeverReportsPlayback() async throws {
        let (state, _) = try await recommendationState()
        let id = UUID().uuidString
        let card: [String: Any] = [
            "id": id, "snippet": ["title": "Partial"], "contentDetails": ["duration": "PT10M"],
            "fixtureWatch": ["percent": 50, "resumeSeconds": 300],
        ]
        await injectFault(path: "/fixture/recommendations?page=0", status: 200, body: ["items": [card]])
        await injectFault(path: "/fixture/history?page=0", status: 200, body: ["items": [card]])
        let guest = YouTubeVideo(id: id, title: "Guest", channelTitle: "Channel")
        let guestMenu = state.videoActions(for: guest)
        XCTAssertTrue(guestMenu.canMarkWatched)
        XCTAssertFalse(guestMenu.canMarkNotInterested)
        await state.markWatched(guestMenu)
        XCTAssertTrue(state.completedVideoIDs.contains(id))

        await state.switchAccount(to: "acct_a")
        let video = try XCTUnwrap(state.recommendedVideos.first)
        XCTAssertTrue(state.continueWatching.contains { $0.videoID == id })
        XCTAssertFalse(state.completedVideoIDs.contains(id))
        XCTAssertFalse(state.videoActions(for: video).canMarkNotInterested, "The same video on another shelf")
        let menu = state.videoActions(for: video, recommended: true)
        XCTAssertTrue(menu.canMarkWatched)
        await state.markWatched(menu)
        XCTAssertTrue(state.completedVideoIDs.contains(id))
        XCTAssertFalse(state.videoActions(for: video).canMarkWatched)
        XCTAssertTrue(state.recommendedVideos.contains { $0.id == id })
        XCTAssertFalse(state.continueWatching.contains { $0.videoID == id })
        XCTAssertNil(state.progressByVideoID[id])
        await state.refreshAllShelves()
        XCTAssertTrue(state.completedVideoIDs.contains(id))
        XCTAssertEqual(state.watchHistory.items.first?.id, id)
        let point = await state.progressEngine.resumeRecord(accountID: "acct_a", videoID: id)
        XCTAssertEqual(point?.origin, .localDeviceOnly)
        XCTAssertEqual(ResumePoint.seconds(local: point, account: nil, duration: 600), 0)
        for path in ["/api/stats/playback", "/api/stats/watchtime", "POST /fixture/not-interested"] {
            let count = await requestCount(path)
            XCTAssertEqual(count, 0)
        }
        let live = YouTubeVideo(id: "live", title: "Live", channelTitle: "Channel", isLive: true)
        XCTAssertFalse(state.videoActions(for: live).canMarkWatched)
        let upcoming = YouTubeTVMapping.video(.init(id: "upcoming", title: "Soon", isUpcoming: true))
        XCTAssertFalse(state.videoActions(for: upcoming).canMarkWatched)
        let restored = try JSONDecoder().decode(YouTubeVideo.self, from: JSONEncoder().encode(upcoming))
        XCTAssertFalse(state.videoActions(for: restored).canMarkWatched)
        await state.progressEngine.clearAccountProgress(accountID: "guest")
        _ = await state.signOutActiveAccount()
        await state.markWatched(menu)
        let cleared = await state.progressEngine.resumeRecord(accountID: "acct_a", videoID: id)
        XCTAssertNil(cleared, "A stale menu cannot recreate signed-out data")
        await resetFixture()
    }

    @MainActor func testNotInterestedRequiresConfirmationStaysOffHomeAndPreservesExplicitQueues() async throws {
        let (state, _) = try await recommendationState()
        let endpoint = "/fixture/not-interested"
        let ids = ["current", "unwanted", "phone", "next"]
        await injectFault(path: "/fixture/recommendations?page=0", status: 200,
                          body: ["items": ids.map { ["id": $0] }, "nextPage": 1])
        await injectFault(path: "/fixture/recommendations?page=1", status: 200,
                          body: ["items": [["id": "unwanted"], ["id": "other"]]])
        await state.switchAccount(to: "acct_a")
        let cards = state.recommendedVideos
        let unwanted = try XCTUnwrap(cards.first { $0.id == "unwanted" })
        let menu = state.videoActions(for: unwanted, recommended: true)
        XCTAssertTrue(menu.canMarkNotInterested)
        await state.markNotInterested(state.videoActions(for: unwanted))
        let before = await requestCount("POST " + endpoint)
        XCTAssertEqual(before, 0)
        await injectFault(path: endpoint, status: 200, body: ["processed": false])
        await state.markNotInterested(menu)
        XCTAssertEqual(state.videoActionError, .unavailable)
        XCTAssertEqual(state.recommendedVideos.map(\.id), ids)
        state.videoActionError = nil
        await injectFault(path: endpoint, status: 503)
        await state.markNotInterested(menu)
        XCTAssertEqual(state.videoActionError, .feedback)
        XCTAssertEqual(state.recommendedVideos.map(\.id), ids)
        state.videoActionError = nil
        await injectFault(path: endpoint, delayMs: 200)
        let submission = Task { await state.markNotInterested(menu) }
        for _ in 0..<100 where state.videoActions(for: unwanted, recommended: true).canMarkNotInterested {
            try await Task.sleep(for: .milliseconds(5))
        }
        await state.markNotInterested(menu)
        await state.loadMoreRecommendations()
        await submission.value
        let after = await requestCount("POST " + endpoint)
        XCTAssertEqual(after, 3, "Exactly one submission while an action is in flight")
        XCTAssertNil(state.videoActionError)
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["current", "phone", "next", "other"])
        XCTAssertFalse(state.videoActions(for: unwanted, recommended: true).canMarkNotInterested)
        await state.refreshAllShelves()
        XCTAssertFalse(state.recommendedVideos.contains { $0.id == unwanted.id })

        state.setSponsorBlockEnabled(false)
        let current = try XCTUnwrap(cards.first)
        state.startPlayback(video: current, queue: .recommended(cards))
        defer { state.exitPlayback() }
        state.handleLoungeCommand(.addVideo(videoID: "phone"))
        for video in cards where ["phone", "current", "next"].contains(video.id) {
            await state.markNotInterested(state.videoActions(for: video, recommended: true))
        }
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "phone"])
        state.startPlayback(video: current, queue: cards)
        XCTAssertEqual(state.activeQueue.map(\.id), ids)
        await resetFixture()
    }

    func testFeedbackUsesTheVisibleOccurrenceAfterFilteringDuplicateListings() throws {
        let short = YouTubeTVVideo(id: "same", title: "Short", isShort: true)
        let regular = YouTubeTVVideo(id: "same", title: "Video")
        let feed = RecommendationFeed(page: .init(sections: [
            .init(title: nil, items: [.video(short), .video(regular)]),
        ]))
        let shown = try XCTUnwrap(feed.videos(hidingMovies: false) { !$0.isShort }.first)
        XCTAssertEqual(feed.card(for: shown), regular)
        XCTAssertNil(feed.card(for: .init(id: "same", title: "Stale", channelTitle: "")))
    }

    @MainActor func testNotInterestedCannotCrossAnAccountSwitchAndBack() async throws {
        let (state, _) = try await recommendationState()
        let client = try XCTUnwrap(state.youTubeTV as? FixtureYouTubeTVClient)
        _ = try await client.signInAs("acct_b")
        await state.switchAccount(to: "acct_a")
        let item = try XCTUnwrap(state.recommendedVideos.first)
        let menu = state.videoActions(for: item, recommended: true)
        await injectFault(path: "/fixture/not-interested", delayMs: 700)
        let sending = Task { await state.markNotInterested(menu) }
        for _ in 0..<100 {
            if await requestCount("POST /fixture/not-interested") > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await state.switchAccount(to: "acct_b")
        await state.switchAccount(to: "acct_a")
        await sending.value
        await state.markNotInterested(menu)
        let count = await requestCount("POST /fixture/not-interested")
        XCTAssertEqual(count, 1)
        XCTAssertNil(state.videoActionError)
        XCTAssertTrue(state.recommendedVideos.contains { $0.id == item.id })
        await resetFixture()
    }

    @MainActor func testOffersAndUnconfirmedMembershipNeverSurfaceWithMoviesEnabled() async throws {
        let (state, _) = try await recommendationState()
        state.setHideMovies(false)
        state.setSponsorBlockEnabled(false)
        let first: [[String: Any]] = [
            ["id": "current", "snippet": ["title": "First"]],
            ["id": "episode", "fixtureContentKind": "video", "fixtureAccess": "offer", "fixtureIsPlayable": true],
            ["id": "locked", "fixtureAccess": "members_only", "fixtureIsPlayable": false],
            ["id": "unknown", "fixtureAccess": "members_only"],
            ["id": "allowed", "fixtureAccess": "members_only", "fixtureIsPlayable": true],
            ["id": "late"], ["id": "duplicate"], ["id": "duplicate", "fixtureAccess": "offer"],
            ["id": "movie", "fixtureContentKind": "movie"],
        ]
        let next: [[String: Any]] = [
            ["id": "late", "fixtureAccess": "offer"],
            ["id": "allowed", "fixtureAccess": "members_only"],
            ["id": "more", "fixtureAccess": "members_only", "fixtureIsPlayable": true],
            ["id": "ordinary", "snippet": ["title": "Members Only — a movie review"]],
        ]
        await injectFault(path: "/fixture/recommendations?page=0", status: 200, body: ["items": first, "nextPage": 1])
        await injectFault(path: "/fixture/recommendations?page=1", status: 200, body: ["items": next])
        await state.switchAccount(to: "acct_a")
        let visible = state.recommendedVideos
        XCTAssertEqual(visible.map(\.id), ["current", "allowed", "late", "movie"])
        XCTAssertEqual(state.topShelfUpNext?.map(\.id), visible.map(\.id))
        state.startPlayback(video: try XCTUnwrap(visible.first), queue: .recommended(visible))
        state.handleLoungeCommand(.addVideo(videoID: "episode"))
        await state.loadMoreRecommendations()
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["current", "allowed", "movie", "ordinary"])
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "allowed", "movie"])
        XCTAssertEqual(state.filterVideos(visible).map(\.id), ["current", "allowed", "movie"])
        state.startPlayback(video: try XCTUnwrap(visible.first { $0.id == "late" }))
        XCTAssertEqual(state.activeVideo?.id, "current")
        state.exitPlayback()
        state.setHideMovies(true)
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["current", "allowed", "ordinary"])
        await state.switchAccount(to: "acct_a")
        XCTAssertTrue(state.recommendedVideos.contains { $0.id == "allowed" })
        let signedOut = await state.signOutActiveAccount()
        XCTAssertTrue(signedOut)
        XCTAssertFalse(state.filterVideos(visible).contains { $0.id == "allowed" })
        await resetFixture()
    }

    @MainActor func testHiddenHistoryKeepsProgressButNeverPublishesAnOffer() async throws {
        let (state, _) = try await recommendationState()
        await state.progressEngine.clearAccountProgress(accountID: "acct_a")
        let first: [String: Any] = [
            "id": "paid", "snippet": ["title": "Episode"], "fixtureWatch": ["resumeSeconds": 30],
            "contentDetails": ["duration": "PT10M"]
        ]
        let offer = ["id": "paid", "fixtureAccess": "offer"]
        await injectFault(path: "/fixture/history?page=0", status: 200, body: ["items": [first, offer], "nextPage": 1])
        await injectFault(path: "/fixture/history?page=1", status: 200, body: ["items": [["id": "free"]]])
        await state.switchAccount(to: "acct_a")
        XCTAssertEqual(state.filterShelf(state.watchHistory).items.map(\.id), ["free"])
        XCTAssertEqual(state.progressByVideoID["paid"]?.positionSeconds, 30)
        XCTAssertFalse(state.continueWatchingVideos.contains { $0.id == "paid" })
        XCTAssertFalse(state.topShelfContinueWatching.contains { $0.videoID == "paid" })
        await state.progressEngine.clearAccountProgress(accountID: "acct_a")
        await resetFixture()
    }

    @MainActor func testRecommendedSkipsHiddenAndOverlappingPagesWithoutLosingTheCursor() async throws {
        let (state, defaults) = try await recommendationState()
        XCTAssertTrue(state.hideMovies)
        state.setHideMovies(false)
        XCTAssertFalse(AppState(defaults: defaults, youTubeTV: state.youTubeTV).hideMovies)
        state.setHideMovies(true)
        XCTAssertTrue(AppState(defaults: defaults, youTubeTV: state.youTubeTV).hideMovies)
        let movie: [String: Any] = ["id": "film", "fixtureContentKind": "movie", "snippet": ["title": "North"]]
        let unknown: [String: Any] = ["id": "episode", "snippet": ["title": "Movie Night, Episode 2"], "contentDetails": ["duration": "PT2H"]]
        let ordinary: [String: Any] = ["id": "review", "fixtureContentKind": "video", "snippet": ["title": "North: Movie Review"]]
        await injectFault(path: "/fixture/recommendations?page=0", status: 200, body: ["items": [movie, ["id": "film"]], "nextPage": 1])
        await injectFault(path: "/fixture/recommendations?page=1", status: 200, body: ["items": [movie, unknown], "nextPage": 2])
        await injectFault(path: "/fixture/recommendations?page=2", status: 200, body: ["items": [unknown, movie], "nextPage": 3])
        await injectFault(path: "/fixture/recommendations?page=3", status: 410)

        await state.switchAccount(to: "acct_a")
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["episode"])
        XCTAssertEqual(state.topShelfUpNext?.map(\.id), ["film", "episode"])
        state.handleLoungeCommand(.addVideo(videoID: "film"))
        XCTAssertEqual(state.activeQueue.first?.title, "North")
        await state.loadMoreRecommendations()
        XCTAssertTrue(state.recommendationPagingStopped)
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["episode"])

        state.setHideMovies(false)
        state.setHideMovies(true)
        XCTAssertEqual(state.recommendationPageStop, .failed, "Changing a filter does not retry a refused cursor")
        await injectFault(path: "/fixture/recommendations?page=3", status: 200, body: ["items": [movie], "nextPage": 4])
        await injectFault(path: "/fixture/recommendations?page=4", status: 503)
        await state.loadMoreRecommendations(viewerRetry: true)
        XCTAssertFalse(state.recommendationPagingStopped, "The new cursor gets its own automatic retries")
        await injectFault(path: "/fixture/recommendations?page=4", status: 200, body: ["items": [ordinary], "nextPage": 1])
        for _ in 0..<60 where state.hasMoreRecommendations { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["episode", "review"])
        XCTAssertFalse(state.hasMoreRecommendations, "A cursor from an earlier page ends the list")
        let count = await requestCount("/fixture/recommendations")
        XCTAssertEqual(count, 7, "Only the two failed cursors repeat")
        state.setHideMovies(false)
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["film", "episode", "review"])
        await resetFixture()
    }

    @MainActor func testAutomaticRetryStillStopsAfterThreeHiddenPages() async throws {
        let (state, _) = try await recommendationState()
        state.setHideMovies(true)
        let movie = ["id": "film", "fixtureContentKind": "movie"]
        for page in 0...2 {
            await injectFault(path: "/fixture/recommendations?page=\(page)", status: 200, body: ["items": [movie], "nextPage": page + 1])
        }
        await injectFault(path: "/fixture/recommendations?page=3", status: 503)
        await injectFault(path: "/fixture/recommendations?page=4", status: 200, body: ["items": [["id": "next"]]])
        await state.switchAccount(to: "acct_a")
        state.setHideLiveContent(true)
        await state.loadMoreRecommendations()
        await injectFault(path: "/fixture/recommendations?page=3", status: 200, body: ["items": [movie], "nextPage": 4])
        for _ in 0..<60 where state.hasMoreRecommendations && !state.recommendationPagingStopped {
            try await Task.sleep(for: .milliseconds(50))
        }
        let attempts = await requestCount("/fixture/recommendations")
        XCTAssertEqual(attempts, 5, "Four pages and one retry, even if filters and focus change during backoff")
        XCTAssertEqual(state.recommendationPageStop, .noNewVideos)
        XCTAssertTrue(state.recommendedVideos.isEmpty)
        await state.loadMoreRecommendations(viewerRetry: true)
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["next"])
        await resetFixture()
    }

    @MainActor func testRestoringAMovieDuringRefillDoesNotCountItAsANewVideo() async throws {
        let (state, _) = try await recommendationState()
        state.setHideMovies(false)
        let movie = ["id": "film", "fixtureContentKind": "movie"]
        await injectFault(path: "/fixture/recommendations?page=0", status: 200, body: ["items": [movie], "nextPage": 1])
        await injectFault(path: "/fixture/recommendations?page=1", status: 200, body: ["items": [movie], "nextPage": 2], delayMs: 350)
        await injectFault(path: "/fixture/recommendations?page=2", status: 200, body: ["items": [["id": "next"]]])
        await state.switchAccount(to: "acct_a")
        state.setHideMovies(true)
        for _ in 0..<50 where !state.isLoadingMoreRecommendations { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(state.isLoadingMoreRecommendations)
        state.setHideMovies(false)
        for _ in 0..<100 where state.isLoadingMoreRecommendations { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["film", "next"])
        await resetFixture()
    }

    @MainActor func testLaterMovieSignalOnlyRemovesTheVideoFromRecommended() async throws {
        let (state, _) = try await recommendationState()
        await state.progressEngine.clearAccountProgress(accountID: "acct_a")
        let first: [String: Any] = ["id": "vid_alpine_4k", "snippet": ["title": "First title"]]
        let movie = ["id": "vid_alpine_4k", "fixtureContentKind": "movie"]
        let next = ["id": "vid_synth_lab", "snippet": ["title": "Synth"]] as [String: Any]
        await injectFault(path: "/fixture/recommendations?page=0", status: 200, body: ["items": [first], "nextPage": 1])
        await injectFault(path: "/fixture/recommendations?page=1", status: 200, body: ["items": [movie, next], "nextPage": 2])
        await injectFault(path: "/fixture/history?page=0", status: 200, body: ["items": [movie]])
        state.setHideMovies(true)
        await state.switchAccount(to: "acct_a")
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["vid_alpine_4k"])
        await state.loadMoreRecommendations()
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["vid_synth_lab"], "A replacement is a new visible card even if the count stays the same")
        let history = state.filterShelf(state.watchHistory).items
        XCTAssertEqual(history.first?.contentKind, "movie")
        XCTAssertEqual(state.filterVideos(history).map(\.id), ["vid_alpine_4k"])
        XCTAssertTrue(state.filterShelf(state.likedVideosShelf).items.contains { $0.id == "vid_alpine_4k" })
        state.setHideMovies(false)
        XCTAssertEqual(state.recommendedVideos.map(\.title), ["First title", "Synth"])
        await resetFixture()
    }

    @MainActor func testLateMovieSignalsUpdateOnlyTheRecommendedQueue() async throws {
        let (state, _) = try await recommendationState()
        state.setSponsorBlockEnabled(false)
        state.setHideMovies(true)
        let ids = ["current", "film", "next", "requested"]
        let first = ids.map { ["id": $0] }
        let movies = ["current", "film", "requested"].map { ["id": $0, "fixtureContentKind": "movie"] }
        await injectFault(path: "/fixture/recommendations?page=0", status: 200, body: ["items": first, "nextPage": 1])
        await injectFault(path: "/fixture/recommendations?page=1", status: 200, body: ["items": movies])
        await state.switchAccount(to: "acct_a")
        let snapshot = state.recommendedVideos
        let selected = try XCTUnwrap(snapshot.first)
        state.startPlayback(video: selected, queue: .recommended(snapshot))
        defer { state.exitPlayback() }
        state.handleLoungeCommand(.addVideo(videoID: "requested"))
        XCTAssertEqual(state.activeQueue.map(\.id), ids)
        await state.loadMoreRecommendations()
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["next"])
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "next", "requested"])
        state.retryPlayback()
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "next", "requested"])

        state.startPlayback(video: selected, queue: .recommended(snapshot), explicitStartPosition: 0)
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "next"], "Details opened before the page arrived")
        state.handleLoungeCommand(.addVideo(videoID: "film"))
        state.playNextInQueue()
        XCTAssertEqual(state.activeVideo?.id, "next")
        XCTAssertEqual(state.activeQueue.map(\.id), ["next", "film"], "Keep an explicit phone addition")
        state.startPlayback(video: selected, queue: snapshot)
        XCTAssertEqual(state.activeQueue.map(\.id), ids, "The same videos on another shelf stay playable")
        await resetFixture()
    }

    @MainActor func testPhoneCanAdvanceFromAMovieRemovedFromRecommended() async throws {
        let (state, _) = try await recommendationState()
        state.setSponsorBlockEnabled(false)
        state.setHideMovies(true)
        await injectFault(path: "/fixture/recommendations?page=0", status: 200,
                          body: ["items": [["id": "current"], ["id": "film"], ["id": "unrelated"]], "nextPage": 1])
        await injectFault(path: "/fixture/recommendations?page=1", status: 200,
                          body: ["items": [["id": "film", "fixtureContentKind": "movie"]]])
        await state.switchAccount(to: "acct_a")
        let queue = state.recommendedVideos
        state.startPlayback(video: try XCTUnwrap(queue.first), queue: .recommended(queue))
        defer { state.exitPlayback() }
        await state.loadMoreRecommendations()
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "unrelated"])
        state.handleLoungeCommand(.setPlaylist(videoID: "film", currentTime: 0, listID: nil))
        state.handleLoungeCommand(.addVideo(videoID: "next"))
        XCTAssertEqual(state.activeVideo?.id, "film")
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "film", "next"])
        state.handleLoungeCommand(.next)
        XCTAssertEqual(state.activeVideo?.id, "next")
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "film", "next"])
        XCTAssertEqual(state.recommendedVideos.map(\.id), ["current", "unrelated"])

        state.startPlayback(video: queue[0], queue: queue)
        state.handleLoungeCommand(.addVideo(videoID: "unrelated"))
        state.handleLoungeCommand(.setPlaylist(videoID: "new", currentTime: 0, listID: nil))
        state.handleLoungeCommand(.next)
        XCTAssertEqual(state.activeVideo?.id, "unrelated", "Keep a phone addition even when it was also in the local queue")
        await resetFixture()
    }

    // MARK: 5. YouTube Lounge Protocol & Bidirectional Player Control

    @MainActor func testPhoneNextStaysInTheCurrentSessionAndPlaylist() throws {
        let name = "YouTubeTVTests.PhoneQueue.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        let state = AppState(defaults: defaults, streamResolver: BlockedStreamResolver(error: CancellationError()))
        defer { state.exitPlayback() }
        state.handleLoungeCommand(.setPlaylist(videoID: "stopped", currentTime: 0, listID: nil))
        state.handleLoungeCommand(.stopVideo)
        state.handleLoungeCommand(.setPlaylist(videoID: "current", currentTime: 0, listID: nil))
        state.handleLoungeCommand(.addVideo(videoID: "next"))
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "next"])
        state.handleLoungeCommand(.next)
        XCTAssertEqual(state.activeVideo?.id, "next")

        state.handleLoungeCommand(.setPlaylist(videoID: "a", currentTime: 0, listID: "P"))
        state.handleLoungeCommand(.addVideo(videoID: "b"))
        XCTAssertEqual(state.activeQueue.map(\.id), ["a", "b"])
        state.handleLoungeCommand(.setPlaylist(videoID: "c", currentTime: 0, listID: "Q"))
        state.handleLoungeCommand(.addVideo(videoID: "d"))
        state.handleLoungeCommand(.setPlaylist(videoID: "c", currentTime: 8, listID: "Q"))
        XCTAssertEqual(state.activeQueue.map(\.id), ["c", "d"])
        state.handleLoungeCommand(.next)
        XCTAssertEqual(state.activeVideo?.id, "d")
        XCTAssertEqual(state.currentLoungeSnapshot().listID, "Q")
        XCTAssertEqual(state.currentLoungeSnapshot().currentIndex, 1)

        state.handleLoungeCommand(.setPlaylist(videoID: "c", currentTime: 0, listID: nil))
        state.handleLoungeCommand(.next)
        XCTAssertEqual(state.activeVideo?.id, "c")
        XCTAssertNil(state.currentLoungeSnapshot().listID)
    }

    func testLoungeWireFramingAndFormatting() async {
        XCTAssertEqual(LoungeWire.formatPairingCode("123456789012"), "123 456 789 012")
        for time in ["nan", "inf", "1e40", "-1"] {
            XCTAssertEqual(LoungeWire.decodeCommand(from: .init(aid: 1, commandName: "seekTo", payload: ["newTime": time])), .noop)
        }
        XCTAssertEqual(LoungeWire.decodeCommand(from: .init(aid: 1, commandName: "addVideo", payload: ["videoId": "a/b"])), .noop)

        // Multi-line Closure BrowserChannel chunk split mid-frame across two streaming packets
        let chunkBody = "[\n[0,[\"c\",\"SID_LIVE\",\"\",8]],\n[1,[\"S\",\"GSESS_LIVE\"]],\n[2,[\"loungeStatus\",{\"devices\":\"[{\\\"type\\\":\\\"LOUNGE_SCREEN\\\",\\\"name\\\":\\\"Apple TV\\\"},{\\\"type\\\":\\\"REMOTE_CONTROL\\\",\\\"name\\\":\\\"Fixture Phone\\\"}]\"}]]\n]\n"
        let framed = "\(chunkBody.count)\n\(chunkBody)"
        let splitIdx = framed.index(framed.startIndex, offsetBy: 25)

        var streamBuf = String(framed[..<splitIdx])
        XCTAssertTrue(LoungeWire.consumeStreamingChunks(from: &streamBuf).isEmpty, "Incomplete chunk must wait for remaining bytes")

        streamBuf.append(String(framed[splitIdx...]))
        let parsed = LoungeWire.consumeStreamingChunks(from: &streamBuf)
        XCTAssertTrue(streamBuf.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let hs = LoungeWire.extractHandshake(from: parsed)
        XCTAssertEqual(hs?.sid, "SID_LIVE")
        XCTAssertEqual(hs?.gsessionID, "GSESS_LIVE")
        XCTAssertEqual(hs?.maxAID, 2)
        XCTAssertEqual(LoungeWire.decodeCommand(from: parsed[2]), .loungeStatus(remoteNames: ["Fixture Phone"]))

        // Command framing & outbound field builders
        let raw = """
        64
        [[1,["setPlaylist",{"videoId":"vid_alpine_4k","currentTime":"42"}]],[2,["seekTo",{"newTime":"120"}]],[3,["pause",{}]]]
        """
        let receiver = LoungeReceiver(credentialStore: InMemoryLoungeStore())
        let commands = await receiver.ingestFrame(raw)
        XCTAssertEqual(commands, [
            .setPlaylist(videoID: "vid_alpine_4k", currentTime: 42, listID: nil),
            .seekTo(seconds: 120),
            .pause,
        ])

        let activeFields = Dictionary(uniqueKeysWithValues: LoungeWire.nowPlayingFields(
            snapshot: LoungePlaybackSnapshot(videoID: "vid_alpine_4k", currentTime: 12.5, duration: 20, state: .playing, cpn: "cpn1"),
            ofs: 3
        ))
        XCTAssertEqual(activeFields["req0__sc"], "nowPlaying")
        XCTAssertEqual(activeFields["req0_videoId"], "vid_alpine_4k")
        XCTAssertEqual(activeFields["req0_state"], "1")
        XCTAssertEqual(activeFields["req0_currentTime"], "12.500")
        XCTAssertEqual(activeFields["req0_duration"], "20.000")
        XCTAssertEqual(activeFields["ofs"], "3")

        let idleFields = Dictionary(uniqueKeysWithValues: LoungeWire.nowPlayingFields(snapshot: .idle, ofs: 4))
        XCTAssertEqual(idleFields["req0__sc"], "nowPlaying")
        XCTAssertNil(idleFields["req0_videoId"], "Idle nowPlaying must omit videoId so remotes flush cleanly")
    }

    func testLoungePairedRemoteLivePlayerAndReconnectResumeFixture() async throws {
        guard await isFixtureReachable() else {
            throw XCTSkip("Fixture server not running on \(fixtureBaseURL)")
        }
        await resetFixture()

        let loungeURL = fixtureBaseURL.appendingPathComponent("api/lounge")
        try await runPairedRemoteLifecycleScenario(loungeBaseURL: loungeURL, testScreenSIDRecovery: true)
    }

    func testLiveYouTubeLoungePairedRemoteEndToEnd() async throws {
        guard ProcessInfo.processInfo.environment["YT_RUN_LIVE_LOUNGE"] == "1" else {
            throw XCTSkip("Set YT_RUN_LIVE_LOUNGE=1 to run against live https://www.youtube.com/api/lounge")
        }
        guard await isFixtureReachable() else {
            throw XCTSkip("Local fixture server needed for sample MP4 stream on \(fixtureBaseURL)")
        }
        try await runPairedRemoteLifecycleScenario(loungeBaseURL: LoungeWire.baseURL, testScreenSIDRecovery: false)
    }

    /// Runs the full paired-remote ↔ real `AVPlayerPlaybackEngine` sequence against either
    /// the local Lounge fixture relay or live `https://www.youtube.com/api/lounge`:
    /// 1. Pair remote via 12-digit code and connect BindChannel on both sides
    /// 2. Start playback on TV -> remote receives `nowPlaying`
    /// 3. Remote requests `getNowPlaying` -> TV replies with live video & position
    /// 4. Remote pauses & resumes -> TV reports `onStateChange` (`state=2`, then `state=1`)
    /// 5. TV performs a local seek -> remote observes updated `currentTime`
    /// 6. Remote saves position, disconnects, refreshes token, and reconnects
    /// 7. TV exits (emits empty idle `nowPlaying`) and restarts video at `0s`
    /// 8. Reconnected remote sends `seekTo(savedPoint)` -> real `AVPlayer` seeks back and confirms via `onStateChange`
    private func runPairedRemoteLifecycleScenario(loungeBaseURL: URL, testScreenSIDRecovery: Bool) async throws {
        let loungeStore = InMemoryLoungeStore()
        if testScreenSIDRecovery {
            // An old TV may still have an unexpired token, but it cannot bind without a secret.
            loungeStore.saveIdentity(.init(screenID: "legacy", screenIDSecret: nil, deviceID: "old", screenName: "TV", tokenExpiresAt: .distantFuture))
            loungeStore.saveLoungeToken("legacy")
        }
        let receiver = LoungeReceiver(baseURL: loungeBaseURL, credentialStore: loungeStore)
        let base = fixtureBaseURL
        let appState = await MainActor.run {
            AppState(
                defaults: UserDefaults(suiteName: "YouTubeTVTests.Lounge.\(UUID().uuidString)")!,
                playbackEngine: AVPlayerPlaybackEngine(),
                loungeReceiver: receiver,
                publicBrowseClient: PublicYouTubeBrowseClient(baseURL: base),
                sponsorBlockClient: SponsorBlockClient(baseURL: base),
                loungeProgressTickInterval: 2.0,
                youTubeTV: FixtureYouTubeTVClient(baseURL: base),
                // Both Lounge scenarios play local media, even when the relay is live.
                streamResolver: HTTPStreamResolver(baseURL: base)
            )
        }

        let remote = TestLoungeRemoteClient(baseURL: loungeBaseURL, remoteName: "QA Paired Remote")
        defer {
            Task {
                await remote.disconnect()
                await receiver.stopListening()
                await MainActor.run { appState.exitPlayback() }
            }
        }

        // 1. TV generates 12-digit pairing code and connects /bc/bind as LOUNGE_SCREEN
        await appState.requestLoungePairingCode()
        let code = await MainActor.run { appState.loungePairingCode }
        let unwrappedCode = try XCTUnwrap(code, "TV must obtain a 12-digit Lounge pairing code")
        XCTAssertEqual(unwrappedCode.filter(\.isNumber).count, 12)

        // Pair remote using that 12-digit code and connect as REMOTE_CONTROL
        let pairedScreen = try await remote.pair(pairingCode: unwrappedCode)
        XCTAssertFalse(pairedScreen.screenID.isEmpty)
        try await remote.connect()

        // Confirm TV observes the paired remote
        let remoteSeenDeadline = Date().addingTimeInterval(8)
        while Date() < remoteSeenDeadline {
            let remotes = await receiver.remotes()
            if !remotes.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let connectedRemotes = await receiver.remotes()
        XCTAssertFalse(connectedRemotes.isEmpty, "TV LoungeReceiver should observe paired remote presence")

        // 2. Start playing real 20s MP4 on TV -> remote observes initial nowPlaying
        // YouTube clears the last two padding bits, so 001 and 002 both arrive as 000.
        let primaryVideoID = testScreenSIDRecovery ? "vid_alpine_4k" : "fixture_000"
        let secondaryVideoID = testScreenSIDRecovery ? "vid_synth_lab" : "fixture_004"
        let idxBeforeStart = await remote.eventCount()
        let video = YouTubeVideo(id: primaryVideoID, title: "Dolomites", channelTitle: "Alpine Frame", durationSeconds: 20)
        await MainActor.run {
            appState.startPlayback(video: video, explicitStartPosition: 0)
        }

        let initialNP = await remote.waitForEvent(afterIndex: idxBeforeStart, timeoutSeconds: 12) { ev in
            ev.commandName == "nowPlaying" && ev.payload["videoId"] == primaryVideoID && ev.payload["state"] == "1"
        }
        XCTAssertNotNil(initialNP, "Paired remote must observe initial nowPlaying when video starts")

        // Let real AVPlayer advance briefly so live position > 0
        try await Task.sleep(for: .milliseconds(900))

        // 3. Remote requests live video & position via getNowPlaying
        let idxBeforeGetNP = await remote.eventCount()
        try await remote.sendGetNowPlaying()
        let polledNP = await remote.waitForEvent(afterIndex: idxBeforeGetNP, timeoutSeconds: 10) { ev in
            ev.commandName == "nowPlaying" && ev.payload["videoId"] == primaryVideoID
        }
        let polledEvent = try XCTUnwrap(polledNP, "TV must answer getNowPlaying with live video and position")
        let polledTime = Double(polledEvent.payload["currentTime"] ?? "-1") ?? -1
        XCTAssertGreaterThan(polledTime, 0.2, "getNowPlaying should report advancing live playback position")
        let polledDuration = Double(polledEvent.payload["duration"] ?? "0") ?? 0
        XCTAssertGreaterThanOrEqual(polledDuration, 18.0)

        // 4. Observe pause and resume
        let idxBeforePause = await remote.eventCount()
        try await remote.sendPause()
        let pausedEv = await remote.waitForEvent(afterIndex: idxBeforePause, timeoutSeconds: 10) { ev in
            ev.commandName == "onStateChange" && ev.payload["state"] == "2"
        }
        XCTAssertNotNil(pausedEv, "Paired remote must observe pause (state=2)")

        let idxBeforeResume = await remote.eventCount()
        try await remote.sendPlay()
        let resumedEv = await remote.waitForEvent(afterIndex: idxBeforeResume, timeoutSeconds: 10) { ev in
            ev.commandName == "onStateChange" && ev.payload["state"] == "1"
        }
        XCTAssertNotNil(resumedEv, "Paired remote must observe resume (state=1)")

        // 5. Observe local TV seek (e.g. Siri Remote skip to 9.5s)
        let idxBeforeLocalSeek = await remote.eventCount()
        await MainActor.run { appState.seekPlayback(to: 9.5) }
        let localSeekEv = await remote.waitForEvent(afterIndex: idxBeforeLocalSeek, timeoutSeconds: 10) { ev in
            guard ev.commandName == "onStateChange",
                  let t = Double(ev.payload["currentTime"] ?? "-1") else { return false }
            return abs(t - 9.5) < 1.5
        }
        let confirmedLocalSeek = try XCTUnwrap(localSeekEv, "Paired remote must observe local TV seek to ~9.5s")
        let savedPosition = try XCTUnwrap(Double(confirmedLocalSeek.payload["currentTime"] ?? ""))
        XCTAssertEqual(savedPosition, 9.5, accuracy: 1.5)

        // Optional fixture-only check: expire the TV screen SID on the relay and confirm automatic re-handshake
        if testScreenSIDRecovery {
            let oldSID = await receiver.activeSessionIDs()?.sid
            var expReq = URLRequest(url: fixtureBaseURL.appendingPathComponent("debug/lounge/expire-sid"))
            expReq.httpMethod = "POST"
            expReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            expReq.httpBody = Data("{\"role\":\"LOUNGE_SCREEN\"}".utf8)
            _ = try await URLSession.shared.data(for: expReq)

            let recoverDeadline = Date().addingTimeInterval(8)
            while Date() < recoverDeadline {
                if let newSID = await receiver.activeSessionIDs()?.sid, newSID != oldSID { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            let recoveredSID = await receiver.activeSessionIDs()?.sid
            XCTAssertNotNil(recoveredSID)
            XCTAssertNotEqual(recoveredSID, oldSID, "LoungeReceiver must recover with a fresh SID after HTTP 400 Unknown SID")
        }

        // 6. TV exits playback (emits empty idle nowPlaying) while remote disconnects & reconnects
        let idxBeforeExit = await remote.eventCount()
        await MainActor.run { appState.exitPlayback() }
        let idleEv = await remote.waitForEvent(afterIndex: idxBeforeExit, timeoutSeconds: 10) { ev in
            ev.commandName == "nowPlaying" && (ev.payload["videoId"] ?? "").isEmpty
        }
        XCTAssertNotNil(idleEv, "Exiting playback must emit empty idle nowPlaying so remotes flush safely")

        await remote.disconnect()
        _ = try await remote.refreshToken()
        try await remote.connect()

        // 7. TV restarts the video from 0.0s (simulating fresh launch without saved position on TV)
        let idxBeforeRestart = await remote.eventCount()
        await MainActor.run {
            appState.startPlayback(video: video, explicitStartPosition: 0)
        }
        let restartedNP = await remote.waitForEvent(afterIndex: idxBeforeRestart, timeoutSeconds: 12) { ev in
            ev.commandName == "nowPlaying" && ev.payload["videoId"] == primaryVideoID && ev.payload["state"] == "1"
        }
        XCTAssertNotNil(restartedNP, "Reconnected remote must observe restarted video")

        // 8. Pause first so normal playback cannot advance to the target and mask a dropped seek.
        let beforeSeekPause = await remote.eventCount()
        try await remote.sendPause()
        let seekPause = await remote.waitForEvent(afterIndex: beforeSeekPause) { ev in
            ev.commandName == "onStateChange" && ev.payload["state"] == "2"
        }
        XCTAssertNotNil(seekPause, "Reconnected remote must pause the restarted video")
        let idxBeforeRemoteSeek = await remote.eventCount()
        try await remote.sendSeekTo(seconds: savedPosition)
        let seekConfirmedEv = await remote.waitForEvent(afterIndex: idxBeforeRemoteSeek, timeoutSeconds: 12) { ev in
            guard ev.commandName == "onStateChange",
                  let t = Double(ev.payload["currentTime"] ?? "-1") else { return false }
            return abs(t - savedPosition) < 1.8
        }
        XCTAssertNotNil(seekConfirmedEv, "TV must seek to saved point from reconnected remote and confirm via onStateChange")

        let livePlayerPos = await MainActor.run { appState.playerSnapshot.positionSeconds }
        XCTAssertEqual(livePlayerPos, savedPosition, accuracy: 2.0, "Real AVPlayer playhead must move to saved point")

        // 9. Remote-triggered setPlaylist with explicit start position (or pre-ready seekTo)
        let idxBeforeRemoteCast = await remote.eventCount()
        try await remote.sendSetPlaylist(videoID: secondaryVideoID, currentTime: 0)
        try await remote.sendSeekTo(seconds: 12.0)

        let castNP = await remote.waitForEvent(afterIndex: idxBeforeRemoteCast, timeoutSeconds: 12) { ev in
            ev.commandName == "nowPlaying" && ev.payload["videoId"] == secondaryVideoID
        }
        XCTAssertNotNil(castNP, "TV must switch to remote-cast video via setPlaylist")

        let castSeekConfirmed = await remote.waitForEvent(afterIndex: idxBeforeRemoteCast, timeoutSeconds: 5) { ev in
            guard (ev.commandName == "onStateChange" || (ev.commandName == "nowPlaying" && ev.payload["videoId"] == secondaryVideoID)),
                  let t = Double(ev.payload["currentTime"] ?? "-1") else { return false }
            return abs(t - 12.0) < 2.0
        }
        XCTAssertNotNil(castSeekConfirmed, "Pre-ready seekTo arriving right after setPlaylist must apply once AVPlayerItem is ready")
        let castVideoID = await MainActor.run { appState.activeVideo?.id }
        XCTAssertEqual(castVideoID, secondaryVideoID)
        let castPosition = await MainActor.run { appState.playerSnapshot.positionSeconds }
        XCTAssertEqual(castPosition, 12, accuracy: 2, "The new video must start near the phone’s requested position")

        if testScreenSIDRecovery {
            // Restore only the saved screen. A fresh token must work with its original secret.
            await receiver.stopListening()
            let restored = InMemoryLoungeStore()
            restored.saveIdentity(try XCTUnwrap(loungeStore.loadIdentity()))
            let restarted = LoungeReceiver(baseURL: loungeBaseURL, credentialStore: restored)
            _ = try await restarted.requestPairingCode(startBindLoop: false)
            XCTAssertEqual(restored.loadIdentity()?.screenID, pairedScreen.screenID)
        }
    }

    // MARK: 7. Signed-Out Normal YouTube Client (Public Browse, Search, Channel, Next, Guest Progress)

    func testSignedOutPublicBrowseSearchChannelNextAndGuestProgress() async throws {
        guard await isFixtureReachable() else {
            throw XCTSkip("Fixture server not running on \(fixtureBaseURL.absoluteString)")
        }
        await resetFixture()

        // Verify URL normalization on protocol-relative YouTube avatar URLs
        XCTAssertEqual(
            PublicYouTubeBrowseClient.normalizeURL("//yt3.ggpht.com/avatar=s176"),
            "https://yt3.ggpht.com/avatar=s176"
        )
        let client = FixtureYouTubeTVClient(baseURL: fixtureBaseURL)
        let browse = PublicYouTubeBrowseClient(baseURL: fixtureBaseURL, client: client)

        // All 3 renderer families served by fixture: videoRenderer (News), lockupViewModel (Music), videoCardRenderer (Gaming)
        let news = try await browse.fetchCategoryVideos(.news)
        let music = try await browse.fetchCategoryVideos(.music)
        let gaming = try await browse.fetchCategoryVideos(.gaming)
        XCTAssertEqual(news.first?.id, "vid_alpine_4k")
        XCTAssertEqual(news.first?.durationSeconds, 860)
        XCTAssertEqual(music.first?.id, "vid_synth_lab")
        XCTAssertEqual(gaming.first?.id, "vid_swift_tvos")
        let channelID = "UC_cinema_fixture_000001"
        XCTAssertEqual(news.first?.channelID, channelID)
        XCTAssertEqual(music.first?.durationSeconds, 1365)

        // Search returns both Channels and Videos without sign-in or API key
        let searchRes = try await browse.search(query: "Dolomites")
        XCTAssertTrue(searchRes.videos.contains(where: { $0.id == "vid_alpine_4k" }))
        XCTAssertTrue(searchRes.channels.contains(where: { $0.id == channelID && $0.title == "Alpine Frame" }))

        let appState = await MainActor.run {
            AppState(
                defaults: UserDefaults(suiteName: "YouTubeTVTests.SignedOut.\(UUID().uuidString)")!,
                publicBrowseClient: browse, youTubeTV: client
            )
        }
        let alpine = try XCTUnwrap(news.first)
        let ctx = try await appState.videoContext(for: alpine)
        let owner = try XCTUnwrap(ctx.video.channel)
        XCTAssertEqual(owner.id, channelID)
        XCTAssertTrue(ctx.video.descriptionText.contains("Italian Dolomites"))
        XCTAssertEqual(ctx.video.chapters.map(\.startSeconds), [0, 90, 300])
        XCTAssertEqual(ctx.video.chapters.map(\.endSeconds), [90, 300, 860])
        XCTAssertNil(ctx.rating)
        let related = try XCTUnwrap(ctx.relatedVideos)
        XCTAssertFalse(related.isEmpty)
        XCTAssertEqual(related.first?.contentKind, "video")
        XCTAssertFalse(related.contains(where: { $0.id == alpine.id }))

        let channelPage = try await appState.channelPage(for: owner)
        XCTAssertEqual(channelPage.channel.title, "Alpine Frame")
        XCTAssertEqual(channelPage.channel.subscriberLabel, "420K subscribers")
        XCTAssertEqual(channelPage.channel.handle, "@alpineframe")
        XCTAssertTrue(channelPage.descriptionText.contains("4K showcases"))
        XCTAssertEqual(channelPage.bannerURL, "https://artwork.fixture.invalid/art/vid_alpine_4k.png")
        let upload = try XCTUnwrap(channelPage.videos?.first { $0.id == alpine.id })
        XCTAssertEqual(upload.contentKind, "video")
        XCTAssertEqual(upload.channelID, owner.id)

        // Signed out, all six Home categories and the guest's Continue Watching remain available.
        await appState.progressEngine.clearAccountProgress(accountID: "guest")
        await appState.progressEngine.beginSession(
            accountID: "guest",
            video: alpine,
            startPosition: 0,
            duration: 860
        )
        await appState.progressEngine.recordPause(position: 180, duration: 860)
        await appState.refreshAllShelves()

        await MainActor.run {
            XCTAssertNil(appState.activeAccount, "Sign-in must remain optional")
            XCTAssertGreaterThanOrEqual(appState.browseShelves[.news]?.items.count ?? 0, 3)
            XCTAssertGreaterThanOrEqual(appState.browseShelves[.music]?.items.count ?? 0, 3)
            XCTAssertGreaterThanOrEqual(appState.browseShelves[.gaming]?.items.count ?? 0, 3)
            XCTAssertGreaterThanOrEqual(appState.browseShelves[.learning]?.items.count ?? 0, 3)
            XCTAssertGreaterThanOrEqual(appState.browseShelves[.sports]?.items.count ?? 0, 3)
            XCTAssertGreaterThanOrEqual(appState.browseShelves[.live]?.items.count ?? 0, 3)
            XCTAssertEqual(appState.continueWatching.count, 1, "Signed-out guest Continue Watching must persist across shelf refresh")
            XCTAssertGreaterThanOrEqual(appState.featuredChannels.count, 3)
        }
    }

    @MainActor private func loopbackApp() throws -> AppState {
        let name = "YouTubeTVTests.Loopback.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let client = YouTubeTV.client(.init(
            keychainServiceName: name, authBaseURL: fixtureBaseURL.appendingPathComponent("oauth"),
            apiBaseURL: fixtureBaseURL.appendingPathComponent("youtubei/v1")
        ))
        return AppState(defaults: defaults, publicBrowseClient: PublicYouTubeBrowseClient(baseURL: fixtureBaseURL, client: client),
                        youTubeTV: client)
    }

    @MainActor func testChannelListsUploadsInsteadOfHomeAndPagesThroughThem() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let app = try loopbackApp()
        let channel = YouTubeChannel(id: "UC_rec_fixture_000000000", title: "")
        let first = try await app.channelPage(for: channel)
        XCTAssertEqual(first.channel.title, "Field Notes")
        XCTAssertEqual(first.videos?.map(\.id), ["vid_rec_00", "vid_rec_08"])
        let next = try await app.moreUploads(XCTUnwrap(first.continuation), for: first.channel)
        XCTAssertEqual(next.videos.map(\.id), ["vid_rec_16"])
        XCTAssertEqual(next.videos.first?.channelID, channel.id)
        XCTAssertNil(next.continuation)
    }

    @MainActor func testDetailsOnlyUseDatesAndChaptersForTheRequestedVideo() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let app = try loopbackApp()
        let card = YouTubeVideo(id: "short_clip1", title: "Excerpt", channelTitle: "Studio")
        await resetFixture()
        defer { await resetFixture() }
        await injectFault(path: "/youtubei/v1/player", status: 200, body: [
            "playabilityStatus": ["status": "OK"], "videoDetails": ["videoId": card.id, "title": "Session excerpt"]
        ])
        await injectFault(path: "/youtubei/v1/next", status: 503)
        let context = try await app.videoContext(for: card)
        XCTAssertEqual(context.video.title, "Session excerpt")
        XCTAssertEqual(context.video.channelTitle, "Studio")
        XCTAssertTrue(context.video.isShort)
        XCTAssertEqual(context.video.publishedLabel, "2026-11-23T09:00:00Z")
        XCTAssertEqual(context.video.chapters.map(\.startSeconds), [0, 20, 75])
        let finale = try XCTUnwrap(context.video.chapters.last)
        XCTAssertEqual(finale.endSeconds, 120)
        XCTAssertNil(finale.thumbnailURL)
        let frame = try XCTUnwrap(finale.thumbnailFrame)
        XCTAssertEqual(frame.sheetURL.absoluteString, "https://i.ytimg.com/sb/0/M1.jpg?sigh=narrow")
        XCTAssertEqual([frame.x, frame.y, frame.width, frame.height], [160, 90, 80, 45])
        XCTAssertNil(context.relatedVideos)

        let plain = YouTubeVideo(id: "plain_clip1", title: "Session", channelTitle: "Studio", publishedLabel: "Yesterday")
        await injectFault(path: "/youtubei/v1/player", status: 200, body: [
            "playabilityStatus": ["status": "OK"], "videoDetails": ["videoId": plain.id, "title": "Full session"]
        ])
        let date = "2017-02-22T07:00:00Z"
        for (webID, expected) in [(card.id, plain.publishedLabel), (plain.id, date)] {
            await injectFault(path: "/youtubei/v1/player/WEB", status: 200, body: [
                "playabilityStatus": ["status": "LOGIN_REQUIRED"],
                "microformat": ["playerMicroformatRenderer": ["externalVideoId": webID, "publishDate": date]]
            ])
            let full = try await app.videoContext(for: plain)
            XCTAssertEqual(full.video.title, "Full session")
            XCTAssertEqual(full.video.publishedLabel, expected)
            XCTAssertFalse(full.video.isShort)
            XCTAssertTrue(full.video.chapters.isEmpty)
        }
    }

    @MainActor func testDetailsReplaceTheCardsNamesUnlessTheyListTheUploader() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let app = try loopbackApp()
        await resetFixture()
        defer { await resetFixture() }
        for (known, expected) in [
            ("Good Work • Is big law cooked?", "Good Work"), ("Good Workshop", "Good Work"),
            ("Core Memory, Good Work and WIRED", "Core Memory, Good Work and WIRED"), ("Good Work  and 2 more", "Good Work  and 2 more"),
        ] {
            let card = YouTubeVideo(id: "plain_clip1", title: "Good Work", channelTitle: known)
            await injectFault(path: "/youtubei/v1/player", status: 200, body: [
                "playabilityStatus": ["status": "OK"],
                "videoDetails": ["videoId": card.id, "title": "Is big law cooked?", "author": "Good Work"],
            ])
            let context = try await app.videoContext(for: card)
            XCTAssertEqual(context.video.title, "Is big law cooked?")
            XCTAssertEqual(context.video.channelTitle, expected)
        }
    }

    /// Opt-in live verification against real `https://www.youtube.com/youtubei/v1/{browse,search,next}`
    /// with ZERO API keys, ZERO cookies, and ZERO sign-in.
    /// Run with `TEST_RUNNER_YT_RUN_LIVE_BROWSE=1`.
    func testLivePublicYouTubeBrowseSearchAndNext() async throws {
        guard ProcessInfo.processInfo.environment["YT_RUN_LIVE_BROWSE"] == "1" else {
            throw XCTSkip("Live YouTube public browse test is opt-in (set TEST_RUNNER_YT_RUN_LIVE_BROWSE=1)")
        }
        let client = YouTubeTV.client(.init(keychainServiceName: "test.public.\(UUID())"))
        let liveBrowse = PublicYouTubeBrowseClient(client: client)
        let app = await MainActor.run {
            AppState(defaults: UserDefaults(suiteName: "YouTubeTVTests.Live.\(UUID())")!, publicBrowseClient: liveBrowse, youTubeTV: client)
        }

        let news = try await liveBrowse.fetchCategoryVideos(.news, limit: 12)
        let music = try await liveBrowse.fetchCategoryVideos(.music, limit: 12)
        let gaming = try await liveBrowse.fetchCategoryVideos(.gaming, limit: 12)
        XCTAssertFalse(news.isEmpty, "Live YouTube News browse must return videos without sign-in")
        XCTAssertFalse(music.isEmpty, "Live YouTube Music browse must return videos without sign-in")
        XCTAssertFalse(gaming.isEmpty, "Live YouTube Gaming browse must return videos without sign-in")

        let search = try await liveBrowse.search(query: "BBC Earth")
        XCTAssertFalse(search.videos.isEmpty, "Live YouTube Search must return videos without sign-in")
        XCTAssertTrue(search.channels.contains { $0.id == "UCwmZiChSryoWQCZMIQezgTg" }, "Search must return the requested channel")

        let video = try XCTUnwrap(search.videos.first { !$0.channelID.isEmpty })
        let next = try await app.videoContext(for: video)
        XCTAssertFalse(try XCTUnwrap(next.relatedVideos).isEmpty, "Live YouTube /next must return related videos")
        XCTAssertEqual(next.video.channelID, video.channelID)

        let channelPage = try await app.channelPage(for: XCTUnwrap(video.channel))
        XCTAssertFalse(channelPage.channel.title.isEmpty)
        XCTAssertFalse(try XCTUnwrap(channelPage.videos).isEmpty, "Live YouTube channel page must return videos")
    }

    @MainActor func testDetailsKeepTheCurrentVideoInTheFilteredQueue() throws {
        let name = "YouTubeTVTests.DetailQueue.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        let app = AppState(defaults: defaults, streamResolver: BlockedStreamResolver(error: CancellationError()))
        app.setHideShorts(true)
        app.setHideLiveContent(true)
        let current = YouTubeVideo(id: "current", title: "Selected", channelTitle: "", descriptionText: "New details #shorts")
        let card = YouTubeVideo(id: current.id, title: "Selected", channelTitle: "")
        for entry in [current, card] {
            let queue = [entry,
                         YouTubeVideo(id: "short", title: "Short", channelTitle: "", isShort: true),
                         YouTubeVideo(id: "live", title: "Live", channelTitle: "", isLive: true),
                         YouTubeVideo(id: "next", title: "Next", channelTitle: "")]
            app.startPlayback(video: current, queue: queue)
            XCTAssertEqual(app.activeQueue.map(\.id), [current.id, "next"])
            XCTAssertEqual(app.activeQueue.first, current)
            let next = PlayerUXLogic.upNextVideo(phase: .ended(.verifiedAudioVideoEnd), currentVideoID: current.id,
                                                queue: app.activeQueue, isSeekingOrRecovering: false)
            XCTAssertEqual(next?.id, "next")
            app.playNextInQueue()
            XCTAssertEqual(app.activeVideo?.id, "next")
            XCTAssertEqual(app.activeQueue.map(\.id), ["next"])
            XCTAssertNil(app.previousVideoForRestartCommand)
        }
        app.exitPlayback()
    }

    @MainActor func testPlaybackChallengeDoesNotTellASignedInViewerToSignInAgain() async throws {
        let client = FixtureYouTubeTVClient(baseURL: fixtureBaseURL)
        let challengeError = YouTubeTVStreamResolver.resolverError(YouTubeTVError.playbackVerificationRequired)
        let name = "YouTubeTVTests.PlaybackChallenge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        let app = AppState(defaults: defaults, publicBrowseClient: PublicYouTubeBrowseClient(baseURL: fixtureBaseURL),
                           youTubeTV: client, streamResolver: BlockedStreamResolver(error: challengeError))
        let challenge = try await app.requestSignInCode()
        let account = try await app.finishSignIn(challenge: challenge)
        let queue = ["one", "two"].map { YouTubeVideo(id: $0, title: $0, channelTitle: "Channel") }
        app.activeVideo = queue[0]
        app.activeQueue = queue
        app.playNextInQueue()
        for _ in 0..<100 where app.isResolvingPlayback { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(app.activeVideo?.id, "two")
        XCTAssertEqual(app.activeAccount?.id, account.id)
        XCTAssertTrue(try XCTUnwrap(app.playerError).contains("verify playback"))
        let selected = try await client.activeAccount()
        XCTAssertEqual(selected?.id, account.id)
    }

    @MainActor func testFailedStartsKeepPrivateIDsAndSeparateRetries() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: directory.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        let app = AppState(defaults: defaults, youTubeTV: FixtureYouTubeTVClient(baseURL: fixtureBaseURL))
        app.debugLog = LocalDebugLog(directory: directory)
        let id = "Ab_123-XyZ9"
        let video = YouTubeVideo(id: id, title: "private title", channelTitle: "")
        let cancelled = AppState(defaults: defaults, streamResolver: BlockedStreamResolver(error: CancellationError()))
        cancelled.debugLog = app.debugLog
        cancelled.startPlayback(video: video)
        for _ in 0..<100 where cancelled.isResolvingPlayback { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(cancelled.activeVideo)
        XCTAssertNil(cancelled.playerError)

        app.startPlayback(video: video)
        for attempt in 1...2 {
            if attempt == 2 { app.retryPlayback() }
            for _ in 0..<100 where app.isResolvingPlayback { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(try XCTUnwrap(app.playerError).contains("No playable stream format"))
        }
        let secret = "https://example.org/?signature=private"
        app.debugLog.playbackFailed(.resolve, .unknown, attempt: UUID(), videoID: secret)
        app.debugLog.failed(.pairing, YouTubeTVError.requestFailed(statusCode: 503, message: secret))
        let debugFile = directory.appending(path: "youtubetv-debug.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for _ in 0..<100 {
            if let events = try? decoder.decode([LocalDebugLog.Event].self, from: Data(contentsOf: debugFile)),
               events.last?.code == 503 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let debug = try Data(contentsOf: debugFile)
        let events = try decoder.decode([LocalDebugLog.Event].self, from: debug)
        let failures = try Data(contentsOf: directory.appending(path: "youtubetv-failures.json"))
        let rows = try decoder.decode([LocalDebugLog.Failure].self, from: failures)
        XCTAssertEqual(rows.map(\.videoID), [id, id])
        XCTAssertEqual(rows.map(\.event.operation), [.resolve, .resolve])
        XCTAssertEqual(rows.map(\.event.result), [.streamsUnavailable, .streamsUnavailable])
        XCTAssertEqual(Set(rows.compactMap(\.event.attempt)).count, 2)
        let reported = events.filter { $0.resolution != nil }
        XCTAssertEqual(reported.map(\.attempt), rows.map(\.event.attempt))
        XCTAssertEqual(reported.map { $0.resolution?.category }, ["noStreams", "noStreams"])
        XCTAssertTrue(reported.allSatisfy { $0.resolution?.authenticated == nil && $0.resolution?.formatCount == nil },
                      "A client without observations must not imply a signed-out response or zero formats")
        XCTAssertEqual(events.first { $0.result == .retry }?.attempt, rows.last?.event.attempt)
        XCTAssertEqual(events.last?.code, 503)
        XCTAssertFalse(String(decoding: debug, as: UTF8.self).contains(id))
        XCTAssertFalse(String(decoding: debug + failures, as: UTF8.self).contains("private"))
    }

    @MainActor func testFreshAndUpgradedPlaybackUseOnlyTheClient() async throws {
        let name = "YouTubeTVTests.Resolver.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for upgrading in [false, true] {
            if upgrading {
                defaults.set(fixtureBaseURL.absoluteString, forKey: "stream_resolver_url")
                defaults.set(true, forKey: "autoplay_queue")
            }
            // The client reports no streams for a video the HTTP fixture would play.
            let app = AppState(defaults: defaults, youTubeTV: FixtureYouTubeTVClient(baseURL: fixtureBaseURL))
            XCTAssertNil(defaults.object(forKey: "stream_resolver_url"))
            XCTAssertEqual(app.autoplayQueue, upgrading)
            do {
                _ = try await app.streamResolver.resolve(videoID: "vid_alpine_4k", preferredMaxHeight: 2160)
                XCTFail("The client did not supply a stream")
            } catch let error as StreamResolverError {
                XCTAssertEqual(error, YouTubeTVStreamResolver.resolverError(YouTubeTVError.streamsUnavailable))
            }
        }
    }

    /// A run against the fixture server must not save into the viewer's settings.
    func testFixtureLaunchKeepsItsSettingsInAStoreOfItsOwn() {
        XCTAssertEqual(
            UserDefaults.fixtureSuiteName(isTestRun: true, bundleID: "com.example.tv"),
            "com.example.tv.fixture"
        )
        XCTAssertNil(UserDefaults.fixtureSuiteName(isTestRun: false, bundleID: "com.example.tv"))
        XCTAssertTrue(ProcessInfo.isTestRun)
        XCTAssertNotNil(ProcessInfo.fixtureURL(in: ["app", "--fixture-url", "http://127.0.0.1:1"]))
        XCTAssertNil(ProcessInfo.fixtureURL(in: ["app", "--fixture-url"]))
        XCTAssertNil(ProcessInfo.fixtureURL(in: ["app", "--fixture-url", "https://example.org"]))
        XCTAssertEqual(LocalDeviceProgressStore.defaultFileURL().lastPathComponent, "youtubetv-fixture-progress.json")
    }

    func testStreamWithoutAManifestUsesTheBestStreamWithPictureAndSound() throws {
        let separate = YouTubeTVPlayback(
            videoID: "split",
            formats: [
                YouTubeTVStreamFormat(id: "140", url: URL(string: "https://stream.example.invalid/audio")!, content: .audioOnly),
                YouTubeTVStreamFormat(id: "137", url: URL(string: "https://stream.example.invalid/video")!, content: .videoOnly),
            ],
            expiresAt: Date()
        )
        XCTAssertNil(YouTubeTVStreamResolver.stream(from: separate), "AVPlayer cannot play either stream on its own")

        let combined = YouTubeTVPlayback(
            videoID: "combined",
            formats: [
                YouTubeTVStreamFormat(id: "18", url: URL(string: "https://stream.example.invalid/360")!, content: .progressive, height: 360),
                YouTubeTVStreamFormat(id: "22", url: URL(string: "https://stream.example.invalid/720")!, content: .progressive, height: 720),
                YouTubeTVStreamFormat(id: "137", url: URL(string: "https://stream.example.invalid/video")!, content: .videoOnly),
            ],
            expiresAt: Date()
        )
        let stream = try XCTUnwrap(YouTubeTVStreamResolver.stream(from: combined))
        XCTAssertEqual(stream.primaryFormat.id, "22", "The best stream with picture and sound is played")
        XCTAssertEqual(stream.alternateFormats.map(\.id), ["18"])
    }

    func testAdaptivePlaybackKeepsItsAssetWhenTheManifestHasNoHeightHint() async throws {
        let url = URL(string: "https://stream.example.invalid/master.m3u8")!
        let formats = [
            YouTubeTVStreamFormat(id: "140", url: url, content: .audioOnly),
            YouTubeTVStreamFormat(id: "313", url: url, content: .videoOnly, mimeType: "video/webm; codecs=\"vp9\"", height: 2160),
            YouTubeTVStreamFormat(id: "248", url: url, content: .videoOnly, mimeType: "video/webm; codecs=\"vp9\"", height: 1080),
        ]
        func resolve(_ height: Int?) throws -> ResolvedStream {
            let playback = YouTubeTVPlayback(videoID: "mixed", hlsManifest: .init(url: url, maxHeight: height),
                                             formats: formats, expiresAt: Date().addingTimeInterval(600))
            return try XCTUnwrap(YouTubeTVStreamResolver.stream(from: playback))
        }
        for height in [nil, 2160] {
            let playback = YouTubeTVPlayback(videoID: "mixed", hlsManifest: .init(url: url, maxHeight: height),
                                             formats: formats, expiresAt: Date().addingTimeInterval(600))
            XCTAssertNil(YouTubeTVStreamResolver.startupSelection(playback, allowHDR: true))
            let stream = try await resolve(height).playbackOptions().stream(allowHDR: true)
            XCTAssertEqual(stream.playbackAsset?.url, url)
            XCTAssertTrue(stream.primaryFormat.isHLS)
            XCTAssertEqual(stream.resolverEngine, "youtubetvkit")
        }
        let limited = try await resolve(1080).playbackOptions().stream(allowHDR: true)
        XCTAssertEqual(limited.primaryFormat.height, 2160)
        XCTAssertEqual(limited.alternateFormats.map(\.height), [1080])
        XCTAssertEqual(limited.separateAudio.map(\.url), [url])
    }

    func testSDRSelectionKeepsMatchingFrameRateAndNeverFallsBackToHDR() async throws {
        let url = URL(string: "https://example.invalid/")!
        func file(_ id: String, _ codec: String, _ height: Int, _ fps: Double) -> YouTubeTVStreamFormat {
            .init(id: id, url: url.appendingPathComponent(id), content: .videoOnly, height: height, fps: fps, codecs: codec)
        }
        let audio = YouTubeTVStreamFormat(id: "251", url: url, content: .audioOnly)
        let hdr = file("337", "vp9.2", 2160, 60)
        let formats = [audio, hdr, file("313", "vp9", 2160, 30), file("315", "vp9", 2160, 60),
                       file("303", "vp09.00.41.08", 1080, 60), file("335", "vp09.02.41.10.01.09.16.09.00", 1080, 60)]
        let playback = YouTubeTVPlayback(videoID: "mixed", hlsManifest: .init(url: url, maxHeight: 1080),
                                         formats: formats, expiresAt: Date().addingTimeInterval(600))
        let stream = try XCTUnwrap(YouTubeTVStreamResolver.stream(from: playback))
        let options = await stream.playbackOptions()
        XCTAssertTrue(options.offersHDR)
        let sdr = try options.stream(allowHDR: false)
        let sdrProbe = try XCTUnwrap(YouTubeTVStreamResolver.startupSelection(playback, allowHDR: false))
        XCTAssertEqual(sdrProbe.video, sdr.primaryFormat.url)
        XCTAssertEqual(sdrProbe.audio, sdr.separateAudio.first?.url)
        XCTAssertEqual(sdr.primaryFormat.url.lastPathComponent, "315")
        XCTAssertEqual(sdr.alternateFormats.map(\.id), ["codec-313", "codec-303"])
        XCTAssertEqual(sdr.separateAudio.map(\.url), [url])
        XCTAssertNil(sdr.playbackAsset)
        let standardOnly = await sdr.playbackOptions()
        XCTAssertFalse(standardOnly.offersHDR)
        let original = try options.stream(allowHDR: true)
        let hdrProbe = try XCTUnwrap(YouTubeTVStreamResolver.startupSelection(playback, allowHDR: true))
        XCTAssertEqual(hdrProbe.video, original.primaryFormat.url)
        XCTAssertEqual(hdrProbe.audio, original.separateAudio.first?.url)
        XCTAssertEqual(original.primaryFormat.id, "codec-337")
        let onlyHDR = YouTubeTVPlayback(videoID: "hdr", formats: [audio, hdr], expiresAt: Date())
        let unavailable = try XCTUnwrap(YouTubeTVStreamResolver.stream(from: onlyHDR))
        let hdrOnly = await unavailable.playbackOptions()
        XCTAssertFalse(hdrOnly.offersHDR)
        do {
            _ = try hdrOnly.stream(allowHDR: false)
            XCTFail("HDR-only playback must not start in SDR mode")
        } catch StreamResolverError.playbackBlocked(let message) {
            XCTAssertTrue(message.contains("SDR"))
        }
    }

    func testDubSelectionPrefersAppLanguageThenOriginalThenDefault() throws {
        func audio(_ code: String, _ bitrate: Int, original: Bool = false, preferred: Bool = false) -> YouTubeTVStreamFormat {
            YouTubeTVStreamFormat(id: "140", url: URL(string: "https://stream.example.invalid/\(code)/\(bitrate)")!,
                                 content: .audioOnly, bitrate: bitrate,
                                 audioTrack: .init(displayName: code, languageCode: code, isOriginal: original, isDefault: preferred))
        }
        let formats = [audio("ar", 350), audio("de", 320, preferred: true), audio("es", 200, original: true),
                       audio("en-US", 64), audio("en-US", 128)]
        let options = YouTubeTVStreamResolver.separateAudio(formats, language: "en-GB")
        let video = YouTubeTVStreamFormat(id: "315", url: URL(string: "https://stream.example.invalid/4k")!,
                                         content: .videoOnly, height: 2160, codecs: "vp9")
        let playback = YouTubeTVPlayback(videoID: "mixed", hlsManifest: .init(url: video.url, maxHeight: 1080),
                                         formats: formats + [video], expiresAt: Date().addingTimeInterval(600))
        let probe = try XCTUnwrap(YouTubeTVStreamResolver.startupSelection(playback, allowHDR: false))
        XCTAssertEqual(probe.audio, YouTubeTVStreamResolver.separateAudio(formats).first?.url)
        XCTAssertEqual(options.map(\.languageCode), ["en-US", "es", "de", "ar"])
        XCTAssertEqual(options.first?.url.lastPathComponent, "128")
        XCTAssertEqual(Set(options.map(\.id)).count, 4)
        XCTAssertEqual(YouTubeTVStreamResolver.separateAudio(formats, language: "fr").first?.languageCode, "es")
        XCTAssertEqual(YouTubeTVStreamResolver.separateAudio(Array(formats.prefix(2)), language: "fr").first?.languageCode, "de")
    }

    func testEachTrackGetsOneGainTowardsTheSameLoudness() throws {
        func audio(_ name: String?, _ bitrate: Int, _ loudness: Double, altered: Bool = false) -> YouTubeTVStreamFormat {
            YouTubeTVStreamFormat(id: "251", url: URL(string: "https://stream.example.invalid/\(bitrate)")!, content: .audioOnly,
                                  bitrate: bitrate, audioTrack: name.map { .init(displayName: $0, languageCode: $0) },
                                  loudness: loudness, isAlteredMix: altered)
        }
        // A signed-in answer has the voice-boosted copy at the highest bitrate.
        XCTAssertEqual(YouTubeTVStreamResolver.separateAudio([audio(nil, 135, -14.2, altered: true), audio(nil, 132, -19.8)])
            .map(\.loudness), [-19.8])

        let master = YouTubeTVHLSManifest(url: URL(string: "https://stream.example.invalid/master.m3u8")!, audio: [
            .init(name: "English", languageCode: "en-US", loudness: -13), .init(name: "German", languageCode: "de", loudness: -30),
            .init(name: "French", languageCode: "fr"),
        ])
        let playback = YouTubeTVPlayback(videoID: "v", hlsManifest: master, formats: [], expiresAt: .distantFuture)
        var loudness = try XCTUnwrap(YouTubeTVStreamResolver.stream(from: playback)).loudness
        func gain(_ name: String?, _ languages: [String] = []) -> Double { loudness.gain(for: loudness.track(name, languages: languages), limited: false) }
        XCTAssertEqual(gain("English"), -7)
        XCTAssertEqual(gain(nil), -7, "The default track is first")
        XCTAssertEqual(gain(nil, ["it", "de"]), 0, "A quiet track isn't raised before its peak is known")
        XCTAssertEqual(gain("French"), 0)
        XCTAssertEqual(loudness.tracks.map { loudness.isWorthMeasuring($0, limited: false) }, [false, true, true])
        XCTAssertEqual(loudness.tracks.map { loudness.isWorthMeasuring($0, limited: true) }, [false, false, true])
        XCTAssertEqual(loudness.tracks.map { loudness.gain(for: $0, limited: true) }, [-7, 10, 0])
        var partly = loudness
        partly.add(.init(loudness: -24, peak: nil), to: partly.tracks[2])
        XCTAssertEqual(partly.gain(for: partly.tracks[2], limited: false), 0)
        XCTAssertTrue(partly.isWorthMeasuring(partly.tracks[2], limited: false), "Without a limiter the peak is still missing")

        loudness.add(.init(loudness: -31, peak: -7), to: loudness.tracks[1])
        loudness.add(.init(loudness: -24, peak: -12), to: loudness.tracks[2])
        XCTAssertEqual(gain("German"), 6, "Its peak stops the raise at -1 dBTP")
        XCTAssertEqual(gain("French"), 4)
        XCTAssertEqual(loudness.tracks.map { loudness.isWorthMeasuring($0, limited: false) }, [false, false, false])
    }

    @MainActor
    func testALateRaiseGlidesOnceAndNotIntoTheNextVideo() async throws {
        var heard: [Double] = []
        let gain = PlaybackGain { heard.append($0) }
        gain.set(6, gliding: true)
        try await Task.sleep(for: .milliseconds(600))
        gain.set(6)
        XCTAssertLessThan(try XCTUnwrap(heard.last), 1, "The same track loaded again goes on with its glide")
        XCTAssertGreaterThan(try XCTUnwrap(heard.last), 0)
        gain.endGlide()
        gain.set(6)
        XCTAssertEqual(heard.last, 6, "The next video starts at its own level")
    }

    func testWholeAudioFileIsMeasured() async throws {
        guard await isFixtureReachable() else { throw XCTSkip("Fixture server not running") }
        let file = URL(string: "\(fixtureBaseURL)/media/split-audio.mp4")!
        var scan: LoudnessScan?
        let result = await withCheckedContinuation { continuation in
            scan = LoudnessScan(.init(location: .file(file), headers: [:]), isWhole: true) { continuation.resume(returning: $0) }
            scan?.setAllowed(true)
        }
        // A 440 Hz tone at an eighth of full scale, one channel heard from both speakers.
        XCTAssertEqual(try XCTUnwrap(result?.peak), -18.06, accuracy: 0.2)
        XCTAssertEqual(try XCTUnwrap(result).loudness, -18.8, accuracy: 0.2)
    }

    func testYouTubeTVStreamResolverMapsPlaybackAndFailures() throws {
        let playback = YouTubeTVPlayback(
            videoID: "vid4k",
            title: "4K From The Library",
            durationSeconds: 300,
            hlsManifest: YouTubeTVHLSManifest(
                url: URL(string: "https://stream.example.invalid/fake-4k.m3u8")!,
                maxHeight: 2160,
                maxFPS: 60
            ),
            formats: [
                YouTubeTVStreamFormat(
                    id: "140",
                    url: URL(string: "https://stream.example.invalid/audio")!,
                    content: .audioOnly,
                    mimeType: "audio/mp4"
                ),
                YouTubeTVStreamFormat(
                    id: "137",
                    url: URL(string: "https://stream.example.invalid/1080")!,
                    content: .videoOnly,
                    mimeType: "video/mp4; codecs=\"avc1.640028\"",
                    height: 1080
                ),
            ],
            captions: [
                YouTubeTVCaptionTrack(id: "en", languageCode: "en", label: "English", url: URL(string: "https://example.com/en.vtt")!),
            ],
            chapters: [YouTubeTVChapter(title: "Intro", startSeconds: 0, endSeconds: 60)],
            requestHeaders: ["User-Agent": "TestUA"],
            expiresAt: Date().addingTimeInterval(600),
            authorizedAccountID: "acct_a"
        )

        let stream = try XCTUnwrap(YouTubeTVStreamResolver.stream(from: playback))

        XCTAssertEqual(stream.resolverEngine, "youtubetvkit+account")
        XCTAssertEqual(stream.primaryFormat.height, 2160)
        XCTAssertEqual(stream.primaryFormat.fps, 60)
        XCTAssertTrue(stream.primaryFormat.isHLS)
        XCTAssertEqual(stream.primaryFormat.headers, ["User-Agent": "TestUA"])
        XCTAssertEqual(stream.alternateFormats, [], "Separate video and audio streams are not offered to the player")
        XCTAssertEqual(stream.captions.count, 1)
        XCTAssertEqual(stream.chapters.count, 1)

        XCTAssertEqual(YouTubeTVStreamResolver.resolverError(YouTubeTVError.playbackBlocked(.ageRestricted)), .ageRestricted)
        XCTAssertEqual(YouTubeTVStreamResolver.resolverError(YouTubeTVError.playbackBlocked(.regionBlocked)), .geoBlocked)
        XCTAssertEqual(YouTubeTVStreamResolver.resolverError(YouTubeTVError.playbackBlocked(.requiresSignIn)), .loginRequired)
        XCTAssertEqual(
            YouTubeTVStreamResolver.resolverError(YouTubeTVError.playbackBlocked(.unavailable)),
            .playbackBlocked("This video is private, removed or otherwise unavailable")
        )
        XCTAssertEqual(YouTubeTVStreamResolver.resolverError(YouTubeTVError.streamsUnavailable), .formatUnavailable("No HLS or progressive stream returned"))
        XCTAssertEqual(YouTubeTVStreamResolver.resolverError(YouTubeTVError.playbackSolverFailed("boom")), .resolverUnavailable("boom"))
        XCTAssertEqual(YouTubeTVStreamResolver.resolverError(YouTubeTVError.invalidResponse), .decodingFailed)
        XCTAssertEqual(YouTubeTVStreamResolver.resolverError(YouTubeTVError.network("offline")), .resolverUnavailable("offline"))
    }

    func testLiveStreamResolver() async throws {
        guard let videoID = ProcessInfo.processInfo.environment["YT_LIVE_4K_VIDEO_ID"], !videoID.isEmpty else {
            throw XCTSkip("Set YT_LIVE_4K_VIDEO_ID to a 2160p60 video to test live stream resolution")
        }
        let library = YouTubeTVStreamResolver(client: YouTubeTV.client())
        let stream = try await library.resolve(videoID: videoID, preferredMaxHeight: 2160)
        XCTAssertTrue(stream.primaryFormat.isHLS)
        let asset = try XCTUnwrap(stream.playbackAsset)
        let variants = try await asset.load(.variants).compactMap(\.videoAttributes)
        XCTAssertTrue(variants.contains { $0.presentationSize.height == 2160 && ($0.nominalFrameRate ?? 0) >= 59 })
    }
}

private struct BlockedStreamResolver: StreamResolver {
    let error: any Error

    func resolve(videoID: String, preferredMaxHeight: Int) async throws -> ResolvedStream {
        throw error
    }

    func invalidateCache(videoID: String?) async {}
}

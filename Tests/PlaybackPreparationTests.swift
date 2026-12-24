import AVFoundation
import UIKit
import XCTest
@testable import YouTubeTV

@MainActor
final class PlaybackPreparationTests: XCTestCase {
    func testPlayerScriptAnnotatesOnlyTheCurrentPlayerOnce() throws {
        let timing = ResolutionTiming()
        ResolutionTiming.$current.withValue(timing) {
            ResolutionTiming.observe("player script: cached")
            ResolutionTiming.observe("player URLs: direct=1")
            ResolutionTiming.observe("player script: private-marker")
            ResolutionTiming.observe("player script: cached private-marker")
            ResolutionTiming.observe("playback source: core hls=false")
            ResolutionTiming.observe("player script: expired")
            for state in ["cached", "changed", "expired", "cold", "legacy", "unused"] {
                ResolutionTiming.observe("player URLs: direct=1")
                ResolutionTiming.observe("player script: \(state)")
                ResolutionTiming.observe("player script: changed")
            }
        }
        let data = try JSONEncoder().encode(timing.sample())
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-marker"))
        let points = try JSONDecoder().decode(ResolutionTiming.Sample.self, from: data).checkpoints
        XCTAssertEqual(points.map(\.stage), [.player, .source, .player, .player, .player, .player, .player, .player])
        XCTAssertEqual(points.map(\.playerScript), [nil, nil, .cached, .changed, .expired, .cold, .legacy, .unused])
    }

    func testPlayerCheckpointDecodesWithoutScriptState() throws {
        let data = Data(#"{"stage":"player","elapsedMs":123}"#.utf8)
        let point = try JSONDecoder().decode(ResolutionTiming.Checkpoint.self, from: data)
        XCTAssertEqual(point.elapsedMs, 123)
        XCTAssertNil(point.playerScript)
    }

    func testSABRFailureRemainsVisibleAfterRecoveryWithoutSavingServerText() throws {
        let timing = ResolutionTiming()
        ResolutionTiming.$current.withValue(timing) {
            ResolutionTiming.observe("SABR probe failed: transport network 0")
            ResolutionTiming.observe("SABR probe failed: private-marker network 0")
            ResolutionTiming.observe("SABR probe failed: http request_failed 500 private-marker")
            ResolutionTiming.observe("SABR probe failed: http private-marker 400")
            ResolutionTiming.observe("SABR probe failed: http request_failed 730")
            ResolutionTiming.observe("SABR probe failed: http request_failed 503")
            ResolutionTiming.observe("SABR probe failed: invalidResponse - 0")
            ResolutionTiming.observe("media probe: served=true attempts=1")
        }
        let sample = timing.sample()
        XCTAssertEqual(sample.checkpoints.map(\.stage), [.probe, .probe, .probe, .probe])
        XCTAssertEqual(sample.checkpoints.compactMap(\.served), [false, false, false, true])
        XCTAssertEqual(sample.checkpoints.compactMap(\.category), ["transport", "http", "invalidResponse"])
        XCTAssertEqual(sample.checkpoints.compactMap(\.coreCode), ["network", "request_failed"])
        XCTAssertEqual(sample.checkpoints.compactMap(\.httpStatus), [503])
        XCTAssertEqual(sample.checkpoints.compactMap(\.attempts), [1])
        let trace = String(decoding: try JSONEncoder().encode(sample), as: UTF8.self)
        XCTAssertFalse(trace.contains("private-marker"))
    }

    func testResolutionTimingSeparatesTasksAndRedactsLibraryMessages() async throws {
        let first = ResolutionTiming(), second = ResolutionTiming()
        let worker = ResolutionTiming.$current.withValue(first) {
            Task {
                ResolutionTiming.observe("player URLs: direct=3 ciphered=0 private-marker")
                ResolutionTiming.observe("playback source: core hls=true height=720 formats=3")
                ResolutionTiming.observe("delivery: sabr")
                ResolutionTiming.observe("listener restarts: 2")
                ResolutionTiming.observe("listener restarts: 3 private-marker")
                ResolutionTiming.observe("media probe: served=false attempts=1")
                ResolutionTiming.observe("player URLs: direct=5 ciphered=0")
                ResolutionTiming.observe("playback source: core hls=false height=2160 formats=5")
                ResolutionTiming.observe("delivery: direct")
                ResolutionTiming.observe("delivery: private-marker")
                ResolutionTiming.observe("media probe: served=true attempts=7")
            }
        }
        ResolutionTiming.$current.withValue(second) {
            ResolutionTiming.observe("private-marker")
            ResolutionTiming.observe("media probe: served=true attempts=12345678")
            ResolutionTiming.observe("media probe: served=true attempts=2 private-marker")
            ResolutionTiming.observe("player URLs: direct=1 ciphered=0")
        }
        await worker.value
        let result = first.sample(signedIn: true, localManifest: false)
        XCTAssertEqual(result.checkpoints.map(\.stage), [.player, .source, .probe, .player, .source, .probe])
        XCTAssertEqual(result.checkpoints.compactMap(\.served), [false, true])
        XCTAssertEqual(result.checkpoints.compactMap(\.attempts), [1, 7])
        XCTAssertEqual(result.checkpoints.compactMap(\.delivery), [.sabr, .direct])
        XCTAssertEqual(result.listenerRestarts, 2)
        XCTAssertNil(second.sample().listenerRestarts)
        XCTAssertEqual(second.sample().checkpoints.map(\.stage), [.player])
        XCTAssertNil(ResolutionTiming.current)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let trace = DiagnosticsTrace(fileURL: path)
        for _ in 0..<21 { await trace.recordResolution(result) }
        for code: Int32 in -11 ... -1 {
            await trace.recordOpenFailure(.init(timestamp: Date(), reason: .player, elapsedMs: 12,
                                                 fileLoaded: false, preparing: false, code: code))
        }
        let saved = await trace.snapshot()
        XCTAssertEqual(saved.recentResolutions.count, 20)
        XCTAssertEqual(saved.recentOpenFailures.count, 10)
        XCTAssertEqual(saved.recentOpenFailures.first?.code, -10)
        let data = try String(contentsOf: path, encoding: .utf8)
        XCTAssertTrue(data.contains("libraryMs"))
        XCTAssertFalse(data.contains("private-marker"))
    }

    func testPlaybackTimingKeepsOnlyRecentSamplesAndKnownEngineLabels() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let trace = DiagnosticsTrace(fileURL: path)
        let timing = DiagnosticsTrace.MPVTiming(fileLoadedMs: 20, firstRestartMs: 95, claimMs: 500, visibleMs: 525)
        for _ in 0..<20 {
            await trace.recordPlayback(resolveMs: 2, firstFrameMs: 35, engine: "mpv", engineMs: 25, mpv: timing)
        }
        await trace.recordPlayback(resolveMs: 1, firstFrameMs: 42, engine: "avplayer", engineMs: 40)
        await trace.recordPlayback(resolveMs: 1, firstFrameMs: 42, engine: "private-marker", mpv: timing)
        let samples = await trace.snapshot().recentPlayback
        XCTAssertEqual(samples.count, 20)
        XCTAssertEqual(samples.first?.engine, "mpv")
        XCTAssertEqual(samples.first?.engineMs, 25)
        XCTAssertEqual(samples.first?.mpv?.firstRestartMs, 95)
        XCTAssertEqual(samples[18].engine, "avplayer")
        XCTAssertNil(samples[18].mpv)
        XCTAssertEqual(samples.last?.engine, "other")
        XCTAssertNil(samples.last?.mpv)
        let json = try String(contentsOf: path, encoding: .utf8)
        XCTAssertTrue(json.contains("fileLoadedMs"))
        XCTAssertFalse(json.contains("private-marker"))
    }

    private actor Resolver: StreamResolver {
        nonisolated let supportsDeliveryRecovery = true
        let url: URL
        private(set) var requests: [String] = []
        private(set) var hdrByVideo: [String: Bool] = [:]
        private(set) var positionByVideo: [String: Double] = [:]
        private var blocked: Bool
        private var firstExpiry: Date?
        private var failingPairs: [ResolvedStream.PrimedFiles] = []
        private(set) var invalidating = false

        init(url: URL, blocked: Bool = false, firstExpiry: Date? = nil) {
            self.url = url
            self.blocked = blocked
            self.firstExpiry = firstExpiry
        }

        func unblock() { blocked = false }
        func failOpens(video: URL, audio: URL, count: Int = 1, signedIn: Bool = true) {
            failingPairs = Array(repeating: .init(video: video, audio: audio, signedIn: signedIn), count: count)
        }
        func holdInvalidation() { blocked = true }
        func invalidateCache(videoID: String?) async {
            invalidating = true
            defer { invalidating = false }
            while blocked && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        }

        func resolve(videoID: String, preferredMaxHeight: Int) async throws -> ResolvedStream {
            requests.append(videoID)
            hdrByVideo[videoID] = YouTubeTVStreamResolver.startupAllowsHDR
            positionByVideo[videoID] = YouTubeTVStreamResolver.startupPosition
            let expiry = firstExpiry ?? Date().addingTimeInterval(3600)
            firstExpiry = nil
            while blocked { try await Task.sleep(for: .milliseconds(5)) }
            if !failingPairs.isEmpty {
                let pair = failingPairs.removeFirst()
                var stream = ResolvedStream(
                    videoID: videoID, title: "Test", durationSeconds: 20,
                    primaryFormat: PlaybackFormat(id: "split", url: pair.video, mimeType: "video/webm",
                                                  height: 2160, videoCodec: "vp9"),
                    expiresAt: expiry, resolverEngine: "fixture"
                )
                stream.primedFiles = pair
                stream.separateAudio = [.init(id: "en", url: pair.audio, label: "English", languageCode: "en")]
                return stream
            }
            return ResolvedStream(
                videoID: videoID, title: "Test", durationSeconds: 20,
                primaryFormat: PlaybackFormat(id: "file", url: url, mimeType: "video/mp4", height: 720, videoCodec: "avc1"),
                expiresAt: expiry, resolverEngine: "fixture"
            )
        }
    }

    private var base: URL {
        let port = UInt16(ProcessInfo.processInfo.environment["YT_FIXTURE_PORT"] ?? "") ?? 44199
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    private func requireFixture() async throws {
        let health = try? await URLSession.shared.data(from: base.appendingPathComponent("healthz"))
        guard (health?.1 as? HTTPURLResponse)?.statusCode == 200 else { throw XCTSkip("Fixture server not running") }
    }

    private func video() -> YouTubeVideo {
        YouTubeVideo(id: UUID().uuidString, title: "Test", channelTitle: "Test", durationSeconds: 20)
    }

    private func makeApp(_ resolver: Resolver) throws -> AppState {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        return AppState(defaults: defaults, streamResolver: resolver)
    }

    private func mount(_ engine: any PlaybackEngine) throws -> UIView {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        let view = engine.makePlayerView()
        view.frame = window.bounds
        window.addSubview(view)
        return view
    }

    private func waitFor(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Playback did not reach the expected state", file: file, line: line)
    }

    func testProbePreferenceIsScopedToEachResolution() async throws {
        let resolver = Resolver(url: base)
        async let hdr = resolver.resolve(videoID: "hdr", allowHDR: true, startingAt: 8.5) { _ in }
        async let sdr = resolver.resolve(videoID: "sdr", allowHDR: false) { _ in }
        _ = try await (hdr, sdr)
        let selections = await resolver.hdrByVideo
        XCTAssertEqual(selections, ["hdr": true, "sdr": false])
        let positions = await resolver.positionByVideo
        XCTAssertEqual(positions, ["hdr": 8.5, "sdr": 0])
        XCTAssertEqual(YouTubeTVStreamResolver.startupPosition, 0)
        XCTAssertFalse(YouTubeTVStreamResolver.startupAllowsHDR)
    }

    func testResumeHintUsesSavedProgressOnPlayAndCardProgressOnFocus() async throws {
        try await requireFixture()
        let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"))
        let app = try makeApp(resolver)
        let cold = video(), focused = video(), queued = video()
        await app.progressEngine.beginSession(accountID: "guest", video: cold, startPosition: 0, duration: 20)
        await app.progressEngine.endSession(position: 9, duration: 20, reason: "exit")
        for item in [focused, queued] {
            app.progressByVideoID[item.id] = WatchProgressRecord(
                accountID: "guest", videoID: item.id, positionSeconds: 12, durationSeconds: 20,
                isCompleted: false, origin: .localDeviceOnly
            )
        }
        let focus = Task { await app.prepareWhileFocused(focused) }
        defer { focus.cancel() }
        try await waitFor { await resolver.positionByVideo[focused.id] == 12 }
        focus.cancel()
        await focus.value
        app.setAutoplayQueue(true)
        let view = try mount(app.playbackEngine)
        defer { app.exitPlayback(); view.removeFromSuperview() }
        app.startPlayback(video: cold, queue: [cold, queued])
        try await waitFor { app.lastFirstFrameMs != nil && app.preparation?.videoID == queued.id }
        try await waitFor { await resolver.positionByVideo[queued.id] != nil }
        let positions = await resolver.positionByVideo
        XCTAssertEqual(positions, [cold.id: 9, focused.id: 12, queued.id: 0])
        XCTAssertGreaterThanOrEqual(app.playerSnapshot.positionSeconds, 9)
    }

    private func failingFile(delayMs: Int) async throws -> URL {
        let file = base.appendingPathComponent("d/\(UUID().uuidString)/files/0")
        var request = URLRequest(url: base.appendingPathComponent("debug/fault"))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "path": file.path, "status": 503, "delayMs": delayMs,
        ])
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return file
    }

    func testPrimedFileOpenRecoversFromVideoAudioAndSilentSocketOnce() async throws {
        try await requireFixture()
        for (audioFails, delay) in [(false, 0), (true, 0), (false, 4_000)] {
            let bad = try await failingFile(delayMs: delay)
            let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"))
            await resolver.failOpens(
                video: audioFails ? base.appendingPathComponent("media/split-video.mp4") : bad,
                audio: audioFails ? bad : base.appendingPathComponent("media/split-audio.mp4")
            )
            let app = try makeApp(resolver)
            let view = try mount(app.playbackEngine)
            defer { app.exitPlayback(); view.removeFromSuperview() }
            let picked = video()
            app.startPlayback(video: picked, explicitStartPosition: 7)
            app.handleLoungeCommand(.pause)
            try await waitFor { app.lastFirstFrameMs != nil }
            let requests = await resolver.requests
            XCTAssertEqual(requests, [picked.id, picked.id])
            XCTAssertEqual(app.playerSnapshot.phase, .paused)
            XCTAssertEqual(app.playerSnapshot.positionSeconds, 7, accuracy: 0.2)
            let elapsed = try XCTUnwrap(app.lastFirstFrameMs)
            XCTAssertLessThan(elapsed, 2_500)
            if delay > 0 { XCTAssertGreaterThanOrEqual(elapsed, 1_100) }
            let failure = await DiagnosticsTrace.shared.snapshot().recentOpenFailures.last
            XCTAssertEqual(failure?.reason, delay > 0 ? .deadline : .reconnect)
            XCTAssertEqual(failure?.fileLoaded, false)
        }
    }

    func testFreshSignedPairCanFallBackOnceAndOnlyOnce() async throws {
        try await requireFixture()
        for (signedIn, failures, expected) in [(true, 2, 3), (true, 3, 3), (false, 2, 2)] {
            let bad = try await failingFile(delayMs: 0)
            let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"))
            await resolver.failOpens(video: bad, audio: base.appendingPathComponent("media/split-audio.mp4"),
                                     count: failures, signedIn: signedIn)
            let app = try makeApp(resolver)
            let view = try mount(app.playbackEngine)
            defer { app.exitPlayback(); view.removeFromSuperview() }
            let picked = video()
            let history = GatedSink()
            await app.progressEngine.setRemoteSink(history)
            await app.markWatched(app.videoActions(for: picked))
            app.startPlayback(video: picked, explicitStartPosition: 7)
            app.handleLoungeCommand(.pause)
            if expected > failures {
                try await waitFor { app.lastFirstFrameMs != nil }
                XCTAssertEqual(app.playerSnapshot.phase, .paused)
                XCTAssertEqual(app.playerSnapshot.positionSeconds, 7, accuracy: 0.2)
            } else {
                try await waitFor {
                    guard await resolver.requests.count >= expected else { return false }
                    if case .failed = app.playerSnapshot.phase { return true }
                    return false
                }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertNil(app.lastFirstFrameMs)
            }
            let requests = await resolver.requests
            XCTAssertEqual(requests, Array(repeating: picked.id, count: expected))
            XCTAssertTrue(history.events.isEmpty, "Failed opens must not start watch reporting")
            let saved = await app.progressEngine.resumeRecord(accountID: "guest", videoID: picked.id)
            XCTAssertNotNil(saved?.markedWatchedAt)
            if expected > failures {
                app.resumePlayback()
                try await waitFor { !history.events.isEmpty }
                let played = await app.progressEngine.resumeRecord(accountID: "guest", videoID: picked.id)
                XCTAssertNil(played?.markedWatchedAt)
            }
        }
    }

    func testReplacingPrimedOpenDoesNotTimeOutAColdQualityChange() async throws {
        try await requireFixture()
        let engine = MPVPlaybackEngine()
        defer { engine.stop(); engine.shutdown() }
        let video = try await failingFile(delayMs: 4_000)
        let audio = base.appendingPathComponent("media/split-audio.mp4")
        engine.setSeparateAudio([.init(id: "en", url: audio, label: "English", languageCode: "en")],
                                primedFiles: .init(video: video, audio: audio, signedIn: true))
        engine.load(url: video, title: "Test", channel: "Test", qualityLabel: "Auto")
        try await Task.sleep(for: .milliseconds(50))
        engine.load(url: video, title: "Test", channel: "Test", qualityLabel: "2160p")
        try await Task.sleep(for: .milliseconds(1_450))
        XCTAssertEqual(engine.snapshot.phase, .loading)
    }

    func testInaccessibleCardsNeverStartPlaybackPreparation() async throws {
        let resolver = Resolver(url: base)
        let app = try makeApp(resolver)
        var item = video()
        item.access = .offer
        await app.prepareWhileFocused(item)
        item.access = .membersOnly
        await app.prepareWhileFocused(item)
        XCTAssertNil(app.preparation)
        let requests = await resolver.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testBrowsingSkipsPassingCardsLimitsDwellAndNeverDelaysPlay() async throws {
        let resolver = Resolver(url: base, blocked: true)
        let app = try makeApp(resolver)
        defer { app.exitPlayback() }
        for _ in 0..<8 {
            let item = video()
            let passing = Task { await app.prepareAfterDwell(item) }
            try await Task.sleep(for: .milliseconds(20))
            passing.cancel()
            await passing.value
        }
        let none = await resolver.requests
        XCTAssertEqual(none, [])
        let first = video(), second = video()
        let dwell = Task { await app.prepareAfterDwell(first) }
        try await waitFor { await resolver.requests.count == 1 }
        dwell.cancel()
        await dwell.value
        let another = Task { await app.prepareAfterDwell(second) }
        defer { another.cancel() }
        try await Task.sleep(for: .milliseconds(650))
        let afterSecondDwell = await resolver.requests
        XCTAssertEqual(afterSecondDwell, [first.id])
        app.startPlayback(video: second)
        try await waitFor { await resolver.requests == [first.id, second.id] }
        await resolver.unblock()
    }

    func testReturningToTheClosedVideoLeavesPreparationForTheNextCard() async throws {
        try await requireFixture()
        let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"))
        let app = try makeApp(resolver)
        let closed = video(), next = video()
        defer { app.exitPlayback() }
        app.startPlayback(video: closed)
        try await waitFor { app.activeStream != nil && !app.isResolvingPlayback }
        app.exitPlayback()

        let restored = Task { await app.prepareAfterDwell(closed) }
        defer { restored.cancel() }
        try await Task.sleep(for: .milliseconds(650))
        let onReturn = await resolver.requests
        XCTAssertEqual(onReturn, [closed.id])
        XCTAssertNil(app.preparation)
        restored.cancel()
        await restored.value

        let focus = Task { await app.prepareAfterDwell(next) }
        defer { focus.cancel() }
        try await waitFor { app.preparation?.videoID == next.id }
        app.startPlayback(video: next)
        try await waitFor { app.activeStream?.videoID == next.id }
        let afterPlay = await resolver.requests
        XCTAssertEqual(afterPlay, [closed.id, next.id])
    }

    func testFocusLossOnlyCancelsTheCardThatLostFocus() async throws {
        let resolver = Resolver(url: base, blocked: true)
        let app = try makeApp(resolver)
        let first = video(), second = video()
        let a = Task { await app.prepareWhileFocused(first) }
        try await waitFor { await resolver.requests.count == 1 }
        let b = Task { await app.prepareWhileFocused(second) }
        try await waitFor { await resolver.requests.count == 2 }
        a.cancel()
        await a.value
        XCTAssertEqual(app.preparation?.videoID, second.id)
        XCTAssertNil(app.activeVideo)
        XCTAssertEqual(app.playerSnapshot.phase, .idle)
        b.cancel()
        await b.value
        XCTAssertNil(app.preparation)
        let live = YouTubeVideo(id: first.id, title: "Live", channelTitle: "", durationSeconds: 60, isLive: true)
        await app.prepareWhileFocused(live)
        let requests = await resolver.requests
        XCTAssertEqual(requests, [first.id, second.id])
    }

    func testPlayClaimsInFlightPreparationBeforeFocusLeaves() async throws {
        try await requireFixture()
        let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"), blocked: true)
        let app = try makeApp(resolver)
        let picked = video()
        let focus = Task { await app.prepareWhileFocused(picked) }
        defer { focus.cancel(); app.exitPlayback() }
        try await waitFor { await resolver.requests.count == 1 }
        app.startPlayback(video: picked)
        focus.cancel()
        await focus.value
        await resolver.unblock()
        try await waitFor { app.activeStream != nil && !app.isResolvingPlayback }
        let requests = await resolver.requests
        XCTAssertEqual(requests, [picked.id])
    }

    func testExpiringPreparationIsResolvedAgain() async throws {
        try await requireFixture()
        let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"), firstExpiry: Date().addingTimeInterval(45))
        let app = try makeApp(resolver)
        let picked = video()
        let focus = Task { await app.prepareWhileFocused(picked) }
        defer { focus.cancel(); app.exitPlayback() }
        try await waitFor { await resolver.requests.count == 1 }
        app.startPlayback(video: picked)
        try await waitFor { app.activeStream != nil && !app.isResolvingPlayback }
        let requests = await resolver.requests
        XCTAssertEqual(requests, [picked.id, picked.id])
        XCTAssertTrue(app.activeStream?.isFresh() == true)
    }

    func testReadyPlayerAndItemSurvivePlayAndFirstFrameRequiresAWindow() async throws {
        try await requireFixture()
        let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"))
        let app = try makeApp(resolver)
        let picked = video()
        let focus = Task { await app.prepareWhileFocused(picked) }
        defer { focus.cancel(); app.exitPlayback() }
        try await waitFor { app.preparation?.readyToPlay == true }
        let prepared = try XCTUnwrap(app.preparation?.native)
        XCTAssertEqual(prepared.player.rate, 0)
        XCTAssertNil(app.lastFirstFrameMs)
        XCTAssertEqual(app.playerSnapshot.phase, .idle)
        app.startPlayback(video: picked)
        focus.cancel()
        try await waitFor { !app.isResolvingPlayback }
        XCTAssertNil(app.lastFirstFrameMs)
        let view = try mount(app.playbackEngine)
        defer { view.removeFromSuperview() }
        let layer = try XCTUnwrap((view as? PlayerSurfaceView)?.playerLayer)
        XCTAssertTrue(layer.player === prepared.player)
        XCTAssertTrue(layer.player?.currentItem === prepared.item)
        try await waitFor { app.lastFirstFrameMs != nil }
        XCTAssertTrue(layer.isReadyForDisplay)
        let requests = await resolver.requests
        XCTAssertEqual(requests, [picked.id])
    }

    func testPhoneSeekDuringHandoffOverridesThePreparedPosition() async throws {
        try await requireFixture()
        let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"))
        let app = try makeApp(resolver)
        let picked = video()
        let focus = Task { await app.prepareWhileFocused(picked) }
        let view = try mount(app.playbackEngine)
        defer { focus.cancel(); app.exitPlayback(); view.removeFromSuperview() }
        try await waitFor { app.preparation?.readyToPlay == true }
        let prepared = try XCTUnwrap(app.preparation?.native)
        app.startPlayback(video: picked)
        app.handleLoungeCommand(.seekTo(seconds: 8))
        app.handleLoungeCommand(.pause)
        try await waitFor { app.lastFirstFrameMs != nil }
        XCTAssertFalse((view as? PlayerSurfaceView)?.playerLayer.player === prepared.player)
        XCTAssertEqual(app.playerSnapshot.phase, .paused)
        XCTAssertEqual(app.playerSnapshot.positionSeconds, 8, accuracy: 0.2)
    }

    func testExitingWhileRetryInvalidatesAnUnopenedStreamKeepsTheManualMark() async throws {
        try await requireFixture()
        let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"))
        let app = try makeApp(resolver)
        let sink = GatedSink()
        await app.progressEngine.setRemoteSink(sink)
        let picked = video()
        await app.markWatched(app.videoActions(for: picked))
        app.startPlayback(video: picked)
        try await waitFor { app.activeStream != nil && !app.isResolvingPlayback }
        await resolver.holdInvalidation()
        defer { Task { await resolver.unblock() } }
        app.retryPlayback()
        try await waitFor { await resolver.invalidating }
        app.exitPlayback()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(app.lastFirstFrameMs)
        XCTAssertTrue(sink.events.isEmpty)
        let saved = await app.progressEngine.resumeRecord(accountID: "guest", videoID: picked.id)
        XCTAssertNotNil(saved?.markedWatchedAt)
    }

    func testStartupRetryKeepsPhoneSeekAndPauseAfterLoad() async throws {
        try await requireFixture()
        let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"))
        let app = try makeApp(resolver)
        let picked = video()
        defer { app.exitPlayback() }
        app.startPlayback(video: picked)
        try await waitFor { app.activeStream != nil && !app.isResolvingPlayback }
        XCTAssertNil(app.lastFirstFrameMs)
        app.handleLoungeCommand(.seekTo(seconds: 8))
        app.handleLoungeCommand(.pause)
        var failed = app.playerSnapshot
        failed.phase = .failed("First rendition failed before display")
        app.playbackEngine.onSnapshotChange?(failed)
        try await waitFor { await resolver.requests.count == 2 && !app.isResolvingPlayback }
        let view = try mount(app.playbackEngine)
        defer { view.removeFromSuperview() }
        try await waitFor { app.lastFirstFrameMs != nil }
        XCTAssertEqual(app.playerSnapshot.phase, .paused)
        XCTAssertEqual(app.playerSnapshot.positionSeconds, 8, accuracy: 0.2)
        let requests = await resolver.requests
        XCTAssertEqual(requests, [picked.id, picked.id])
    }

    func testNextAdoptsTheQueuedPlayerWithoutStartingTheNextWatchEarly() async throws {
        try await requireFixture()
        let resolver = Resolver(url: base.appendingPathComponent("media/sample.mp4"))
        let app = try makeApp(resolver)
        app.setAutoplayQueue(true)
        let first = video(), second = video()
        let view = try mount(app.playbackEngine)
        defer { app.exitPlayback(); view.removeFromSuperview() }
        app.startPlayback(video: first, queue: [first, second])
        try await waitFor { app.preparation?.readyToPlay == true }
        let prepared = try XCTUnwrap(app.preparation?.native)
        XCTAssertEqual(app.activeVideo?.id, first.id)
        XCTAssertEqual(app.preparation?.videoID, second.id)
        XCTAssertEqual(prepared.player.rate, 0)
        let surface = try XCTUnwrap(view as? PlayerSurfaceView)
        let initialLayer = surface.playerLayer
        app.playNextInQueue()
        try await waitFor { app.playerSnapshot.firstFrameMs != nil }
        XCTAssertEqual(app.activeVideo?.id, second.id)
        XCTAssertFalse(surface.playerLayer === initialLayer)
        XCTAssertTrue(surface.playerLayer.player === prepared.player)
        XCTAssertTrue(surface.playerLayer.isReadyForDisplay)
        let requests = await resolver.requests
        XCTAssertEqual(requests, [first.id, second.id])
    }

    private func splitStream() -> ResolvedStream {
        var stream = ResolvedStream(
            videoID: "split", title: "Test", durationSeconds: 20,
            primaryFormat: PlaybackFormat(id: "split", url: base.appendingPathComponent("media/split-video.mp4"),
                                          mimeType: "video/mp4", height: 720, videoCodec: "vp9"),
            resolverEngine: "fixture"
        )
        stream.separateAudio = [.init(id: "en", url: base.appendingPathComponent("media/split-audio.mp4"),
                                      label: "English", languageCode: "en")]
        return stream
    }

    func testWebMResumeUsesOnlyTheSignedPairAndItsOwnCue() throws {
        var stream = splitStream()
        let video = stream.primaryFormat.url, audio = stream.separateAudio[0].url
        stream.sabrVideoSegment = 176..<182
        XCTAssertEqual(stream.automaticResumePosition(180), 180)
        stream.primedFiles = .init(video: video, audio: audio, signedIn: true, videoSegment: 174.133..<181.067)
        XCTAssertEqual(stream.automaticResumePosition(180), 175.05, accuracy: 0.001)
        XCTAssertEqual(stream.automaticResumePosition(175), 174.183, accuracy: 0.001)
        XCTAssertEqual(stream.automaticResumePosition(181.067), 181.067)
        XCTAssertEqual(stream.automaticResumePosition(174), 174)
        let restored = try JSONDecoder().decode(ResolvedStream.self, from: JSONEncoder().encode(stream))
        XCTAssertNil(restored.primedFiles)
        for pair in [(video, audio, false), (base, audio, true), (video, base, true)] {
            stream.primedFiles = .init(video: pair.0, audio: pair.1, signedIn: pair.2, videoSegment: 174.133..<181.067)
            XCTAssertEqual(stream.automaticResumePosition(180), 180)
        }
    }

    func testPrimedMPVResumeBoundsBothOpensAndResetsRangesOnReplacement() async throws {
        try await requireFixture()
        func counts() async throws -> [String: Int] {
            let (data, _) = try await URLSession.shared.data(from: base.appendingPathComponent("debug/requests"))
            return try JSONDecoder().decode([String: Int].self, from: data)
        }
        var stream = splitStream()
        let video = stream.primaryFormat.url, audio = stream.separateAudio[0].url
        stream.primedFiles = .init(video: video, audio: audio, signedIn: true, videoSegment: 6..<12)
        let engine = MPVPlaybackEngine()
        let view = try mount(engine)
        defer { engine.stop(); engine.shutdown(); view.removeFromSuperview() }
        for primed in [true, false, true] {
            let before = try await counts()
            engine.setSeparateAudio(stream.separateAudio, primedFiles: primed ? stream.selectedPrimedFiles : nil)
            let start = primed ? stream.automaticResumePosition(11.5) : 11.5
            engine.load(url: video, startPosition: start, title: "Test", channel: "Test", qualityLabel: "720p",
                        shouldStartPaused: { true })
            try await waitFor { engine.snapshot.firstFrameMs != nil && engine.snapshot.selectedAudioTrackID == "separate:en" }
            XCTAssertEqual(engine.startupTiming.resuming, true)
            XCTAssertEqual(engine.readAheadSeconds, primed ? 12 : 30)
            XCTAssertEqual(engine.snapshot.positionSeconds, primed ? 6.55 : 11.5, accuracy: 0.2)
            let after = try await counts()
            for url in [video, audio] {
                let key = url.path + (primed ? "#bounded" : "#unbounded")
                XCTAssertGreaterThan(after[key, default: 0], before[key, default: 0], key)
            }
        }
        engine.seek(to: 14.25)
        try await waitFor { !engine.snapshot.isSeeking && abs(engine.snapshot.positionSeconds - 14.25) < 0.2 }
        XCTAssertEqual(engine.readAheadSeconds, 12)
        engine.play()
        try await waitFor { engine.snapshot.positionSeconds > 14.8 }
        XCTAssertEqual(engine.readAheadSeconds, 30)
    }

    func testMPVPreparationHoldsTheClockAndSelectsSeparateAudioOnPlay() async throws {
        try await requireFixture()
        let engine = MPVPlaybackEngine()
        var stream = splitStream()
        stream.primedFiles = .init(video: stream.primaryFormat.url, audio: stream.separateAudio[0].url, signedIn: true)
        var firstFrames = 0, snapshots = 0
        engine.onFirstFrame = { _ in firstFrames += 1 }
        engine.onSnapshotChange = { _ in snapshots += 1 }
        defer { engine.stop(); engine.shutdown() }
        engine.prepare(stream: stream, startPosition: 0)
        try await waitFor { engine.hasDecodedFrame }
        XCTAssertEqual(engine.readAheadSeconds, 3)
        let loaded = try XCTUnwrap(engine.startupTiming.fileLoadedMs)
        let restart = try XCTUnwrap(engine.startupTiming.firstRestartMs)
        XCTAssertEqual(engine.startupTiming.resuming, false)
        XCTAssertGreaterThanOrEqual(restart, loaded)
        XCTAssertNil(engine.startupTiming.claimMs)
        XCTAssertNil(engine.startupTiming.visibleMs)
        XCTAssertNil(engine.snapshot.firstFrameMs)
        XCTAssertEqual(firstFrames, 0)
        XCTAssertEqual(snapshots, 0)
        XCTAssertTrue(engine.canPromote)
        XCTAssertLessThan(engine.snapshot.positionSeconds, 0.1)
        engine.promote(title: "Test", channel: "Test", rate: 1.25, shouldStartPaused: { true })
        let claim = try XCTUnwrap(engine.startupTiming.claimMs)
        XCTAssertGreaterThanOrEqual(claim, restart)
        try await waitFor { engine.snapshot.selectedAudioTrackID == "separate:en" }
        XCTAssertEqual(firstFrames, 0)
        XCTAssertNil(engine.snapshot.firstFrameMs)
        let view = try mount(engine)
        defer { view.removeFromSuperview() }
        try await waitFor { engine.snapshot.firstFrameMs != nil }
        XCTAssertEqual(engine.startupTiming.firstRestartMs, restart)
        let visible = try XCTUnwrap(engine.startupTiming.visibleMs)
        let engineMs = try XCTUnwrap(engine.snapshot.firstFrameMs)
        XCTAssertEqual(Double(visible - claim), Double(engineMs), accuracy: 1)
        XCTAssertEqual(engine.snapshot.phase, .paused)
        XCTAssertEqual(engine.snapshot.rate, 1.25)
        engine.play()
        try await waitFor { engine.snapshot.positionSeconds > 0.25 }
        XCTAssertEqual(firstFrames, 1)

        engine.load(url: stream.primaryFormat.url, title: "Test", channel: "Test", qualityLabel: "Auto")
        XCTAssertNil(engine.startupTiming.claimMs)
        XCTAssertNil(engine.startupTiming.firstRestartMs)
        XCTAssertNil(engine.startupTiming.fileLoadedMs)
        XCTAssertNil(engine.startupTiming.visibleMs)
    }
}

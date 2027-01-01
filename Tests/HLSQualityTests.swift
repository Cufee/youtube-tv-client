import AVFoundation
import CoreVideo
import UIKit
import XCTest
@testable import YouTubeTV

@MainActor
final class HLSQualityTests: XCTestCase {
    private var base: URL {
        let port = UInt16(ProcessInfo.processInfo.environment["YT_FIXTURE_PORT"] ?? "") ?? 44199
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    private func requireFixture() async throws {
        let health = try? await URLSession.shared.data(from: base.appendingPathComponent("healthz"))
        guard (health?.1 as? HTTPURLResponse)?.statusCode == 200 else { throw XCTSkip("Fixture server not running") }
    }

    private func stream(_ url: URL) -> ResolvedStream {
        ResolvedStream(videoID: "quality", title: "Quality", durationSeconds: 24,
                       primaryFormat: .init(id: "hls", url: url, mimeType: "application/x-mpegURL", height: 1080, isHLS: true),
                       resolverEngine: "fixture")
    }

    private var video: YouTubeVideo {
        YouTubeVideo(id: "quality", title: "Quality", channelTitle: "Test", durationSeconds: 24)
    }

    private func makeApp(_ resolver: RenewingResolver) throws -> (AppState, AVPlayerPlaybackEngine, AVPlayer) {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        defaults.set(false, forKey: "allow_hdr")
        let app = AppState(defaults: defaults, streamResolver: resolver)
        let engine = try XCTUnwrap(app.playbackEngine as? AVPlayerPlaybackEngine)
        let player = try XCTUnwrap((engine.makePlayerView() as? PlayerSurfaceView)?.playerLayer.player)
        return (app, engine, player)
    }

    private func fault(_ url: URL, status: Int = 0, delay: Int = 0) async throws {
        var request = URLRequest(url: base.appendingPathComponent("debug/fault"))
        request.httpMethod = "POST"
        let path = url.path + (url.query.map { "?" + $0 } ?? "")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["path": path, "status": status, "delayMs": delay])
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    private func mediaRequests() async throws -> [String: Int] {
        let (data, _) = try await URLSession.shared.data(from: base.appendingPathComponent("debug/requests"))
        return try JSONDecoder().decode([String: Int].self, from: data)
    }

    private func videoRequests(_ height: Int) async throws -> Int {
        try await mediaRequests()["/media/hls/quality_\(height).m3u8", default: 0]
    }

    private func waitFor(_ state: String, _ condition: () -> Bool) async throws {
        struct Timeout: Error { let waitingFor: String }
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Timeout(waitingFor: state) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private actor RenewingResolver: StreamResolver {
        nonisolated let supportsDeliveryRecovery = true
        private let original: ResolvedStream
        private let renewed: ResolvedStream?
        private let failFirstRefresh: Bool
        private(set) var renewals = 0

        init(_ original: ResolvedStream, _ renewed: ResolvedStream?, failFirstRefresh: Bool = false) {
            self.original = original
            self.renewed = renewed
            self.failFirstRefresh = failFirstRefresh
        }

        func invalidateCache(videoID: String?) async { renewals += 1 }
        func resolve(videoID: String, preferredMaxHeight: Int) async throws -> ResolvedStream {
            if renewals == 0 { return original }
            guard let renewed, !failFirstRefresh || renewals > 1 else { throw URLError(.timedOut) }
            return renewed
        }
    }

    func testFailedRenewalKeepsTheCurrentPicturePlaying() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/quality.m3u8")
            .appending(queryItems: [.init(name: "delivery", value: UUID().uuidString)])
        let resolver = RenewingResolver(stream(url), nil)
        let (app, engine, player) = try makeApp(resolver)
        defer { app.exitPlayback() }
        app.startPlayback(video: video)
        try await waitFor("Auto playback") {
            player.timeControlStatus == .playing && app.playerSnapshot.qualityOptions.count == 2
        }
        let before = try XCTUnwrap(player.currentItem)
        try await fault(url, status: 410)
        engine.selectQuality(label: "1080p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("renewal to finish") { app.playerSnapshot.selectedQualityLabel == nil && !app.isResolvingPlayback }
        let renewals = await resolver.renewals
        XCTAssertEqual(renewals, 1)
        XCTAssertTrue(player.currentItem === before)
        XCTAssertNil(app.playerError)
        XCTAssertEqual(app.activeStream?.primaryFormat.url, url)
        let now = player.currentTime().seconds
        try await waitFor("old media still playing") { player.currentTime().seconds > now + 0.25 }
        try await fault(url)
        engine.selectQuality(label: "1080p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("next request can succeed") {
            player.currentItem !== before && app.playerSnapshot.videoHeight == 1080 && player.timeControlStatus == .playing
        }
    }

    func testMixedMasterExpiringAfterInspectionRenewsOnceOnPlay() async throws {
        try await requireFixture()
        let fresh = base.appendingPathComponent("media/hls/quality.m3u8")
            .appending(queryItems: [.init(name: "mixed", value: "1")])
        let url = fresh.appending(queryItems: [.init(name: "delivery", value: UUID().uuidString)])
        let asset = AVURLAsset(url: url)
        let variants = try await asset.load(.variants)
        XCTAssertEqual(variants.filter { $0.videoAttributes?.videoRange == .sdr }.count, 2)
        var source = stream(url)
        source.playbackAsset = asset
        try await fault(url, status: 410)
        let resolver = RenewingResolver(source, stream(fresh))
        let (app, _, player) = try makeApp(resolver)
        defer { app.exitPlayback() }
        app.startPlayback(video: video)
        try await waitFor("renewed SDR playback") {
            player.timeControlStatus == .playing && app.playerSnapshot.qualityOptions.count == 2
        }
        let renewals = await resolver.renewals
        XCTAssertEqual(renewals, 1)
        XCTAssertNil(app.playerError)
        XCTAssertEqual(app.activeStream?.primaryFormat.url, fresh)
        let current = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let selected = try await current.load(.variants)
        XCTAssertEqual(selected.count, 2)
        XCTAssertTrue(selected.allSatisfy { $0.videoAttributes?.videoRange == .sdr })
    }

    func testExpiredMasterRenewsAtTheRequestedQualityAndPausedPosition() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/quality.m3u8")
        let original = url.appending(queryItems: [.init(name: "delivery", value: UUID().uuidString)])
        let resolver = RenewingResolver(stream(original), stream(url))
        let (app, engine, player) = try makeApp(resolver)
        let surface = try XCTUnwrap(engine.makePlayerView() as? PlayerSurfaceView)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        surface.frame = window.bounds
        window.addSubview(surface)
        defer { app.exitPlayback(); surface.removeFromSuperview() }
        app.startPlayback(video: video, explicitStartPosition: 7)
        try await waitFor("playing before expiry") {
            app.playerSnapshot.firstFrameMs != nil && app.playerSnapshot.qualityOptions.count == 2 &&
            player.currentTime().seconds >= 7 && app.playerSnapshot.selectedAudioTrackID != nil
        }
        app.pausePlayback()
        let before = app.playerSnapshot.positionSeconds
        let alternate = try XCTUnwrap(app.playerSnapshot.audioTracks.first { $0.languageCode == "es" })
        engine.selectAudioTrack(id: alternate.id)
        try await waitFor("Spanish audio") { app.playerSnapshot.selectedAudioTrackID == alternate.id }
        try await fault(original, status: 410)
        engine.selectQuality(label: "1080p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("renewed, paused 1080p") {
            app.activeStream?.primaryFormat.url == url && player.currentItem?.status == .readyToPlay &&
            engine.snapshot.selectedQualityLabel == "1080p" && engine.snapshot.playingQualityLabel == "1080p" &&
            (player.currentItem?.asset as? AVURLAsset)?.url.scheme == "yttv-variants" &&
            abs(player.currentTime().seconds - before) < 0.3
        }
        let renewals = await resolver.renewals
        XCTAssertEqual(renewals, 1)
        XCTAssertNil(app.playerError)
        XCTAssertEqual(app.playerSnapshot.phase, .paused)
        XCTAssertEqual(player.rate, 0)
        app.resumePlayback()
        try await waitFor("resumed in Spanish") {
            player.currentTime().seconds > before + 0.35 &&
            engine.snapshot.audioTracks.first { $0.id == engine.snapshot.selectedAudioTrackID }?.languageCode == "es"
        }
        let current = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let active = try await current.load(.variants)
        XCTAssertEqual(active.map { $0.videoAttributes?.presentationSize.height }, [1080])
    }

    func testExpiredVideoPlaylistRenewsWithoutDowngrading() async throws {
        try await requireFixture()
        let fresh = base.appendingPathComponent("media/hls/quality.m3u8")
        let isolated = URLQueryItem(name: "isolated", value: "1")
        let original = fresh.appending(queryItems: [isolated])
        let rendition = base.appendingPathComponent("media/hls/quality_1080.m3u8").appending(queryItems: [isolated])
        try await fault(rendition)
        let resolver = RenewingResolver(stream(original), stream(fresh))
        let (app, engine, player) = try makeApp(resolver)
        defer { app.exitPlayback() }
        app.startPlayback(video: video, explicitStartPosition: 5)
        try await waitFor("both qualities") { engine.snapshot.qualityOptions.count == 2 && player.currentTime().seconds >= 5 }
        engine.selectQuality(label: "720p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("fixed 720p") {
            (player.currentItem?.asset as? AVURLAsset)?.url.scheme == "yttv-variants" &&
                player.timeControlStatus == .playing && engine.snapshot.videoHeight == 720
        }
        try await fault(rendition, status: 410)
        let before = player.currentTime().seconds
        engine.selectQuality(label: "1080p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("new 1080p media after AVPlayer failed to load the original rendition") {
            app.activeStream?.primaryFormat.url == fresh && player.timeControlStatus == .playing &&
                engine.snapshot.videoHeight == 1080 && player.currentTime().seconds > before + 0.25
        }
        let renewals = await resolver.renewals
        XCTAssertEqual(renewals, 1)
        XCTAssertEqual(engine.snapshot.selectedQualityLabel, "1080p")
        XCTAssertEqual(engine.snapshot.playingQualityLabel, "1080p")
        let asset = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let variants = try await asset.load(.variants)
        XCTAssertEqual(variants.map { $0.videoAttributes?.presentationSize.height }, [1080])
        try await fault(rendition)
    }

    func testRenewedFileDeliveryOpensTheChosenFileAndKeepsThePause() async throws {
        try await requireFixture()
        let original = base.appendingPathComponent("media/hls/quality.m3u8")
            .appending(queryItems: [.init(name: "delivery", value: UUID().uuidString)])
        let file = base.appendingPathComponent("media/sample.mp4")
        let replacement = ResolvedStream(
            videoID: "quality", title: "Quality", durationSeconds: 20,
            primaryFormat: .init(id: "high", url: base.appendingPathComponent("unused.mp4"),
                                 mimeType: "video/mp4", height: 1080, videoCodec: "avc1"),
            alternateFormats: [.init(id: "selected", url: file, mimeType: "video/mp4", height: 720, videoCodec: "avc1")],
            resolverEngine: "fixture"
        )
        let resolver = RenewingResolver(stream(original), replacement)
        let (app, engine, player) = try makeApp(resolver)
        defer { app.exitPlayback() }
        app.startPlayback(video: video, explicitStartPosition: 4)
        try await waitFor("Auto playing") {
            player.currentTime().seconds >= 4 && player.timeControlStatus == .playing && engine.snapshot.qualityOptions.count == 2
        }
        app.pausePlayback()
        let position = app.playerSnapshot.positionSeconds
        try await fault(original, status: 410)
        engine.selectQuality(label: "720p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("playing the requested file at the paused position") {
            (player.currentItem?.asset as? AVURLAsset)?.url == file && player.currentItem?.status == .readyToPlay &&
            abs(player.currentTime().seconds - position) < 0.3
        }
        XCTAssertEqual(app.chosenQualityLabel, "720p")
        XCTAssertEqual(app.activeStream?.primaryFormat.url, file)
        XCTAssertEqual(app.playerSnapshot.phase, .paused)
        XCTAssertEqual(player.rate, 0)
        app.resumePlayback()
        try await waitFor("resumed file") {
            player.currentTime().seconds > position + 0.25 && player.currentItem?.presentationSize.height == 720
        }
    }

    func testReturningToAutoRenewsTheFullLadderAfterAnItemFailure() async throws {
        try await requireFixture()
        let fresh = base.appendingPathComponent("media/hls/quality.m3u8")
        let original = fresh.appending(queryItems: [.init(name: "delivery", value: UUID().uuidString)])
        let resolver = RenewingResolver(stream(original), stream(fresh))
        let (app, engine, player) = try makeApp(resolver)
        defer { app.exitPlayback() }
        app.startPlayback(video: video)
        try await waitFor("Auto playing") { player.timeControlStatus == .playing && engine.snapshot.qualityOptions.count == 2 }
        engine.selectQuality(label: "720p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("fixed 720p") {
            (player.currentItem?.asset as? AVURLAsset)?.url.scheme == "yttv-variants" && engine.snapshot.videoHeight == 720
        }
        engine.selectQuality(label: nil, shouldStartPaused: app.recheckPauseRequested)
        let auto = try XCTUnwrap(player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: auto)
        try await waitFor("renewed Auto") {
            player.currentItem !== auto && app.activeStream?.primaryFormat.url == fresh && player.timeControlStatus == .playing
        }
        let asset = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let variants = try await asset.load(.variants)
        XCTAssertEqual(variants.count, 2)
        XCTAssertNil(engine.snapshot.selectedQualityLabel)
        let renewals = await resolver.renewals
        XCTAssertEqual(renewals, 1)
    }

    func testAutomaticResumeUsesOnlyTheMatchingSegmentAndReplaysAtMostFiveSeconds() throws {
        var source = stream(base.appendingPathComponent("d/test/master.m3u8"))
        XCTAssertEqual(source.automaticResumePosition(55), 55)
        source.sabrVideoSegment = 52.1..<58
        XCTAssertEqual(source.automaticResumePosition(55), 52.15, accuracy: 0.001)
        XCTAssertEqual(source.automaticResumePosition(52.12), 52.12)
        XCTAssertEqual(source.automaticResumePosition(58), 58)
        XCTAssertEqual(source.automaticResumePosition(51), 51)
        source.sabrVideoSegment = 1624.5..<1631.5
        XCTAssertEqual(source.automaticResumePosition(1630), 1625.05, accuracy: 0.001)
        source.sabrVideoSegment = 0..<6
        XCTAssertEqual(source.automaticResumePosition(0), 0)
        XCTAssertGreaterThan(source.automaticResumePosition(5.1), 0.5)
        let restored = try JSONDecoder().decode(ResolvedStream.self, from: JSONEncoder().encode(source))
        XCTAssertNil(restored.sabrVideoSegment)
    }

    func testOnlyCoreMastersOpenWithTheFirstEligibleVariant() {
        let core = base.appendingPathComponent("d/test/master.m3u8")
        let item = PreparedAVPlayer.makeItem(url: core, headers: [:], asset: nil)
        XCTAssertTrue(item.startsOnFirstEligibleVariant)
        XCTAssertEqual(item.preferredForwardBufferDuration, 3)
        for url in [base.appendingPathComponent("media/hls/master.m3u8"),
                    base.appendingPathComponent("d/test/files/0"),
                    URL(string: "https://example.com/d/test/master.m3u8")!] {
            let other = PreparedAVPlayer.makeItem(url: url, headers: [:], asset: nil)
            XCTAssertFalse(other.startsOnFirstEligibleVariant)
            XCTAssertEqual(other.preferredForwardBufferDuration, 0)
        }
    }

    func testOnlySavedResumesReplayTheSegmentOnColdAndPreparedStarts() async throws {
        try await requireFixture()
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        enum Start { case cold, prepared, explicit, phone }
        for start in [Start.cold, .prepared, .explicit, .phone] {
            var source = stream(base.appendingPathComponent("media/hls/master.m3u8"))
            source.sabrVideoSegment = 6..<12
            let (app, engine, _) = try makeApp(RenewingResolver(source, nil))
            let surface = try XCTUnwrap(engine.makePlayerView() as? PlayerSurfaceView)
            surface.frame = window.bounds
            window.addSubview(surface)
            let saved = 10.75
            await app.progressEngine.beginSession(accountID: "guest", video: video, startPosition: 0, duration: 24)
            await app.progressEngine.endSession(position: saved, duration: 24, reason: "exit")
            let focus = Task { if start != .cold { await app.prepareWhileFocused(video) } }
            defer { focus.cancel(); app.exitPlayback(); surface.removeFromSuperview() }
            if start != .cold {
                try await waitFor("prepared saved resume") { app.preparation?.readyToPlay == true }
                let prepared = try XCTUnwrap(app.preparation?.native)
                XCTAssertEqual(prepared.player.currentTime().seconds, 6.05, accuracy: 0.2)
                XCTAssertEqual(prepared.item.preferredForwardBufferDuration, 3)
            }
            app.startPlayback(video: video, explicitStartPosition: start == .explicit ? saved : nil)
            if start == .phone { app.handleLoungeCommand(.seekTo(seconds: 9)) }
            app.handleLoungeCommand(.pause)
            try await waitFor("visible paused picture") { app.lastFirstFrameMs != nil }
            let expected = start == .phone ? 9 : start == .explicit ? saved : 6.05
            let player = try XCTUnwrap(surface.playerLayer.player)
            XCTAssertEqual(engine.startupTiming?.adopted, start == .prepared)
            XCTAssertEqual(player.currentTime().seconds, expected, accuracy: 0.2)
            XCTAssertEqual(app.playerSnapshot.positionSeconds, expected, accuracy: 0.2)
            XCTAssertEqual(player.currentItem?.preferredForwardBufferDuration, 0)
            XCTAssertEqual(player.rate, 0)
        }
    }

    func testResumeStartsAtTheTargetSegmentEvenDuringPreparationHandoff() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/master.m3u8")
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        for preparing in [false, true] {
            let engine = AVPlayerPlaybackEngine()
            let surface = try XCTUnwrap(engine.makePlayerView() as? PlayerSurfaceView)
            surface.frame = window.bounds
            window.addSubview(surface)
            defer { engine.stop(); surface.removeFromSuperview() }
            let before = try await mediaRequests()
            if preparing {
                engine.nextPreparedPlayer = PreparedAVPlayer(stream: stream(url), startPosition: 61)
            }
            engine.load(url: url, startPosition: 61, title: "Resume", channel: "Test", qualityLabel: "Auto",
                        shouldStartPaused: { true })
            try await waitFor("paused resume frame") { engine.snapshot.firstFrameMs != nil }
            let player = try XCTUnwrap(surface.playerLayer.player)
            XCTAssertTrue(surface.playerLayer.isReadyForDisplay)
            XCTAssertEqual(engine.snapshot.phase, .paused)
            XCTAssertEqual(player.currentTime().seconds, 61, accuracy: 0.2)
            XCTAssertEqual(player.rate, 0)
            let timing = try XCTUnwrap(engine.startupTiming)
            XCTAssertTrue(timing.resuming)
            XCTAssertEqual(timing.adopted, preparing)
            let ready = try XCTUnwrap(timing.itemReadyMs)
            let display = try XCTUnwrap(timing.displayReadyMs)
            XCTAssertLessThanOrEqual(ready, display)
            XCTAssertLessThanOrEqual(display, try XCTUnwrap(engine.snapshot.firstFrameMs))
            let after = try await mediaRequests()
            let first = "/media/hls/seg_main_000.ts", target = "/media/hls/seg_main_010.ts"
            XCTAssertEqual(after[first, default: 0], before[first, default: 0])
            XCTAssertGreaterThan(after[target, default: 0], before[target, default: 0])
        }
    }

    func testPreReadySeekOverridesResumeBeforeTheFirstDisplayedFrame() async throws {
        try await requireFixture()
        let engine = AVPlayerPlaybackEngine()
        let surface = try XCTUnwrap(engine.makePlayerView() as? PlayerSurfaceView)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        surface.frame = window.bounds
        window.addSubview(surface)
        defer { engine.stop(); surface.removeFromSuperview() }
        let player = try XCTUnwrap(surface.playerLayer.player)
        var landed: [Double] = []
        engine.onDidSeek = { landed.append($0) }
        let url = base.appendingPathComponent("media/hls/master.m3u8").appending(queryItems: [
            .init(name: "seeking", value: UUID().uuidString)
        ])
        try await fault(url, delay: 150)
        let old = "/media/hls/seg_main_010.ts"
        let before = try await mediaRequests()
        engine.load(url: url, startPosition: 61, title: "Resume", channel: "Test", qualityLabel: "Auto")
        engine.seek(to: 90)
        engine.pause()
        try await waitFor("the phone's position") { engine.snapshot.firstFrameMs != nil }
        XCTAssertEqual(landed.count, 1)
        XCTAssertEqual(try XCTUnwrap(landed.last), 90, accuracy: 0.2)
        XCTAssertEqual(player.currentTime().seconds, 90, accuracy: 0.2)
        let after = try await mediaRequests()
        XCTAssertEqual(after[old, default: 0], before[old, default: 0])
        XCTAssertFalse(engine.snapshot.isSeeking)
        XCTAssertEqual(engine.snapshot.phase, .paused)
    }

    func testQualitySwitchCarriesEmbeddedSubtitlesRateAndSeekTarget() async throws {
        try await requireFixture()
        let engine = AVPlayerPlaybackEngine()
        let surface = try XCTUnwrap(engine.makePlayerView() as? PlayerSurfaceView)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        surface.frame = window.bounds
        window.addSubview(surface)
        defer { engine.stop(); surface.removeFromSuperview() }
        let player = try XCTUnwrap(surface.playerLayer.player)
        engine.load(url: base.appendingPathComponent("media/hls/master.m3u8"),
                    title: "Subtitles", channel: "Test", qualityLabel: "Auto")
        try await waitFor("embedded captions and quality") {
            engine.snapshot.firstFrameMs != nil && !engine.snapshot.qualityOptions.isEmpty &&
            engine.snapshot.captionTracks.contains(where: \.isEmbedded)
        }
        let captions = try XCTUnwrap(engine.snapshot.captionTracks.first { $0.isEmbedded })
        engine.selectCaptionTrack(id: captions.id)
        engine.setRate(1.25)
        let original = try XCTUnwrap(player.currentItem)
        engine.seek(to: 61)
        engine.selectQuality(label: "720p", shouldStartPaused: { false })
        try await waitFor("playing the requested position with subtitles") {
            player.currentItem !== original && player.timeControlStatus == .playing &&
            player.currentTime().seconds > 61.3 && !engine.snapshot.isSeeking &&
            engine.snapshot.captionText?.contains("Stream subtitle") == true
        }
        XCTAssertEqual(engine.snapshot.selectedCaptionTrackID, captions.id)
        XCTAssertEqual(engine.snapshot.playingQualityLabel, "720p")
        XCTAssertEqual(player.rate, 1.25)
        XCTAssertLessThan(player.currentTime().seconds, 69)
    }

    func testSupersededSelectionCannotOverwriteAutoOrANewVideo() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/quality.m3u8")
            .appending(queryItems: [.init(name: "slow", value: UUID().uuidString)])
        let engine = AVPlayerPlaybackEngine()
        defer { engine.stop() }
        engine.load(url: url, title: "First", channel: "Test", qualityLabel: "Auto")
        try await waitFor("quality choices") { engine.snapshot.qualityOptions.count == 2 }
        let player = try XCTUnwrap((engine.makePlayerView() as? PlayerSurfaceView)?.playerLayer.player)
        let first = try XCTUnwrap(player.currentItem)
        try await fault(url, delay: 300)
        engine.selectQuality(label: "720p", shouldStartPaused: { false })
        try await Task.sleep(for: .milliseconds(60))
        engine.selectQuality(label: "1080p", shouldStartPaused: { false })
        engine.selectQuality(label: nil, shouldStartPaused: { false })
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(player.currentItem === first)
        XCTAssertNil(engine.snapshot.selectedQualityLabel)
        engine.selectQuality(label: "1080p", shouldStartPaused: { false })
        try await Task.sleep(for: .milliseconds(60))
        let next = base.appendingPathComponent("media/sample.mp4")
        engine.load(url: next, title: "Second", channel: "Test", qualityLabel: "File")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url, next)
        XCTAssertNil(engine.snapshot.selectedQualityLabel)
        XCTAssertTrue(engine.snapshot.qualityOptions.isEmpty)
    }

    func testRetainedQualityNeverOpensAutoAndCanPauseWhileSelecting() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/quality.m3u8")
            .appending(queryItems: [.init(name: "retry", value: UUID().uuidString)])
        let source = AVURLAsset(url: url)
        _ = try await source.load(.variants)
        try await fault(url, delay: 300)
        let engine = AVPlayerPlaybackEngine()
        defer { engine.stop() }
        let player = try XCTUnwrap((engine.makePlayerView() as? PlayerSurfaceView)?.playerLayer.player)
        let before = try await videoRequests(720)
        engine.nextQualityLabel = "1080p"
        engine.load(url: url, startPosition: 4, title: "Retry", channel: "Test", qualityLabel: "Auto", asset: source)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(player.currentItem, "Do not attach the unrestricted item even for a single frame")
        engine.pause()
        try await waitFor("fixed first item at the resume point") {
            (player.currentItem?.asset as? AVURLAsset)?.url.scheme == "yttv-variants" &&
                player.currentItem?.status == .readyToPlay && abs(player.currentTime().seconds - 4) < 0.25
        }
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(engine.snapshot.phase, .paused)
        let after = try await videoRequests(720)
        XCTAssertEqual(after, before)
        let asset = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let variants = try await asset.load(.variants)
        XCTAssertEqual(variants.map { $0.videoAttributes?.presentationSize.height }, [1080])
        XCTAssertEqual(engine.snapshot.qualityOptions.map(\.label), ["1080p", "720p"])
        engine.play()
        try await waitFor("1080p after resume") { engine.snapshot.videoHeight == 1080 && player.timeControlStatus == .playing }
        engine.selectQuality(label: nil, shouldStartPaused: { false })
        try await waitFor("restored Auto") { player.currentItem?.asset === source && player.timeControlStatus == .playing }
    }

    func testRetryStartsOnTheChosenLowerQualityWithoutFetchingTheHigherOne() async throws {
        try await checkFixedRetry(failFirstRefresh: false)
    }

    func testRetryAfterResolverTimeoutStillStartsOnTheChosenLowerQuality() async throws {
        try await checkFixedRetry(failFirstRefresh: true)
    }

    func testSingleHDRFileKeepsFixedQualityAcrossBackendChangesUntilAuto() async throws {
        try await requireFixture()
        // Generate the fixture's VP9 file, then restore normal resolution for other tests.
        for profile in ["hdr", "normal"] {
            var request = URLRequest(url: base.appendingPathComponent("debug/playback"))
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: ["profile": profile])
            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }
        let master = base.appendingPathComponent("media/hls/quality.m3u8")
        let source = ResolvedStream(
            videoID: video.id, title: video.title, durationSeconds: 20,
            primaryFormat: stream(master).primaryFormat,
            alternateFormats: [.init(id: "hlg", url: base.appendingPathComponent("media/hlg-tag.mp4"),
                                     mimeType: "video/mp4", height: 720, fps: 5, videoCodec: "vp9.2")],
            resolverEngine: "fixture"
        )
        let (app, engine, player) = try makeApp(RenewingResolver(source, nil))
        defer { app.exitPlayback() }
        let controls = YouTubePlayerSession(app: app, video: video)
        app.startPlayback(video: video, explicitStartPosition: 4)
        try await waitFor("SDR quality choices") { engine.snapshot.qualityOptions.count == 2 && player.currentTime().seconds >= 4 }
        controls.selectQuality(id: "720p")
        try await waitFor("fixed SDR 720p") {
            (player.currentItem?.asset as? AVURLAsset)?.url.scheme == "yttv-variants" &&
                player.timeControlStatus == .playing && engine.snapshot.videoHeight == 720
        }
        let before = try await videoRequests(1080)
        app.setHDRPreference(.on)
        let mpv = try XCTUnwrap(app.playbackEngine as? MPVPlaybackEngine)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        let surface = mpv.makePlayerView()
        surface.frame = window.bounds
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        try await waitFor("the only HDR file") { mpv.snapshot.videoHeight == 720 && mpv.snapshot.phase == .playing }
        XCTAssertEqual(app.qualityChoices.count, 1)
        XCTAssertEqual(controls.quality?.selectedID, "720p")
        XCTAssertTrue(controls.quality?.choices.contains { $0.id == "720p" } == true)
        app.setHDRPreference(.off)
        try await waitFor("return to SDR") { player.timeControlStatus == .playing && engine.snapshot.videoHeight > 0 }
        XCTAssertEqual(controls.quality?.selectedID, "720p")
        XCTAssertEqual(engine.snapshot.videoHeight, 720)
        let after = try await videoRequests(1080)
        XCTAssertEqual(after, before)
        app.setHDRPreference(.on)
        try await waitFor("HDR again") { mpv.snapshot.videoHeight == 720 && mpv.snapshot.phase == .playing }
        controls.selectQuality(id: nil)
        XCTAssertNil(app.chosenQualityLabel)
        app.setHDRPreference(.off)
        try await waitFor("Auto restored") { engine.snapshot.qualityOptions.count == 2 && player.timeControlStatus == .playing }
        XCTAssertNil(controls.quality?.selectedID)
        let asset = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let variants = try await asset.load(.variants)
        XCTAssertEqual(variants.count, 2)
    }

    func testFailedItemBeforeTrackDiscoveryKeepsAudioForNextFixedRetry() async throws {
        try await requireFixture()
        let original = base.appendingPathComponent("media/hls/quality.m3u8")
        let isolated = URLQueryItem(name: "isolated", value: "1")
        let renewed = original.appending(queryItems: [isolated])
        let rendition = base.appendingPathComponent("media/hls/quality_1080.m3u8").appending(queryItems: [isolated])
        let (app, engine, player) = try makeApp(RenewingResolver(stream(original), stream(renewed)))
        defer { app.exitPlayback() }
        app.startPlayback(video: video, explicitStartPosition: 5)
        try await waitFor("menu") { engine.snapshot.qualityOptions.count == 2 && player.currentTime().seconds >= 5 }
        engine.selectQuality(label: "1080p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("fixed 1080p with Spanish audio available") {
            (player.currentItem?.asset as? AVURLAsset)?.url.scheme == "yttv-variants" &&
                engine.snapshot.videoHeight == 1080 && engine.snapshot.audioTracks.contains { $0.languageCode == "es" }
        }
        let spanish = try XCTUnwrap(engine.snapshot.audioTracks.first { $0.languageCode == "es" })
        engine.selectAudioTrack(id: spanish.id)
        try await waitFor("Spanish selected") { app.playerSnapshot.selectedAudioTrackID == spanish.id }
        app.pausePlayback()
        let position = app.playerSnapshot.positionSeconds
        try await fault(rendition, status: 410)
        app.retryPlayback(explicitStartPosition: position)
        try await waitFor("the renewed video playlist also expired") {
            if case .failed = app.playerSnapshot.phase { return true }
            return false
        }
        try await fault(rendition)
        XCTAssertEqual(app.playerSnapshot.selectedQualityLabel, "1080p")
        app.retryPlayback(explicitStartPosition: app.playerSnapshot.positionSeconds)
        try await waitFor("fixed Retry with audio") {
            player.currentItem?.status == .readyToPlay && engine.snapshot.videoHeight == 1080 &&
                engine.snapshot.selectedAudioTrackID != nil
        }
        XCTAssertEqual(engine.snapshot.selectedQualityLabel, "1080p")
        XCTAssertEqual(engine.snapshot.phase, .paused)
        XCTAssertEqual(engine.snapshot.audioTracks.first { $0.id == engine.snapshot.selectedAudioTrackID }?.languageCode, "es")
    }

    func testEachTrackKeepsItsGainUntilTheVideoStartsAgain() async throws {
        try await requireFixture()
        let master = base.appendingPathComponent("media/hls/quality.m3u8")
        func measured(_ english: Double, _ spanish: Double) -> ResolvedStream {
            var stream = stream(master)
            // Without languages, only the playlist's own names can tell the tracks apart.
            stream.loudness = .init(video: -40, tracks: [
                .init(name: "English original", languageCode: nil, lufs: english), .init(name: "Spanish", languageCode: nil, lufs: spanish),
            ])
            return stream
        }
        let (app, engine, player) = try makeApp(RenewingResolver(measured(-17, -14), measured(-10, -10)))
        defer { app.exitPlayback() }
        func waitForEnglish(_ state: String) async throws {
            try await waitFor(state) {
                engine.snapshot.audioTracks.first { $0.id == engine.snapshot.selectedAudioTrackID }?.languageCode == "en"
                    && player.currentItem?.status == .readyToPlay
            }
        }
        app.startPlayback(video: video)
        try await waitForEnglish("English")
        XCTAssertEqual(player.volume, 0.708, accuracy: 0.001, "-17 LUFS needs -3 dB")
        engine.selectAudioTrack(id: try XCTUnwrap(engine.snapshot.audioTracks.first { $0.languageCode == "es" }).id)
        XCTAssertEqual(player.volume, 0.501, accuracy: 0.001, "-14 LUFS needs -6 dB")
        app.setLevelsVolume(false)
        XCTAssertEqual(player.volume, 1, "Off plays the original sound")
        app.setLevelsVolume(true)
        XCTAssertEqual(player.volume, 0.501, accuracy: 0.001)
        app.retryPlayback(explicitStartPosition: 2)
        try await waitForEnglish("English after Retry")
        XCTAssertEqual(player.volume, 0.708, accuracy: 0.001)
        app.startPlayback(video: video)
        try await waitForEnglish("the same video opened again")
        XCTAssertEqual(player.volume, 0.316, accuracy: 0.001, "-10 LUFS needs -10 dB")
    }

    func testChangedLadderPrefersExactChoiceThenSameResolutionThenNextLowerStep() {
        let labels = ["2160p", "1080p60", "1080p", "720p", "480p"]
        XCTAssertEqual(PlaybackQualityOption.retainedLabel("1080p", in: labels), "1080p")
        XCTAssertEqual(PlaybackQualityOption.retainedLabel("720p60", in: labels), "720p")
        XCTAssertEqual(PlaybackQualityOption.retainedLabel("1440p", in: labels), "1080p60")
        XCTAssertEqual(PlaybackQualityOption.retainedLabel("360p", in: labels), "480p")
        XCTAssertNil(PlaybackQualityOption.retainedLabel("720p", in: []))
    }

    func testNewMasterWithoutTheOldQualityPlaysItsAvailablePicture() async throws {
        try await requireFixture()
        let original = base.appendingPathComponent("media/hls/quality.m3u8")
        let renewed = base.appendingPathComponent("media/hls/master.m3u8")
        let resolver = RenewingResolver(stream(original), stream(renewed))
        let (app, engine, player) = try makeApp(resolver)
        defer { app.exitPlayback() }
        app.startPlayback(video: video, explicitStartPosition: 5)
        try await waitFor("two original qualities") { engine.snapshot.qualityOptions.count == 2 && player.currentTime().seconds >= 5 }
        engine.selectQuality(label: "1080p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("initial fixed 1080p") {
            (player.currentItem?.asset as? AVURLAsset)?.url.scheme == "yttv-variants" &&
                engine.snapshot.videoHeight == 1080 && player.timeControlStatus == .playing
        }
        let before = player.currentTime().seconds
        app.retryPlayback(explicitStartPosition: before)
        try await waitFor("available quality in new delivery") {
            if case .failed = engine.snapshot.phase { return true }
            return app.activeStream?.primaryFormat.url == renewed && player.timeControlStatus == .playing &&
                player.currentTime().seconds > before + 0.25
        }
        XCTAssertNil(app.playerError)
        XCTAssertEqual(engine.snapshot.phase, .playing)
        XCTAssertEqual(engine.snapshot.selectedQualityLabel, "720p")
        XCTAssertEqual(engine.snapshot.playingQualityLabel, "720p")
        XCTAssertEqual(engine.snapshot.videoHeight, 720)
        let renewals = await resolver.renewals
        XCTAssertEqual(renewals, 1, "A successfully read replacement master should not cause another resolution")
    }

    private func checkFixedRetry(failFirstRefresh: Bool) async throws {
        try await requireFixture()
        let original = base.appendingPathComponent("media/hls/quality.m3u8")
        let renewed = original.appending(queryItems: [.init(name: "retry", value: UUID().uuidString)])
        let resolver = RenewingResolver(stream(original), stream(renewed), failFirstRefresh: failFirstRefresh)
        let (app, engine, player) = try makeApp(resolver)
        defer { app.exitPlayback() }
        app.startPlayback(video: video, explicitStartPosition: 6)
        try await waitFor("initial menu") { engine.snapshot.qualityOptions.count == 2 && player.currentTime().seconds >= 6 }
        engine.selectQuality(label: "720p", shouldStartPaused: app.recheckPauseRequested)
        try await waitFor("initial fixed 720p") {
            (player.currentItem?.asset as? AVURLAsset)?.url.scheme == "yttv-variants" &&
                player.timeControlStatus == .playing && engine.snapshot.videoHeight == 720
        }
        app.pausePlayback()
        let position = app.playerSnapshot.positionSeconds
        try await waitFor("alternate language available") { engine.snapshot.audioTracks.contains { $0.languageCode == "es" } }
        let alternate = try XCTUnwrap(engine.snapshot.audioTracks.first { $0.languageCode == "es" })
        engine.selectAudioTrack(id: alternate.id)
        try await waitFor("selected language") { app.playerSnapshot.selectedAudioTrackID == alternate.id }
        let before = try await videoRequests(1080)
        if failFirstRefresh {
            app.retryPlayback(explicitStartPosition: position)
            try await waitFor("first resolver timed out") { app.playerError != nil && !app.isResolvingPlayback }
            XCTAssertEqual(app.playerSnapshot.selectedQualityLabel, "720p")
        }
        // The UI passes nil when the previous failure preceded player installation.
        app.retryPlayback(explicitStartPosition: failFirstRefresh ? nil : position)
        try await waitFor("paused 720p retry") {
            app.activeStream?.primaryFormat.url == renewed && engine.snapshot.videoHeight == 720 &&
                player.currentItem?.status == .readyToPlay && abs(player.currentTime().seconds - position) < 0.25
        }
        let after = try await videoRequests(1080)
        XCTAssertEqual(after, before)
        XCTAssertEqual(engine.snapshot.selectedQualityLabel, "720p")
        XCTAssertEqual(engine.snapshot.phase, .paused)
        XCTAssertEqual(player.rate, 0)
        try await waitFor("preserved language") {
            engine.snapshot.audioTracks.first { $0.id == engine.snapshot.selectedAudioTrackID }?.languageCode == "es"
        }
        let asset = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let variants = try await asset.load(.variants)
        XCTAssertEqual(variants.map { $0.videoAttributes?.presentationSize.height }, [720])
    }

    func testStartingAnotherVideoCancelsPendingRetainedQuality() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/quality.m3u8")
            .appending(queryItems: [.init(name: "retry", value: UUID().uuidString)])
        try await fault(url, delay: 250)
        let engine = AVPlayerPlaybackEngine()
        defer { engine.stop() }
        let player = try XCTUnwrap((engine.makePlayerView() as? PlayerSurfaceView)?.playerLayer.player)
        engine.nextQualityLabel = "1080p"
        engine.load(url: url, title: "Retry", channel: "Test", qualityLabel: "Auto")
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(player.currentItem)
        let file = base.appendingPathComponent("media/sample.mp4")
        engine.load(url: file, title: "Next", channel: "Test", qualityLabel: "720p")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url, file)
        XCTAssertNil(engine.snapshot.selectedQualityLabel)
        XCTAssertTrue(engine.snapshot.qualityOptions.isEmpty)
    }

    func testAutoAfterFailureDuringPendingSwitchReplacesTheFailedItem() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/quality.m3u8")
            .appending(queryItems: [.init(name: "slow", value: UUID().uuidString)])
        let engine = AVPlayerPlaybackEngine()
        defer { engine.stop() }
        engine.load(url: url, title: "Quality", channel: "Test", qualityLabel: "Auto")
        let player = try XCTUnwrap((engine.makePlayerView() as? PlayerSurfaceView)?.playerLayer.player)
        try await waitFor("Auto playing") {
            player.timeControlStatus == .playing && engine.snapshot.qualityOptions.count == 2
        }
        let first = try XCTUnwrap(player.currentItem)
        try await fault(url, delay: 350)
        engine.selectQuality(label: "1080p", shouldStartPaused: { false })
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: first)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(player.currentItem === first)
        engine.selectQuality(label: nil, shouldStartPaused: { false })
        try await waitFor("Auto recovered") {
            player.currentItem !== first && player.timeControlStatus == .playing
        }
        let current = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let variants = try await current.load(.variants)
        XCTAssertEqual(variants.count, 2)
        XCTAssertNil(engine.snapshot.selectedQualityLabel)
    }

    func testLatePauseVetoAndFailureNotificationPreserveFixedQuality() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/quality.m3u8")
            .appending(queryItems: [.init(name: "slow", value: UUID().uuidString)])
        let engine = AVPlayerPlaybackEngine()
        defer { engine.stop() }
        engine.load(url: url, title: "Quality", channel: "Test", qualityLabel: "Auto")
        let player = try XCTUnwrap((engine.makePlayerView() as? PlayerSurfaceView)?.playerLayer.player)
        try await waitFor("Auto playing") {
            player.timeControlStatus == .playing && engine.snapshot.qualityOptions.count == 2
        }
        let first = try XCTUnwrap(player.currentItem)
        try await fault(url, delay: 200)
        var disconnected = false
        engine.recheckQualityPause = { disconnected }
        engine.selectQuality(label: "1080p", shouldStartPaused: { disconnected })
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(player.currentItem === first)
        disconnected = true
        try await waitFor("route loss paused the new picture") {
            player.currentItem !== first && player.currentItem?.status == .readyToPlay && engine.snapshot.phase == .paused
        }
        let fixed = try XCTUnwrap(player.currentItem)
        XCTAssertEqual(player.rate, 0)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: fixed)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: fixed)
        try await waitFor("fixed item recovered") {
            player.currentItem !== fixed && player.currentItem?.status == .readyToPlay
        }
        XCTAssertEqual(engine.snapshot.phase, .paused)
        XCTAssertEqual(player.rate, 0)
        let current = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let variants = try await current.load(.variants)
        XCTAssertEqual(variants.map { $0.videoAttributes?.presentationSize.height }, [1080])
        disconnected = false
        engine.play()
        try await waitFor("resumed fixed quality") {
            player.timeControlStatus == .playing && engine.snapshot.videoHeight == 1080
        }
    }

    func testFailedVariantInspectionCannotRejectAPlayableSDRStream() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/quality.m3u8").appending(queryItems: [.init(name: "probe", value: UUID().uuidString)])
        let failed = AVURLAsset(url: url)
        try await fault(url, status: 404)
        let first = try? await failed.load(.variants)
        try await fault(url)
        XCTAssertNil(first)
        var source = stream(url)
        source.playbackAsset = failed
        let recovered = try await source.playbackOptions().stream(allowHDR: false)
        let asset = try XCTUnwrap(recovered.playbackAsset)
        let variants = try await asset.load(.variants)
        XCTAssertEqual(variants.count, 2)
    }

    func testAQuietVideoIsSplitForMPVAndAnyOtherKeepsItsPlaylist() async throws {
        try await requireFixture()
        let master = base.appendingPathComponent("media/hls/quality.m3u8")
        func options(_ lufs: Double?, mixed: Bool = false, raises: Bool = true, voices: Bool = false) async -> ResolvedStream.PlaybackOptions {
            var source = stream(mixed ? master.appending(queryItems: [.init(name: "mixed", value: "1")]) : master)
            source.loudness = .init(video: lufs, tracks: [])
            return await source.playbackOptions(raisesVolume: raises, levelsVoices: voices)
        }
        for lufs in [-30, nil] as [Double?] {
            let quiet = try await options(lufs).stream(allowHDR: true)
            XCTAssertTrue(quiet.needsAlternateBackend)
            XCTAssertEqual(quiet.primaryFormat.height, 1080)
            XCTAssertEqual(quiet.primaryFormat.url.lastPathComponent, "quality_1080.m3u8")
            XCTAssertEqual(quiet.alternateFormats.map(\.height), [720])
            XCTAssertEqual(quiet.separateAudio.map(\.label), ["English original", "Spanish"])
        }
        let loud = try await options(-14).stream(allowHDR: true)
        XCTAssertTrue(loud.primaryFormat.isHLS)
        let unraised = try await options(-30, raises: false).stream(allowHDR: true)
        XCTAssertTrue(unraised.primaryFormat.isHLS)
        let voices = try await options(-14, raises: false, voices: true).stream(allowHDR: true)
        XCTAssertTrue(voices.needsAlternateBackend)
        let mixed = await options(-30, mixed: true)
        XCTAssertTrue(try mixed.stream(allowHDR: true).primaryFormat.isHLS)
        XCTAssertTrue(try mixed.stream(allowHDR: false).needsAlternateBackend)
    }

    func testAPlaylistInPiecesBecomesAnEditListAndByteRangesStayHLS() throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:80/v/media.m3u8?itag=299"))
        let pieces = """
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXT-X-MAP:URI="head.mp4?n=1,2"
        #EXTINF:5.005,
        1.mp4
        #EXTINF:2.5,last
        /w/2.mp4
        #EXT-X-ENDLIST
        """
        let address = MPVPlaylist.address(url, of: pieces)
        XCTAssertNotEqual(address, url)
        XCTAssertEqual(MPVPlaylist.source(address), url)
        XCTAssertEqual(MPVPlaylist.editList(pieces, at: url), """
        # mpv EDL v0
        !mp4_dash,init=%36%http://127.0.0.1:80/v/head.mp4?n=1,2
        %31%playlist://127.0.0.1:80/v/1.mp4,length=5.005
        %31%playlist://127.0.0.1:80/w/2.mp4,length=2.5

        """)
        let ranges = "#EXTM3U\n#EXT-X-MAP:URI=\"all.mp4\",BYTERANGE=\"700@0\"\n#EXTINF:5,\n#EXT-X-BYTERANGE:9000@700\nall.mp4\n"
        XCTAssertEqual(MPVPlaylist.address(url, of: ranges), url)
    }

    func testMixedMasterRetainsBothSDRChoicesAndAllowsManualSwitching() async throws {
        try await requireFixture()
        let url = base.appendingPathComponent("media/hls/quality.m3u8").appending(queryItems: [.init(name: "mixed", value: "1")])
        let options = await stream(url).playbackOptions()
        XCTAssertTrue(options.offersHDR)
        let original = try XCTUnwrap(options.unrestricted.playbackAsset)
        let all = try await original.load(.variants)
        XCTAssertTrue(all.contains { $0.videoAttributes?.videoRange == .pq })
        let sdr = try options.stream(allowHDR: false)
        defer { withExtendedLifetime(sdr) {} }
        let asset = try XCTUnwrap(sdr.playbackAsset)
        let variants = try await asset.load(.variants)
        XCTAssertEqual(variants.count, 2)
        XCTAssertTrue(variants.allSatisfy { $0.videoAttributes?.videoRange == .sdr })
        let engine = AVPlayerPlaybackEngine()
        defer { engine.stop() }
        engine.load(url: url, title: "Mixed", channel: "Test", qualityLabel: "Auto", asset: asset)
        try await waitFor("both SDR options") { engine.snapshot.qualityOptions.count == 2 }
        engine.selectQuality(label: "1080p", shouldStartPaused: { false })
        let player = try XCTUnwrap((engine.makePlayerView() as? PlayerSurfaceView)?.playerLayer.player)
        try await waitFor("fixed SDR playback") {
            player.currentItem?.asset !== asset && player.timeControlStatus == .playing && engine.snapshot.videoHeight == 1080
        }
        let fixed = try XCTUnwrap(player.currentItem?.asset as? AVURLAsset)
        let active = try await fixed.load(.variants)
        XCTAssertEqual(active.count, 1)
        XCTAssertEqual(active.first?.videoAttributes?.videoRange, .sdr)
    }

    func testFixedQualityDecodesRequestedSizeAndAutoRestoresBothVariants() async throws {
        try await requireFixture()

        let engine = AVPlayerPlaybackEngine()
        let surface = try XCTUnwrap(engine.makePlayerView() as? PlayerSurfaceView)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        surface.frame = window.bounds
        window.addSubview(surface)
        defer { engine.stop(); surface.removeFromSuperview() }
        let player = try XCTUnwrap(surface.playerLayer.player)
        engine.load(url: base.appendingPathComponent("media/hls/quality.m3u8"), startPosition: 6.5,
                    title: "Quality", channel: "Test", qualityLabel: "Auto")
        try await waitFor("Auto playback and audio options") {
            surface.playerLayer.isReadyForDisplay && player.currentTime().seconds >= 6.5 &&
            player.timeControlStatus == .playing && engine.snapshot.qualityOptions.count == 2 &&
            engine.snapshot.audioTracks.count == 2 && engine.snapshot.selectedAudioTrackID != nil
        }
        XCTAssertNil(engine.snapshot.selectedQualityLabel)
        let alternate = try XCTUnwrap(engine.snapshot.audioTracks.first { $0.id != engine.snapshot.selectedAudioTrackID })
        let language = try XCTUnwrap(alternate.languageCode)
        engine.selectAudioTrack(id: alternate.id)
        try await waitFor("alternate audio") { engine.snapshot.selectedAudioTrackID == alternate.id }

        for height in [720, 1080, 720, nil] {
            engine.pause()
            let before = player.currentTime().seconds
            let previous = try XCTUnwrap(player.currentItem)
            let label = height.map { "\($0)p" }
            engine.selectQuality(label: label, shouldStartPaused: { false })
            try await waitFor("replacement at \(label ?? "Auto")") {
                player.currentItem !== previous && player.currentItem?.status == .readyToPlay &&
                abs(player.currentTime().seconds - before) < 0.2
            }
            let item = try XCTUnwrap(player.currentItem)
            let asset = try XCTUnwrap(item.asset as? AVURLAsset)
            let variants = try await asset.load(.variants)
            // A resolution ceiling can happen to decode the right picture on a fast connection.
            let expected: Set<Int> = height.map { [$0] } ?? [720, 1080]
            let heights = Set(variants.compactMap { $0.videoAttributes.map { Int($0.presentationSize.height) } })
            XCTAssertEqual(heights, expected)
            if height == nil {
                XCTAssertEqual(item.preferredMaximumResolution, .zero)
                XCTAssertEqual(item.preferredPeakBitRate, 0)
            }
            let audible = try await asset.loadMediaSelectionGroup(for: .audible)
            let group = try XCTUnwrap(audible)
            try await waitFor("selected audio after \(label ?? "Auto")") {
                item.currentMediaSelection.selectedMediaOption(in: group)?.extendedLanguageTag == language
            }
            XCTAssertEqual(player.rate, 0)
            XCTAssertEqual(engine.snapshot.phase, .paused)
            XCTAssertEqual(player.currentTime().seconds, before, accuracy: 0.2)
            XCTAssertEqual(engine.snapshot.positionSeconds, before, accuracy: 0.35)

            // Inspect a fresh frame at its native dimensions after the paused seek has landed.
            let output = AVPlayerItemVideoOutput()
            item.add(output)
            defer { item.remove(output) }
            engine.play()
            try await waitFor("decoded frame after \(label ?? "Auto")") {
                let time = item.currentTime()
                guard time.seconds > before + 0.25, output.hasNewPixelBuffer(forItemTime: time),
                      let frame = output.pixelBufferAndDisplayTime(forItemTime: time).pixelBuffer else { return false }
                XCTAssertTrue(expected.contains(frame.size.height), "Unexpected decoded size \(frame.size) for \(label ?? "Auto")")
                XCTAssertEqual(frame.size.width, frame.size.height * 16 / 9)
                XCTAssertEqual(engine.snapshot.playingQualityLabel, "\(frame.size.height)p")
                XCTAssertEqual(engine.snapshot.videoHeight, frame.size.height)
                XCTAssertEqual(engine.snapshot.videoWidth, frame.size.width)
                return true
            }
            XCTAssertEqual(engine.snapshot.phase, .playing)
            XCTAssertEqual(engine.snapshot.qualityOptions.map(\.label), ["1080p", "720p"])
            XCTAssertEqual(engine.snapshot.selectedQualityLabel, label)
            XCTAssertEqual(item.currentMediaSelection.selectedMediaOption(in: group)?.extendedLanguageTag, language)
            let selected = engine.snapshot.audioTracks.first { $0.id == engine.snapshot.selectedAudioTrackID }
            XCTAssertEqual(selected?.languageCode, language)
        }
    }
}

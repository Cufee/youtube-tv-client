import CoreMedia
import CoreText
import Foundation
import XCTest
import YouTubeTVKit
@testable import YouTubeTV

final class PlayerUXTests: XCTestCase {

    private func video(_ id: String) -> YouTubeVideo {
        YouTubeVideo(
            id: id,
            title: "Video \(id)",
            channelID: "UC\(id)",
            channelTitle: "Channel \(id)",
            descriptionText: "",
            thumbnailURL: nil,
            bannerURL: nil,
            durationSeconds: 120,
            publishedYear: nil,
            publishedLabel: "",
            viewCountLabel: ""
        )
    }

    @MainActor func testChannelButtonFollowsTheCurrentVideoAndItsArtwork() async throws {
        let name = "PlayerUXTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppState(defaults: defaults)
        var first = video("a")
        first.channelAvatarURL = "https://yt3.ggpht.com/avatar=s88-c"
        app.activeVideo = first
        var opened: YouTubeChannel?
        let session = YouTubePlayerSession(app: app, video: first) { opened = $0 }
        let button = try XCTUnwrap(session.leadingAction)
        XCTAssertEqual(button.artwork?.url, "https://yt3.ggpht.com/avatar=s120-c")

        app.activeVideo = video("b")
        let next = try XCTUnwrap(session.leadingAction)
        XCTAssertNil(next.artwork)
        XCTAssertEqual(next.symbol, "person.crop.circle")
        next.action()
        XCTAssertEqual(opened?.id, "UCb")

        app.subscribedChannels = [YouTubeChannel(id: "UCb", title: "Channel b", avatarURL: "https://example.org/b.png")]
        await session.loadChannelIcon()
        XCTAssertEqual(session.leadingAction?.artwork?.url, "https://example.org/b.png")

        app.activeVideo = video("c")
        app.activeVideo?.channelID = ""
        XCTAssertNil(session.leadingAction)
    }

    // MARK: Up Next eligibility

    @MainActor func testChannelDownNamesPreviousOnlyWhileItWouldPlay() {
        let name = "PlayerUXTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppState(defaults: defaults)
        let queue = [video("a"), video("b")]
        app.activeQueue = queue
        app.activeVideo = queue[0]
        let session = YouTubePlayerSession(app: app, video: queue[0])
        XCTAssertNil(session.previousShortLabel)
        app.activeVideo = queue[1]
        app.playerSnapshot.positionSeconds = 5
        XCTAssertEqual(session.previousShortLabel, "Video a")
        app.playerSnapshot.positionSeconds = 5.01
        XCTAssertNil(session.previousShortLabel)
    }

    @MainActor func testRewindCancelsAutoCloseButWaitsForLandingBeforeResumingAutoplay() {
        let name = "PlayerUXTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppState(defaults: defaults)
        let queue = [video("a"), video("b")]
        app.activeQueue = queue
        app.activeVideo = queue[0]
        let session = YouTubePlayerSession(app: app, video: queue[0])
        app.playerSnapshot.phase = .ended(.verifiedAudioVideoEnd)
        app.playerSnapshot.isSeeking = true
        XCTAssertFalse(session.eofReached)
        app.setAutoplayQueue(true)
        XCTAssertTrue(session.eofReached)
        XCTAssertNil(session.nextVideo)
        app.activeVideo = queue[1]
        XCTAssertFalse(session.eofReached)
    }

    @MainActor func testFailedAutoplayDoesNotInheritPreviousEnd() {
        let name = "PlayerUXTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppState(defaults: defaults)
        app.setAutoplayQueue(true)
        let queue = [video("a"), video("b"), video("c")]
        app.activeQueue = queue
        app.activeVideo = queue[0]
        app.playerSnapshot.phase = .ended(.verifiedAudioVideoEnd)
        let session = YouTubePlayerSession(app: app, video: queue[0])
        XCTAssertEqual(session.nextVideo?.id, "b")

        // B failed before loading, so the engine is still reporting the end of A.
        app.activeVideo = queue[1]
        app.playerError = "HTTP 503"
        XCTAssertFalse(session.eofReached)
        XCTAssertNil(session.nextVideo)
    }

    func testUpNextOnlyAfterVerifiedEndWithANextVideo() {
        let queue = [video("a"), video("b"), video("c")]
        func next(_ phase: PlaybackPhase, current: String? = "b", seeking: Bool = false) -> String? {
            PlayerUXLogic.upNextVideo(phase: phase, currentVideoID: current, queue: queue, isSeekingOrRecovering: seeking)?.id
        }

        // Next is the entry after the *current* video, not the queue head.
        XCTAssertEqual(next(.ended(.verifiedAudioVideoEnd)), "c")
        XCTAssertEqual(next(.ended(.verifiedAudioVideoEnd), current: "a"), "b")

        XCTAssertNil(next(.ended(.userStopped)))
        XCTAssertNil(next(.failed("decode error")))
        XCTAssertNil(next(.ended(.networkInterruption)), "Stall recovery must never auto-advance")
        XCTAssertNil(next(.ended(.seekedPastEnd)), "Seeking past the end must never auto-advance")
        XCTAssertNil(next(.playing))
        XCTAssertNil(next(.paused))
        XCTAssertNil(next(.buffering))

        XCTAssertNil(next(.ended(.verifiedAudioVideoEnd), seeking: true), "A pending seek blocks Up Next")
        XCTAssertNil(next(.ended(.verifiedAudioVideoEnd), current: "c"), "Last queue item has no Up Next")
        XCTAssertNil(next(.ended(.verifiedAudioVideoEnd), current: "zzz"), "Current video outside the queue")
        XCTAssertNil(next(.ended(.verifiedAudioVideoEnd), current: nil))

        // With nothing to follow, the player closes when the video is over: at its end, or when
        // a seek has landed there. A stall or a seek still running must never put the viewer out
        // of the video.
        func closes(_ phase: PlaybackPhase, seeking: Bool = false) -> Bool {
            PlayerUXLogic.isOver(phase: phase, isSeekingOrRecovering: seeking)
        }
        XCTAssertTrue(closes(.ended(.verifiedAudioVideoEnd)))
        XCTAssertTrue(closes(.ended(.seekedPastEnd)))
        XCTAssertFalse(closes(.ended(.networkInterruption)))
        XCTAssertFalse(closes(.ended(.userStopped)))
        XCTAssertFalse(closes(.ended(.seekedPastEnd), seeking: true))
        XCTAssertFalse(closes(.ended(.verifiedAudioVideoEnd), seeking: true))
    }

    // MARK: Quality

    private func variant(_ width: Int, _ height: Int, _ fps: Double?, _ peak: Double, namesCodec: Bool = true) -> PlaybackVariant {
        PlaybackVariant(width: width, height: height, frameRate: fps, peakBitRate: peak, namesCodec: namesCodec)
    }

    func testQualityLabelsFollowYouTubeNaming() {
        XCTAssertEqual(variant(1280, 720, 59.94, 1).qualityLabel, "720p60")
        XCTAssertEqual(variant(1920, 1080, 50, 1).qualityLabel, "1080p50")
        XCTAssertEqual(variant(1920, 1080, 30, 1).qualityLabel, "1080p", "30 fps and below carry no rate")
        XCTAssertEqual(variant(1920, 800, 24, 1).qualityLabel, "1080p", "Wide films are named by their width")
        XCTAssertEqual(variant(1080, 1920, 30, 1).qualityLabel, "1080p", "Vertical videos are named by their short side")
        XCTAssertEqual(variant(320, 240, 15, 1).qualityLabel, "240p")
        XCTAssertEqual(variant(192, 144, nil, 1).qualityLabel, "144p")
        XCTAssertEqual(variant(3840, 2160, 60, 1).qualityLabel, "2160p60")
        XCTAssertNil(variant(0, 0, nil, 1).qualityLabel, "Audio only")
    }

    func testQualityOptionsMergeEncodingsOfOneQuality() {
        // An H.264 ladder plus a VP9 1080p60 and
        // an audio-only entry: two 240p encodings and two 1080p60 ones each become one option.
        let options = PlaybackQualityOption.options(from: [
            variant(426, 240, 30, 310_508), variant(426, 240, 30, 395_075),
            variant(640, 360, 30, 818_057), variant(854, 480, 30, 1_323_351),
            variant(256, 144, 30, 169_864), variant(1280, 720, 60, 3_801_024),
            variant(1920, 1080, 60, 7_206_106), variant(1920, 1080, 60, 5_511_180),
            variant(0, 0, nil, 128_000),
        ], hardwareDecodesVP9: false)
        XCTAssertEqual(options.map(\.label), ["1080p60", "720p60", "480p", "360p", "240p", "144p"])
        XCTAssertEqual(options[0].maxPeakBitRate, 7_206_106, "The limit admits every encoding of the choice")
        XCTAssertEqual(options[0].maxResolution, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(options[4].maxPeakBitRate, 395_075)

        // One size at two frame rates stays two choices, the smoother first.
        let rates = PlaybackQualityOption.options(from: [variant(1920, 1080, 30, 4_000_000), variant(1920, 1080, 60, 6_000_000)], hardwareDecodesVP9: false)
        XCTAssertEqual(rates.map(\.label), ["1080p60", "1080p"])
    }

    func testFourKIsListedOnlyWhereTheHardwareDecodesVP9() {
        // A playlist as the simulator's AVFoundation reports it: codecs named for
        // the H.264 ladder, none for the VP9 ladder, whose 1440p60 and 2160p60 are VP9 only.
        let h264 = [
            variant(256, 144, 30, 169_864), variant(426, 240, 30, 310_508), variant(640, 360, 30, 818_057),
            variant(854, 480, 30, 1_323_351), variant(1280, 720, 60, 3_801_024), variant(1920, 1080, 60, 7_206_106),
        ]
        let vp9 = [
            variant(854, 480, 30, 1_057_842, namesCodec: false), variant(1920, 1080, 60, 5_511_180, namesCodec: false),
            variant(2560, 1440, 60, 13_985_942, namesCodec: false), variant(3840, 2160, 60, 27_993_679, namesCodec: false),
        ]

        let withoutVP9 = PlaybackQualityOption.options(from: h264 + vp9, hardwareDecodesVP9: false)
        XCTAssertEqual(withoutVP9.map(\.label), ["1080p60", "720p60", "480p", "360p", "240p", "144p"])
        XCTAssertEqual(withoutVP9[0].maxPeakBitRate, 7_206_106, "Only the H.264 1080p60 sets the limit")

        let withVP9 = PlaybackQualityOption.options(from: h264 + vp9, hardwareDecodesVP9: true)
        XCTAssertEqual(withVP9.map(\.label), ["2160p60", "1440p60", "1080p60", "720p60", "480p", "360p", "240p", "144p"])
        XCTAssertEqual(withVP9[0].maxResolution, CGSize(width: 3840, height: 2160))
        XCTAssertEqual(withVP9[0].maxPeakBitRate, 27_993_679)
        XCTAssertEqual(withVP9[2].maxPeakBitRate, 7_206_106, "VP9 and H.264 1080p60 stay one entry")
    }

    /// A 4K60 HDR video may have several codecs per quality. Show each quality only once.
    func testFileByFileQualityMenuHasOneEntryPerQuality() {
        func file(_ id: String, _ w: Int, _ h: Int, _ fps: Double, _ codec: String, _ bitrate: Int, hls: Bool = false) -> PlaybackFormat {
            PlaybackFormat(id: id, url: URL(string: "https://example.com/\(id)")!, mimeType: "video/webm",
                           width: w, height: h, fps: fps, bitrate: bitrate, videoCodec: codec, isHLS: hls)
        }
        let formats = [
            file("hls", 1920, 1080, 60, "avc1", 5_000_000, hls: true),
            file("18", 640, 360, 30, "avc1.42001E", 500_000),
            file("315", 3840, 2160, 60, "vp09.00.51.08", 26_000_000),
            file("337", 3840, 2160, 60, "vp09.02.51.10", 30_000_000),
            file("401", 3840, 2160, 60, "av01.0.13M.08", 20_000_000),
            file("303", 1920, 1080, 60, "vp09.00.41.08", 4_000_000),
            file("303b", 1920, 1080, 60, "vp09.00.41.08", 4_500_000),
            file("wide", 1920, 800, 30, "vp09.00.40.08", 2_000_000),
            file("242", 426, 240, 30, "vp09.00.21.08", 300_000),
        ]

        let hdr = PlaybackFormat.menuChoices(formats, alternateBackend: true, hdrCapable: true)
        XCTAssertEqual(hdr.compactMap(\.menuLabel), ["2160p60 HDR", "1080p60", "1080p", "240p"],
                       "HDR replaces its SDR twin; AV1, HLS and the muxed file are left out; 1920×800 is 1080p")
        XCTAssertEqual(hdr[1].id, "303b", "The higher bit rate of two files of one quality")
        XCTAssertFalse(hdr[3].isHDR, "Level 2.1 VP9 profile 0 is not HDR")

        let sdr = PlaybackFormat.menuChoices(formats, alternateBackend: true, hdrCapable: false)
        XCTAssertEqual(sdr.first?.id, "315", "Without HDR, the VP9 profile 0 file")

        let native = PlaybackFormat.menuChoices(formats, alternateBackend: false, hdrCapable: true)
        XCTAssertEqual(native.compactMap(\.menuLabel), ["360p"], "The native player gets the file with both picture and sound")
    }

    @MainActor func testHDRFollowsIdleOutputUnlessExplicitlyOverridden() {
        let name = "PlayerUXTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let sdr = DisplayOutput(headroom: 1, matchingEnabled: true, switching: false)
        let hdr = DisplayOutput(headroom: 2, matchingEnabled: false, switching: false)
        let app = AppState(defaults: defaults, playbackEngine: HandoffPlayer())
        XCTAssertEqual(app.hdrPreference, .automatic)
        XCTAssertTrue(app.hdrPreference.allowsHDR(output: hdr))
        XCTAssertFalse(app.hdrPreference.allowsHDR(output: sdr))
        XCTAssertFalse(app.hdrPreference.allowsHDR(output: DisplayOutput()))
        XCTAssertFalse(app.hdrPreference.allowsHDR(output: DisplayOutput(headroom: 2, switching: true)))
        for value in [true, false] {
            defaults.set(value, forKey: "allow_hdr")
            let restored = AppState(defaults: defaults, playbackEngine: HandoffPlayer())
            XCTAssertEqual(restored.hdrPreference.allowsHDR(output: value ? sdr : hdr), value)
            restored.setHDRPreference(.automatic)
            XCTAssertNil(defaults.object(forKey: "allow_hdr"))
        }
    }

    @MainActor func testSharedQualityColumnRoutesAutoToTheCurrentBackend() async throws {
        let name = "PlayerUXTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let player = HandoffPlayer()
        let app = AppState(defaults: defaults, playbackEngine: player)
        let item = video("a")
        app.activeVideo = item
        let session = YouTubePlayerSession(app: app, video: item)
        app.playerSnapshot.qualityOptions = PlaybackQualityOption.options(from: [
            variant(1920, 1080, 60, 7e6), variant(854, 480, 30, 1e6)
        ], hardwareDecodesVP9: false)
        app.playerSnapshot.selectedQualityLabel = "480p"
        XCTAssertEqual(session.quality?.choices.map(\.id), ["1080p60", "480p"])
        XCTAssertEqual(session.quality?.selectedID, "480p")
        session.selectQuality(id: nil)
        XCTAssertEqual(player.selectedQualities, [nil])

        func file(_ height: Int) -> PlaybackFormat {
            PlaybackFormat(id: "\(height)", url: URL(string: "https://example.com/\(height)")!,
                           mimeType: "video/mp4", height: height, videoCodec: "avc1")
        }
        app.playerSnapshot = PlaybackSnapshot()
        app.playerSnapshot.positionSeconds = 42
        let hdr = PlaybackFormat(id: "337", url: URL(string: "https://example.com/hdr")!,
                                 mimeType: "video/webm", height: 2160, videoCodec: "vp9.2")
        let stream = ResolvedStream(videoID: item.id, title: item.title, durationSeconds: 120,
                                    primaryFormat: hdr, alternateFormats: [file(720), file(360)], resolverEngine: "test")
        app.setHDRPreference(.off)
        app.activeStream = try await stream.playbackOptions().stream(allowHDR: app.allowHDR)
        XCTAssertEqual(app.activeStream?.primaryFormat.id, "720")
        XCTAssertEqual(session.quality?.choices.map(\.id), ["720p", "360p"])
        session.selectQuality(id: "360p")
        XCTAssertEqual(session.quality?.selectedID, "360p")
        session.selectQuality(id: nil)
        XCTAssertNil(session.quality?.selectedID)
        XCTAssertEqual(player.starts, [42, 42])
        XCTAssertEqual(player.loadedURLs.map(\.lastPathComponent), ["360", "720"])
        XCTAssertEqual(player.selectedQualities, [nil])
    }

    func testQualityStatusSeparatesTheChoiceFromThePicture() {
        var snapshot = PlaybackSnapshot()
        snapshot.activeQualityLabel = "360p"
        XCTAssertEqual(PlayerUXLogic.qualityStatus(snapshot), "360p", "A single file shows its own label")

        snapshot.qualityOptions = PlaybackQualityOption.options(from: [variant(1920, 1080, 60, 7e6), variant(854, 480, 30, 1e6)], hardwareDecodesVP9: false)
        XCTAssertEqual(PlayerUXLogic.qualityStatus(snapshot), "Auto")
        snapshot.playingQualityLabel = "1080p60"
        XCTAssertEqual(PlayerUXLogic.qualityStatus(snapshot), "Auto (1080p60)")
        snapshot.selectedQualityLabel = "480p"
        snapshot.playingQualityLabel = "480p"
        XCTAssertEqual(PlayerUXLogic.qualityStatus(snapshot), "480p")
        snapshot.selectedQualityLabel = "1080p60"
        XCTAssertEqual(PlayerUXLogic.qualityStatus(snapshot), "1080p60 (playing 480p)")
    }

    func testPlaybackRatesReadAsTheyPlay() {
        // Two significant digits once showed 1.25x as "1.2x".
        XCTAssertEqual([0.75, 1, 1.25, 1.5, 2].map { PlayerUXLogic.rateLabel($0) }, ["0.75x", "1x", "1.25x", "1.5x", "2x"])
    }

    // MARK: Chapters

    func testCurrentChapterLookupHandlesBoundariesAndUnsortedInput() {
        let intro = VideoChapter(title: "Intro", startSeconds: 5, endSeconds: 60)
        let middle = VideoChapter(title: "Middle", startSeconds: 60, endSeconds: 300)
        let outro = VideoChapter(title: "Outro", startSeconds: 300, endSeconds: 600)
        let chapters = [middle, outro, intro]

        XCTAssertNil(PlayerUXLogic.currentChapter(at: 0, in: chapters), "Before the first chapter start")
        XCTAssertEqual(PlayerUXLogic.currentChapter(at: 5, in: chapters), intro)
        XCTAssertEqual(PlayerUXLogic.currentChapter(at: 59.9, in: chapters), intro)
        XCTAssertEqual(PlayerUXLogic.currentChapter(at: 60, in: chapters), middle)
        XCTAssertEqual(PlayerUXLogic.currentChapter(at: 299.99, in: chapters), middle)
        XCTAssertEqual(PlayerUXLogic.currentChapter(at: 900, in: chapters), outro)
        XCTAssertNil(PlayerUXLogic.currentChapter(at: 100, in: []))
    }

    // MARK: Seeking

    private func storyboard(_ spec: String, duration: Int) async throws -> VideoStoryboard? {
        let player: [String: Any] = [
            "playabilityStatus": ["status": "OK"],
            "videoDetails": ["videoId": "fixture_001", "title": "Preview", "lengthSeconds": String(duration)],
            "storyboards": ["playerStoryboardSpecRenderer": ["spec": spec]],
        ]
        let client = FixtureYouTubeTVClient(baseURL: URL(string: "https://stub.invalid")!)
        let metadata = try await client.parseVideo(json: JSONSerialization.data(withJSONObject: player), parts: [.storyboard])
        return metadata.storyboard.flatMap(VideoStoryboard.init)
    }

    func testStoryboardPicksTheWidestLevelAndFindsEachFramesCell() async throws {
        // YouTube's shape: base URL, then levels of width#height#count#columns#rows#intervalMs#name#signature.
        let spec = "https://i.ytimg.com/sb/abc/storyboard3_L$L/$N.jpg?sqp=xyz"
            + "|48#27#100#10#10#0#default#rs$A"
            + "|80#45#1603#10#10#10000#M$M#rs$B"
            + "|160#90#1603#5#5#10000#M$M#rs$C"
        let parsed = try await storyboard(spec, duration: 16012)
        let board = try XCTUnwrap(parsed)

        // 0:00 is the first cell of the first sheet of level 2.
        let first = try XCTUnwrap(board.frame(at: 0))
        XCTAssertEqual(first.sheetURL.absoluteString, "https://i.ytimg.com/sb/abc/storyboard3_L2/M0.jpg?sqp=xyz&sigh=rs%24C")
        XCTAssertEqual([first.x, first.y, first.width, first.height], [0, 0, 160, 90])

        // 16:39 is frame 99 (one every 10 s): sheet 3 (frames 75–99), its last cell.
        let late = try XCTUnwrap(board.frame(at: 999.9))
        XCTAssertEqual(late.sheetURL.absoluteString, "https://i.ytimg.com/sb/abc/storyboard3_L2/M3.jpg?sqp=xyz&sigh=rs%24C")
        XCTAssertEqual([late.x, late.y], [640, 360])
        // 12:40 is frame 76: sheet 3, second cell of its first row.
        let mid = try XCTUnwrap(board.frame(at: 760))
        XCTAssertEqual([mid.x, mid.y], [160, 0])

        // Past the end clamps to the last frame (1602): sheet 64, cell 2.
        let end = try XCTUnwrap(board.frame(at: 99_999))
        XCTAssertTrue(end.sheetURL.absoluteString.contains("/M64.jpg"))
        XCTAssertEqual([end.x, end.y], [320, 0])
        XCTAssertNil(board.frame(at: .infinity))
    }

    func testSeekUsesTheTimedLevelWhenTheWiderSheetHasNoTiming() async throws {
        let spec = "https://i.ytimg.com/sb/$L/$N.jpg"
            + "|80#45#25#5#5#2000#M$M#narrow"
            + "|160#90#100#10#10#0#default#wide"
        let board = try await storyboard(spec, duration: 0)
        let frame = try XCTUnwrap(board?.frame(at: 17))
        XCTAssertEqual(frame.sheetURL.path, "/sb/0/M0.jpg")
        XCTAssertEqual([frame.x, frame.y, frame.width, frame.height], [240, 45, 80, 45])
    }

    func testSeekDoesNotInventTimingWhenCoreReturnsNoInterval() throws {
        let json = """
        {"level":0,"count":25,"width":80,"height":45,"columns":5,"rows":5,
         "durationSeconds":50,"intervalSeconds":0,"sheets":["https://i.ytimg.com/sb/0/M0.jpg"]}
        """
        let board = try JSONDecoder().decode(YouTubeTVStoryboard.self, from: Data(json.utf8))
        XCTAssertNil(VideoStoryboard(board))
    }

    func testStoryboardWithoutIntervalSpreadsFramesOverTheVideoAndRejectsBadSpecs() async throws {
        // The single-sheet level gives no interval: 100 frames across a 200 s video is one every 2 s.
        let parsed = try await storyboard("https://i.ytimg.com/sb/$L/$N.jpg?a=1|48#27#100#10#10#0#default#rs$A", duration: 200)
        let board = try XCTUnwrap(parsed)
        let frame = try XCTUnwrap(board.frame(at: 25))
        XCTAssertEqual(frame.sheetURL.absoluteString, "https://i.ytimg.com/sb/0/default.jpg?a=1&sigh=rs%24A")
        XCTAssertEqual([frame.x, frame.y], [96, 27])

        let noLevels = try await storyboard("https://i.ytimg.com/sb/$N.jpg", duration: 200)
        let noFrames = try await storyboard("https://i.ytimg.com/sb/$N.jpg|160#90#0#5#5#1000#M$M#s", duration: 200)
        let noInterval = try await storyboard("https://i.ytimg.com/sb/$N.jpg|48#27#100#10#10#0#default#s", duration: 0)
        XCTAssertNil(noLevels)
        XCTAssertNil(noFrames)
        XCTAssertNil(noInterval)
    }

    // MARK: Captions

    /// The system's caption styles have two monospaced kinds of typeface and a cursive one. The
    /// two monospaced ones were drawn in one face, and cursive in the serif one.
    func testEachKindOfCaptionTypefaceKeepsItsOwnFace() {
        func kind(_ name: CFString) -> PlaybackCaptionRun.GenericFamily? {
            let line = NSAttributedString(string: "Hello", attributes: [
                NSAttributedString.Key(kCMTextMarkupAttribute_GenericFontFamilyName as String): name as String,
            ])
            return PlaybackCaptionRun.runs(of: [line]).first?.genericFamily
        }
        XCTAssertEqual(kind(kCMTextMarkupGenericFontName_MonospaceSerif), .monospaceSerif)
        XCTAssertEqual(kind(kCMTextMarkupGenericFontName_MonospaceSansSerif), .monospaceSansSerif)
        XCTAssertEqual(kind(kCMTextMarkupGenericFontName_Cursive), .cursive)

        func face(_ kind: PlaybackCaptionRun.GenericFamily) -> String? {
            kind.systemFace(size: 40).map { CTFontCopyFamilyName($0) as String }
        }
        XCTAssertNotNil(face(.monospaceSerif))
        XCTAssertNotEqual(face(.monospaceSerif), face(.monospaceSansSerif), "The two monospaced kinds are two faces")
        XCTAssertNotEqual(face(.cursive), face(.serif), "Cursive is not the serif face")
        XCTAssertNil(face(.fantasy), "The system's captions have no fantasy face")
    }

    func testWebVTTParsingAndOverlappingCueText() {
        let vtt = """
        WEBVTT
        Kind: captions

        1
        00:00:01.000 --> 00:00:04.500 align:start position:0%
        <c.colorE5E5E5>Hello</c> &amp; welcome

        01:02.250 --> 01:05.000
        Second
        line
        """
        let cues = WebVTTParser.parse(vtt)
        XCTAssertEqual(cues, [
            CaptionCue(start: 1, end: 4.5, text: "Hello & welcome"),
            CaptionCue(start: 62.25, end: 65, text: "Second\nline"),
        ])
        XCTAssertNil(CaptionCue.text(at: 0.5, in: cues))
        XCTAssertEqual(CaptionCue.text(at: 4.4, in: cues), "Hello & welcome")
        XCTAssertNil(CaptionCue.text(at: 4.5, in: cues), "Cue end is exclusive")

        let overlapping = [CaptionCue(start: 0, end: 4, text: "one"), CaptionCue(start: 2, end: 6, text: "two")]
        XCTAssertEqual(CaptionCue.text(at: 3, in: overlapping), "one\ntwo")
    }

    func testSidecarCaptionsThatRepeatTheStreamsOwnSubtitlesAreHidden() {
        let url = URL(string: "https://example.invalid/vtt")!
        // An HLS manifest carries the uploader's English and Arabic subtitles itself.
        let embedded = [
            PlaybackCaptionTrack(id: "embedded:en", label: "English", languageCode: "en", isEmbedded: true),
            PlaybackCaptionTrack(id: "embedded:ar", label: "Arabic", languageCode: "ar", isEmbedded: true),
        ]
        let sidecars = [
            CaptionTrack(id: "en", languageCode: "en", label: "English", url: url),
            CaptionTrack(id: "auto-en", languageCode: "EN", label: "English (auto-generated)", url: url, isAutoGenerated: true),
            CaptionTrack(id: "es", languageCode: "es", label: "Spanish", url: url),
        ]
        let merged = PlaybackCaptionTrack.merged(embedded: embedded, sidecars: sidecars)
        XCTAssertEqual(merged.map(\.id), ["embedded:en", "embedded:ar", "sidecar:auto-en", "sidecar:es"])
        XCTAssertEqual(merged.map(\.label), ["English", "Arabic", "English (auto-generated)", "Spanish"])
        // Without embedded subtitles every sidecar stays.
        XCTAssertEqual(PlaybackCaptionTrack.merged(embedded: [], sidecars: sidecars).count, 3)

        // An auto-generated track's label says so once.
        XCTAssertEqual(CaptionTrack.label("English", isAutoGenerated: true), "English (auto-generated)")
        XCTAssertEqual(CaptionTrack.label("English (auto-generated)", isAutoGenerated: true), "English (auto-generated)")
        XCTAssertEqual(CaptionTrack.label("English", isAutoGenerated: false), "English")
    }

    @MainActor
    func testCaptionTrackSelectionState() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let esURL = dir.appendingPathComponent("es.vtt")
        try "WEBVTT\n\n00:00.000 --> 00:10.000\nHola\n".write(to: esURL, atomically: true, encoding: .utf8)

        let english = CaptionTrack(id: "en", languageCode: "en", label: "English", url: dir.appendingPathComponent("missing.vtt"))
        let spanish = CaptionTrack(id: "es", languageCode: "es", label: "Español", url: esURL)

        let engine = AVPlayerPlaybackEngine()
        var emitted: [PlaybackSnapshot] = []
        engine.onSnapshotChange = { emitted.append($0) }

        engine.setSidecarCaptionTracks([english, spanish])
        XCTAssertEqual(engine.snapshot.captionTracks.map(\.id), ["sidecar:en", "sidecar:es"])
        XCTAssertEqual(engine.snapshot.captionTracks.map(\.label), ["English", "Español"])
        XCTAssertNil(engine.snapshot.selectedCaptionTrackID, "Captions start off until chosen")

        engine.selectCaptionTrack(id: "sidecar:es")
        XCTAssertEqual(engine.snapshot.selectedCaptionTrackID, "sidecar:es")
        XCTAssertEqual(emitted.last?.selectedCaptionTrackID, "sidecar:es", "Selection reaches AppState via snapshot")

        // The chosen sidecar is fetched, parsed, and its cue at the playhead becomes visible.
        for _ in 0..<50 where engine.snapshot.captionText == nil {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(engine.snapshot.captionText, "Hola")

        engine.selectCaptionTrack(id: "sidecar:unknown")
        XCTAssertEqual(engine.snapshot.selectedCaptionTrackID, "sidecar:es", "Unknown IDs are ignored")

        // A new track list without the choice clears it; a list that has it again restores it.
        engine.setSidecarCaptionTracks([english])
        XCTAssertNil(engine.snapshot.selectedCaptionTrackID)
        XCTAssertNil(engine.snapshot.captionText)
        engine.setSidecarCaptionTracks([english, spanish])
        XCTAssertEqual(engine.snapshot.selectedCaptionTrackID, "sidecar:es")

        engine.selectCaptionTrack(id: nil)
        XCTAssertNil(engine.snapshot.selectedCaptionTrackID)
        XCTAssertNil(engine.snapshot.captionText)
        engine.setSidecarCaptionTracks([english, spanish])
        XCTAssertNil(engine.snapshot.selectedCaptionTrackID, "Off stays off when tracks refresh")

        engine.stop()
        XCTAssertTrue(engine.snapshot.captionTracks.isEmpty)
        XCTAssertNil(engine.snapshot.selectedCaptionTrackID)
    }

    /// Dec 11: after AirPods connected to the Apple TV and dropped, every video showed its first
    /// frame and stood there, the player still saying it played. A video that stops moving while
    /// it should play is nudged once, then fails with Retry instead of freezing.
    func testAVideoThatStopsMovingIsNudgedThenFailsWithRetry() {
        let start = Date(timeIntervalSince1970: 1_000)
        func at(_ s: Double) -> Date { start.addingTimeInterval(s) }

        var watch = PlaybackStallWatch()
        var actions: [Double: PlaybackStallWatch.Action] = [:]
        for s in stride(from: 0.0, through: 21, by: 1) {
            // Jitter under 0.05 s is standing still, as a frozen clock reports it.
            actions[s] = watch.observe(position: 312 + (s.truncatingRemainder(dividingBy: 2) == 0 ? 0 : 0.01), wantsToPlay: true, now: at(s))
        }
        XCTAssertEqual(actions.filter { $0.value == .nudge }.keys.sorted(), [8], "Nudged once, after 8 s standing still")
        XCTAssertEqual(actions.filter { $0.value == .fail }.keys.sorted(), [20], "Fails with Retry after 20 s standing still")

        // A video that moves again after the nudge starts counting afresh: no failure at 20 s.
        var recovered = PlaybackStallWatch()
        var recoveredActions: [PlaybackStallWatch.Action] = []
        for s in stride(from: 0.0, through: 21, by: 1) {
            let position = s < 10 ? 50 : 50 + (s - 9)
            recoveredActions.append(recovered.observe(position: position, wantsToPlay: true, now: at(s)))
        }
        XCTAssertEqual(recoveredActions.filter { $0 == .fail }.count, 0, "Playing again clears the stall")

        // Paused by the viewer for a minute is not a stall; counting starts when it plays again.
        var paused = PlaybackStallWatch()
        for s in stride(from: 0.0, through: 60, by: 1) {
            XCTAssertEqual(paused.observe(position: 90, wantsToPlay: false, now: at(s)), .none)
        }
        XCTAssertEqual(paused.observe(position: 90, wantsToPlay: true, now: at(61)), .none)
        XCTAssertEqual(paused.observe(position: 90, wantsToPlay: true, now: at(68)), .none, "7 s after playing again")
        XCTAssertEqual(paused.observe(position: 90, wantsToPlay: true, now: at(69)), .nudge, "8 s after playing again, not 69 s")
    }
}

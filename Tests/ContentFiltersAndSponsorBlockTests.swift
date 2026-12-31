import AVFoundation
import class TVPlayerKit.PlayerUIModel
import UIKit
import XCTest
import YouTubeTVKit
@testable import YouTubeTV

final class ContentFiltersAndSponsorBlockTests: XCTestCase {

    func testHideShortsAndHideLiveAreIndependentAndPersisted() async {
        let suite = "YouTubeTVTests.Filters.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let regular = YouTubeVideo(id: "reg1", title: "4K Camera Review", channelTitle: "Tech", durationSeconds: 620)
        let shortRenderer = YouTubeVideo(id: "sh1", title: "Quick Tip", channelTitle: "Shorts", durationSeconds: 32, isShort: true)
        let shortTagged = YouTubeVideo(id: "sh2", title: "Crazy Trick #shorts", channelTitle: "Creator", durationSeconds: 45)
        let liveStream = YouTubeVideo(id: "live1", title: "24/7 Lo-Fi Beats", channelTitle: "Radio", durationSeconds: 0, isLive: true)
        let all = [regular, shortRenderer, shortTagged, liveStream]

        await MainActor.run {
            let state = AppState(defaults: defaults)
            XCTAssertFalse(state.hideShorts)
            XCTAssertFalse(state.hideLiveContent)
            XCTAssertEqual(state.filterVideos(all).map(\.id), ["reg1", "sh1", "sh2", "live1"])
            XCTAssertTrue(state.visibleHomeCategories.contains(.live))

            // 1. Hide Shorts ONLY -> live & regular remain visible.
            state.setHideShorts(true)
            XCTAssertEqual(state.filterVideos(all).map(\.id), ["reg1", "live1"])
            XCTAssertTrue(state.visibleHomeCategories.contains(.live))

            // 2. Hide Live ONLY -> Shorts & regular remain visible, .live category hidden & deselected.
            state.setHideShorts(false)
            state.selectHomeCategory(.live)
            XCTAssertEqual(state.selectedHomeCategory, .live)
            state.setHideLiveContent(true)
            XCTAssertNil(state.selectedHomeCategory, "Hiding live content must clear selected .live category")
            XCTAssertFalse(state.visibleHomeCategories.contains(.live))
            XCTAssertEqual(state.filterVideos(all).map(\.id), ["reg1", "sh1", "sh2"])

            // 3. Both ON -> only regular VOD remains.
            state.setHideShorts(true)
            XCTAssertEqual(state.filterVideos(all).map(\.id), ["reg1"])

            // 4. Reload from same UserDefaults -> both toggles persisted independently.
            let reloaded = AppState(defaults: defaults)
            XCTAssertTrue(reloaded.hideShorts)
            XCTAssertTrue(reloaded.hideLiveContent)
        }
    }

    func testPublicBrowseDetectsShortsLockupsReelsAndOverlayBadges() async throws {
        let json: [String: Any] = [
            "contents": [
                [
                    "shortsLockupViewModel": [
                        "entityId": "shorts-shelf-item-shortVidA-1",
                        "overlayMetadata": [
                            "primaryText": ["content": "Vertical Highlight"],
                            "secondaryText": ["content": "1.2M views"]
                        ]
                    ]
                ],
                [
                    "reelItemRenderer": [
                        "videoId": "shortVidB",
                        "headline": ["simpleText": "Fast Recipe"],
                        "viewCountText": ["simpleText": "400K views"]
                    ]
                ],
                [
                    "videoRenderer": [
                        "videoId": "shortVidC",
                        "title": ["simpleText": "One Minute Hack"],
                        "ownerText": ["runs": [["text": "Maker"]]],
                        "navigationEndpoint": [
                            "commandMetadata": ["webCommandMetadata": ["url": "/shorts/shortVidC"]]
                        ]
                    ]
                ],
                [
                    "videoRenderer": [
                        "videoId": "regularVidD",
                        "title": ["simpleText": "Full Documentary 4K"],
                        "ownerText": ["runs": [["text": "Docs"]]],
                        "lengthText": ["simpleText": "24:15"]
                    ]
                ]
            ]
        ]

        let client = FixtureYouTubeTVClient(baseURL: URL(string: "https://stub.invalid")!)
        let cards = try await client.parseCards(json: JSONSerialization.data(withJSONObject: json))
        let videos = YouTubeTVMapping.videos(cards)
        let byID = Dictionary(uniqueKeysWithValues: videos.map { ($0.id, $0) })
        XCTAssertEqual(byID["shortVidA-1"]?.isShort, true)
        XCTAssertEqual(byID["shortVidB"]?.isShort, true)
        XCTAssertEqual(byID["shortVidC"]?.isShort, true)
        XCTAssertEqual(byID["shortVidC"]?.contentKindSource, "shorts_url")
        XCTAssertEqual(byID["regularVidD"]?.isShort, false)
    }

    func testSponsorBlockPrefixParsingAndAutoSkipWithoutUndoLoop() async throws {
        // Independent vector: python3 hashlib.sha256(b"fixture_001").hexdigest()[:4] == "2b34"
        let prefix = SponsorBlockClient.sha256Prefix(for: "fixture_001")
        XCTAssertEqual(prefix.count, 4)
        XCTAssertEqual(prefix, "2b34")

        let payload: [[String: Any]] = [
            [
                "videoID": "otherVideo",
                "segments": [
                    ["UUID": "u-other", "category": "sponsor", "actionType": "skip", "segment": [5.0, 20.0]]
                ]
            ],
            [
                "videoID": "vid_sb_1",
                "segments": [
                    ["UUID": "u-outro", "category": "outro", "actionType": "skip", "segment": [180.0, 200.0]],
                    ["UUID": "u-sponsor", "category": "sponsor", "actionType": "skip", "segment": [30.0, 65.0]],
                    ["UUID": "u-mute", "category": "sponsor", "actionType": "mute", "segment": [70.0, 80.0]],
                    ["UUID": "u-filler", "category": "filler", "actionType": "skip", "segment": [100.0, 120.0]]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let parsed = SponsorBlockClient.parseHashPrefixResponse(data: data, videoID: "vid_sb_1")
        XCTAssertEqual(parsed.map(\.id), ["u-sponsor", "u-filler", "u-outro"])

        // Default categories include sponsor & outro, exclude filler.
        let enabled = SponsorBlockCategory.defaultEnabled
        XCTAssertEqual(
            SponsorBlockClient.nextSegmentToSkip(at: 32, segments: parsed, enabledCategories: enabled, alreadySkippedIDs: [])?.id,
            "u-sponsor"
        )
        XCTAssertNil(
            SponsorBlockClient.nextSegmentToSkip(at: 105, segments: parsed, enabledCategories: enabled, alreadySkippedIDs: []),
            "Disabled category (filler) must not auto-skip"
        )
        XCTAssertNil(
            SponsorBlockClient.nextSegmentToSkip(at: 32, segments: parsed, enabledCategories: enabled, alreadySkippedIDs: ["u-sponsor"]),
            "Already-skipped segment must not re-skip after Undo"
        )

        // End-to-end AppState auto-skip + Undo behavior with fake playback engine.
        let defaults = UserDefaults(suiteName: "YouTubeTVTests.SB.\(UUID().uuidString)")!
        await MainActor.run {
            let fakeEngine = FakeSponsorPlaybackEngine()
            let state = AppState(defaults: defaults, playbackEngine: fakeEngine)
            let video = YouTubeVideo(id: "vid_sb_1", title: "Sponsored Video", channelTitle: "Tech", durationSeconds: 210)
            state.activeVideo = video
            let controls = PlayerUIModel(session: YouTubePlayerSession(app: state, video: video))
            state.playerControls = controls
            state.activeSponsorSegments = parsed

            // Playback enters [30, 65] sponsor segment at 31.5s -> auto-seeks to 65.0s!
            var snap1 = PlaybackSnapshot()
            snap1.phase = .playing
            snap1.firstFrameMs = 100
            snap1.positionSeconds = 31.5
            snap1.durationSeconds = 210
            fakeEngine.emit(snap1)
            XCTAssertEqual(fakeEngine.lastSeekTarget, 65.0)
            XCTAssertEqual(controls.undoSkipTitle, "Undo Skip: Sponsor")

            // A paired remote that skips the same segment must not play its end again.
            fakeEngine.lastSeekTarget = nil
            state.handleLoungeCommand(.seekTo(seconds: 65.0))
            XCTAssertNil(fakeEngine.lastSeekTarget)
            state.handleLoungeCommand(.seekTo(seconds: 60.0))
            XCTAssertEqual(fakeEngine.lastSeekTarget, 60.0, "The phone can still seek after a skip")

            // User clicks Undo -> returns to 31.5s and does NOT re-skip when playback ticks at 32.0s!
            controls.handle(.select)
            XCTAssertEqual(fakeEngine.lastSeekTarget, 31.5)
            XCTAssertNil(controls.undoSkipTitle)
            state.handleLoungeCommand(.seekTo(seconds: 65.0))
            XCTAssertEqual(fakeEngine.lastSeekTarget, 31.5, "A remote's skip must not cancel Undo")

            fakeEngine.lastSeekTarget = nil
            var snap2 = PlaybackSnapshot()
            snap2.phase = .playing
            snap2.firstFrameMs = 100
            snap2.positionSeconds = 32.0
            snap2.durationSeconds = 210
            fakeEngine.emit(snap2)
            XCTAssertNil(fakeEngine.lastSeekTarget, "Undone segment must not re-skip in a loop")

            // Two submissions for one sponsor read: undoing one must not let the other skip it again,
            // while a separate later segment still skips.
            state.activeSponsorSegments = parsed + [
                SponsorBlockSegment(id: "u-read", category: .sponsor, startSeconds: 138, endSeconds: 170, actionType: "skip"),
                SponsorBlockSegment(id: "u-read-dup", category: .selfpromo, startSeconds: 140, endSeconds: 168, actionType: "skip"),
                SponsorBlockSegment(id: "u-later", category: .selfpromo, startSeconds: 172, endSeconds: 176, actionType: "skip"),
            ]
            @MainActor func play(at position: Double) {
                var snap = PlaybackSnapshot()
                snap.phase = .playing
                snap.firstFrameMs = 100
                snap.positionSeconds = position
                snap.durationSeconds = 210
                fakeEngine.emit(snap)
            }
            play(at: 138.5)
            XCTAssertEqual(fakeEngine.lastSeekTarget, 170)
            controls.handle(.select)
            XCTAssertEqual(fakeEngine.lastSeekTarget, 138.5)
            fakeEngine.lastSeekTarget = nil
            for position in [139.0, 141.0, 160.0] { play(at: position) }
            XCTAssertNil(fakeEngine.lastSeekTarget, "An overlapping submission must not skip the undone stretch again")
            play(at: 173)
            XCTAssertEqual(fakeEngine.lastSeekTarget, 176, "A separate later segment still skips")
            XCTAssertNotNil(controls.undoSkipTitle)
            var end = PlaybackSnapshot()
            end.phase = .ended(.verifiedAudioVideoEnd)
            end.positionSeconds = 210
            end.durationSeconds = 210
            fakeEngine.emit(end)
            XCTAssertNil(controls.undoSkipTitle, "End screen controls must not undo an earlier skip")
            controls.offerSkipUndo(title: "Undo Skip", for: 5) {}
            end.phase = .ended(.seekedPastEnd)
            fakeEngine.emit(end)
            XCTAssertNil(controls.undoSkipTitle, "An outro skipped to the end cannot intercept Select")
            controls.offerSkipUndo(title: "Undo Skip", for: 5) {}
            state.exitPlayback()
            XCTAssertNil(controls.undoSkipTitle, "The next video must not inherit the previous skip")
        }
    }

    func testLiveSponsorBlockHashPrefixAPI() async throws {
        guard let videoID = ProcessInfo.processInfo.environment["YT_LIVE_SPONSORBLOCK_VIDEO_ID"], !videoID.isEmpty else {
            throw XCTSkip("Set YT_LIVE_SPONSORBLOCK_VIDEO_ID to a video with community segments to test live SponsorBlock")
        }
        let client = SponsorBlockClient()
        let segments = await client.fetchSegments(videoID: videoID)
        XCTAssertFalse(segments.isEmpty, "Live SponsorBlock hash-prefix API should return community segments")
    }
}

@MainActor
private final class FakeSponsorPlaybackEngine: PlaybackEngine {
    var snapshot = PlaybackSnapshot()
    var onSnapshotChange: ((PlaybackSnapshot) -> Void)?
    var onFirstFrame: ((Int) -> Void)?
    var onDidSeek: ((Double) -> Void)?
    var onHeadphoneResume: (() -> Void)?
    func setLoudness(_ loudness: AudioLoudness, gliding: Bool) {}
    let playingLoudness: AudioLoudness.Track? = nil
    let hasSpareBuffer = false
    let limitsPeaks = false
    var lastSeekTarget: Double?

    func emit(_ snap: PlaybackSnapshot) {
        snapshot = snap
        onSnapshotChange?(snap)
    }

    func load(url: URL, headers: [String: String], startPosition: Double, title: String, channel: String,
              qualityLabel: String, asset: AVURLAsset?, shouldStartPaused: () -> Bool) {}
    func selectAudioTrack(id: String?) {}
    func play() {}
    func pause() {}
    func togglePlayPause() {}
    func seek(to seconds: Double) { lastSeekTarget = seconds }
    func setRate(_ rate: Float) {}
    func setSidecarCaptionTracks(_ tracks: [CaptionTrack]) {}
    func selectCaptionTrack(id: String?) {}
    func selectQuality(label: String?, shouldStartPaused: () -> Bool) {}
    func stop() {}
    func makePlayerView() -> UIView { UIView() }
}

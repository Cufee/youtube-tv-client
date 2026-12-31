import AVFoundation
import Foundation
import class TVPlayerKit.PlayerUIModel
import XCTest
import YouTubeTVKit
@testable import YouTubeTV

/// What YouTube is told about a playing, in which order and when: the reports that put a video in
/// the account's watch history with the place reached. YouTube stands behind a spy; the progress
/// engine drives the sink as the player does.
final class WatchHistoryReportTests: XCTestCase {
    /// Stands in for YouTube: issues tracking, takes reports, and can be told to refuse them.
    private final class YouTubeSpy: @unchecked Sendable {
        private let lock = NSLock()
        let accountID: String?
        private var _trackingRequests: [String] = []
        private var _reports: [String] = []
        private var _stretches: [[Double]] = []
        private var _askedAs: [String] = []
        private var _statuses: [WatchHistoryReportStatus] = []
        private var _issuesTracking = true
        private var _failures = 0
        private var _throttles = 0
        private var _waits: [TimeInterval] = []
        private var _holdsTracking = false
        private var _held: CheckedContinuation<Void, Never>?
        private var _now = Date(timeIntervalSince1970: 1_800_000_000)

        init(signedInAs accountID: String?) { self.accountID = accountID }

        /// The next this many reports are answered "too many requests".
        var throttles: Int {
            get { lock.withLock { _throttles } }
            set { lock.withLock { _throttles = newValue } }
        }
        /// How long the sink waited each time it was throttled.
        var waits: [TimeInterval] { lock.withLock { _waits } }
        func noteWait(_ seconds: TimeInterval) { lock.withLock { _waits.append(seconds) } }
        /// Every account YouTube was asked or told as.
        var askedAs: [String] { lock.withLock { _askedAs } }
        /// The stretches reported, as sent: [from, to].
        var stretches: [[Double]] { lock.withLock { _stretches } }

        /// Makes the next request for tracking wait until `releaseTracking()`.
        func holdTracking() { lock.withLock { _holdsTracking = true } }
        var isHoldingTracking: Bool { lock.withLock { _held != nil } }
        func releaseTracking() {
            let held = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { _held = nil }
                return _held
            }
            held?.resume()
        }
        var issuesTracking: Bool {
            get { lock.withLock { _issuesTracking } }
            set { lock.withLock { _issuesTracking = newValue } }
        }
        /// The next this many reports fail.
        var failures: Int {
            get { lock.withLock { _failures } }
            set { lock.withLock { _failures = newValue } }
        }
        var now: Date { lock.withLock { _now } }
        func advance(_ seconds: TimeInterval) { lock.withLock { _now = _now.addingTimeInterval(seconds) } }
        var trackingRequests: [String] { lock.withLock { _trackingRequests } }
        var reports: [String] { lock.withLock { _reports } }
        var statuses: [WatchHistoryReportStatus] { lock.withLock { _statuses } }

        var youTube: WatchHistoryYouTube {
            WatchHistoryYouTube(
                tracking: { videoID, accountID in
                    let holds = self.lock.withLock { () -> Bool in
                        self._trackingRequests.append(videoID)
                        self._askedAs.append(accountID)
                        defer { self._holdsTracking = false }
                        return self._holdsTracking
                    }
                    if holds {
                        await withCheckedContinuation { held in self.lock.withLock { self._held = held } }
                    }
                    guard self.issuesTracking else { return nil }
                    return YouTubeTVWatchTracking(videoID: videoID, eventID: "ei", visitorMonitoring: "vm", origin: "of")
                },
                send: { ping, accountID in
                    let refusal = self.lock.withLock { () -> Error? in
                        if self._throttles > 0 {
                            self._throttles -= 1
                            return YouTubeTVError.requestFailed(statusCode: 429, message: "")
                        }
                        if self._failures > 0 { self._failures -= 1; return URLError(.networkConnectionLost) }
                        self._reports.append(Self.describe(ping))
                        self._askedAs.append(accountID)
                        if case .watched(let from, let to) = ping.kind, !ping.isFinal { self._stretches.append([from, to]) }
                        return nil
                    }
                    if let refusal { throw refusal }
                }
            )
        }

        func note(_ status: WatchHistoryReportStatus) { lock.withLock { _statuses.append(status) } }

        /// "started 0", "watched 0-30", and "final" before either for a video watched to its end.
        static func describe(_ ping: YouTubeTVWatchPing) -> String {
            let what: String
            switch ping.kind {
            case .started(let place): what = "started \(Int(place))"
            case .watched(let from, let to): what = "watched \(Int(from))-\(Int(to))"
            }
            return (ping.isFinal ? "final " : "") + what
        }
    }

    /// The engine and sink as the app wires them, with YouTube and the clock in the test's hands.
    private func playing(as accountID: String, on spy: YouTubeSpy, duration: Double = 600) async -> (WatchProgressEngine, YouTubeWatchHistorySink, LocalDeviceProgressStore) {
        let store = LocalDeviceProgressStore(fileURL: nil)
        let engine = WatchProgressEngine(localStore: store)
        let sink = YouTubeWatchHistorySink(
            youTube: spy.youTube,
            accountID: spy.accountID,
            now: { spy.now },
            sleep: { spy.noteWait($0) },
            onReported: { await engine.markReported($0, at: $1) },
            onStatus: { status, _ in spy.note(status) }
        )
        await engine.setRemoteSink(sink)
        let video = YouTubeVideo(id: "vid_1", title: "A Video", channelTitle: "A Channel", durationSeconds: duration)
        await engine.beginSession(accountID: accountID, video: video, startPosition: 0, duration: duration, now: spy.now)
        return (engine, sink, store)
    }

    /// The player's clock tick: time passes and the video with it. Reports go out behind the
    /// player's back, so the tick waits for them before the clock moves again.
    private func tick(_ engine: WatchProgressEngine, _ sink: YouTubeWatchHistorySink, _ spy: YouTubeSpy, to position: Double, after seconds: TimeInterval, of duration: Double = 600) async {
        spy.advance(seconds)
        await engine.tick(position: position, duration: duration, now: spy.now)
        await sink.settle()
    }

    @MainActor
    private func eventually(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func testAPlayingIsReportedFromItsStartThroughPauseSeekAndExit() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, _) = await playing(as: "acct_a", on: spy)

        await tick(engine, sink, spy, to: 1, after: 1)
        await sink.settle()
        XCTAssertEqual(spy.reports, ["started 0", "watched 0-1"], "The first frames start the history entry")

        await tick(engine, sink, spy, to: 20, after: 19)
        await tick(engine, sink, spy, to: 30, after: 10)
        await sink.settle()
        XCTAssertEqual(spy.reports.count, 2, "Nothing more is said until 30 s have played")

        await tick(engine, sink, spy, to: 31, after: 1)
        await engine.recordPause(position: 40, duration: 600, now: spy.now)
        await engine.recordSeek(from: 40, to: 200, duration: 600, now: spy.now)
        await sink.settle()
        await tick(engine, sink, spy, to: 230, after: 30)
        await engine.endSession(position: 240, duration: 600, reason: "exit", now: spy.now)
        await sink.settle()

        XCTAssertEqual(spy.reports, [
            "started 0", "watched 0-1",
            "watched 1-31",     // 30 s of playing
            "watched 31-40",    // pause; the seek leaves from the same place, which says nothing new
            "watched 200-200",  // where the seek landed
            "watched 200-230",
            "watched 230-240",  // exit: the place to resume from
        ])
        XCTAssertEqual(spy.trackingRequests, ["vid_1"], "The account's tracking is asked for once a playing")
        XCTAssertEqual(spy.statuses.last, .reported)
    }

    func testAVideoWatchedToItsEndIsMarkedFinalOnce() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, _) = await playing(as: "acct_a", on: spy)

        await tick(engine, sink, spy, to: 1, after: 1)
        await tick(engine, sink, spy, to: 575, after: 31)
        await engine.endSession(position: 600, duration: 600, reason: "ended", now: spy.now)
        await sink.settle()

        XCTAssertEqual(spy.reports, ["started 0", "watched 0-1", "final started 600", "final watched 600-600"])
    }

    func testAPlayingStillGoingAfterHalfAnHourIsStartedAgain() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, _) = await playing(as: "acct_a", on: spy)

        await tick(engine, sink, spy, to: 1, after: 1)
        await tick(engine, sink, spy, to: 31, after: 29 * 60)
        await tick(engine, sink, spy, to: 61, after: 60)
        await tick(engine, sink, spy, to: 91, after: 30)
        await sink.settle()

        XCTAssertEqual(spy.reports, [
            "started 0", "watched 0-1",
            "watched 1-31",                  // 29 minutes in: the first start still stands
            "started 31", "watched 31-61",   // 30 minutes in: a new one
            "watched 61-91",
        ])
    }

    func testAReportThatFailsIsSentWithTheNextOne() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, store) = await playing(as: "acct_a", on: spy)

        // The start fails. The stretch waits: it is the newest place.
        spy.failures = 1
        await tick(engine, sink, spy, to: 1, after: 1)
        XCTAssertEqual(spy.reports, [])
        XCTAssertEqual(spy.statuses.last, .failed)
        let unreported = await store.progress(accountID: "acct_a", videoID: "vid_1")
        XCTAssertNil(unreported?.reportedAt, "A place YouTube was not told stays this device's own")

        // The next checkpoint follows on from it, so both go as one stretch.
        await tick(engine, sink, spy, to: 31, after: 30)
        XCTAssertEqual(spy.reports, ["started 0", "watched 0-31"])
        XCTAssertEqual(spy.statuses.last, .reported)
        let reported = await store.progress(accountID: "acct_a", videoID: "vid_1")
        XCTAssertEqual(reported?.reportedAt, spy.now, "A place YouTube took is the account's too, from then")

        // The same further on, and with the app back in front instead of a new checkpoint.
        spy.failures = 1
        await tick(engine, sink, spy, to: 61, after: 30)
        await tick(engine, sink, spy, to: 91, after: 30)
        XCTAssertEqual(spy.reports, ["started 0", "watched 0-31", "watched 31-91"])
        spy.failures = 1
        await tick(engine, sink, spy, to: 121, after: 30)
        await sink.retry()
        await sink.settle()
        XCTAssertEqual(spy.reports, ["started 0", "watched 0-31", "watched 31-91", "watched 91-121"])
        XCTAssertEqual(spy.trackingRequests.count, 1)
    }

    func testThrottledReportsWaitLongerEachTimeAndAreNotLost() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, _) = await playing(as: "acct_a", on: spy)

        spy.throttles = 2
        await tick(engine, sink, spy, to: 1, after: 1)

        XCTAssertEqual(spy.waits, [5, 15])
        XCTAssertEqual(spy.reports, ["started 0", "watched 0-1"])
    }

    /// A report waiting when the viewer switched account went out as the new account: the sink
    /// looked up who was signed in again when it sent. The same account signing in again is a
    /// new sign-in too, and gets nothing the old one left waiting.
    func testAReportWaitingWhenTheAccountChangesIsNeverSentAsTheNextOne() async {
        for next in ["acct_b", "acct_a"] {
            let spy = YouTubeSpy(signedInAs: "acct_a")
            let (engine, sink, _) = await playing(as: "acct_a", on: spy)

            spy.holdTracking()
            spy.advance(1)
            await engine.tick(position: 1, duration: 600, now: spy.now)
            await waitUntil { spy.isHoldingTracking }
            await engine.recordPause(position: 40, duration: 600, now: spy.now)
            await sink.accountChanged(to: nil)
            await sink.accountChanged(to: next)
            spy.releaseTracking()
            await sink.settle()

            XCTAssertEqual(spy.reports, [], "What \(next) signed in over is told to nobody")
            XCTAssertEqual(spy.askedAs, ["acct_a"], "Only the tracking asked for before the change went out")
            XCTAssertEqual(spy.statuses, [], "Settings is not told about the account before")

            // A checkpoint of the account before, made after the change, is not taken either.
            await engine.endSession(position: 50, duration: 600, reason: "exit", now: spy.now)
            await sink.settle()
            if next == "acct_b" {
                XCTAssertEqual(spy.askedAs, ["acct_a"], "The first account's video says nothing as the second")
            }
        }
    }

    // MARK: - Seeks

    func testUndoBeforeSponsorSeekLandsDoesNotCountSkippedTime() async {
        let sink = GatedSink()
        let store = LocalDeviceProgressStore(fileURL: nil)
        let engine = WatchProgressEngine(localStore: store, remoteSink: sink)
        let video = YouTubeVideo(id: "v", title: "Video", channelTitle: "Channel")
        await engine.beginSession(accountID: "a", video: video, startPosition: 0, duration: 600)
        await engine.recordSeek(from: 10, to: 75, duration: 600)
        await engine.recordSeek(from: 75, to: 10, duration: 600)
        let stretches = sink.events.map { [$0.segmentStartSeconds, $0.segmentEndSeconds] }
        XCTAssertEqual(stretches, [[0, 10], [75, 75], [10, 10]])
        let saved = await store.progress(accountID: "a", videoID: video.id)
        XCTAssertEqual(saved?.positionSeconds, 10)
    }

    func testUndoImmediatelyAfterASkipCountsOnlyWhatPlayed() async {
        let sink = GatedSink()
        let store = LocalDeviceProgressStore(fileURL: nil)
        let engine = WatchProgressEngine(localStore: store, remoteSink: sink)
        let video = YouTubeVideo(id: "v", title: "Video", channelTitle: "Channel")
        await engine.beginSession(accountID: "a", video: video, startPosition: 0, duration: 600)
        sink.hold()
        let skip = Task { await engine.recordSeek(from: 10, to: 75, duration: 600) }
        await waitUntil { sink.waiting == 1 }
        await engine.recordSeekLanding(at: 75, duration: 600)
        let undo = Task { await engine.recordSeek(from: 76, to: 10, duration: 600) }
        await waitUntil { sink.waiting == 2 }
        XCTAssertEqual(sink.waiting, 2)
        sink.release()
        await skip.value
        await undo.value

        let stretches = sink.events.map { [$0.segmentStartSeconds, $0.segmentEndSeconds] }
        XCTAssertEqual(stretches.sorted { $0[0] < $1[0] }, [[0, 10], [10, 10], [75, 76]])
        let saved = await store.progress(accountID: "a", videoID: video.id)
        XCTAssertEqual(saved?.positionSeconds, 10)
    }

    /// A seek landed a thousandth before the place it aimed at, and the stretch from the one to
    /// the other was reported backwards (st=152.776, et=152.775).
    func testASeekThatLandsShortOfItsTargetReportsNoBackwardsStretch() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, _) = await playing(as: "acct_a", on: spy)

        await tick(engine, sink, spy, to: 1, after: 1)
        await engine.recordSeek(from: 1, to: 152.776, duration: 600, now: spy.now)
        await engine.recordPause(position: 152.775, duration: 600, now: spy.now)
        await engine.recordPause(position: 152.7751, duration: 600, now: spy.now)
        await sink.settle()

        XCTAssertEqual(spy.stretches, [[0, 1], [152.776, 152.776], [152.775, 152.775]],
                       "The landing is a place, not a stretch run backwards, and is said once at the precision sent")
        XCTAssertTrue(spy.stretches.allSatisfy { $0[0] <= $0[1] })
    }

    /// Two presses of Right on a 20 s clip landed on its end and marked it watched, with 3 s played.
    func testSeekingToTheEndDoesNotMarkTheVideoWatched() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, store) = await playing(as: "acct_a", on: spy, duration: 20)

        await tick(engine, sink, spy, to: 1, after: 1, of: 20)
        await engine.recordSeek(from: 3, to: 13, duration: 20, now: spy.now)
        await engine.recordSeek(from: 13, to: 20, duration: 20, now: spy.now)
        await engine.endSession(position: 20, duration: 20, reason: "exit", now: spy.now)
        await sink.settle()

        XCTAssertEqual(spy.reports, ["started 0", "watched 0-1", "watched 1-3", "watched 13-13", "watched 20-20"])
        let saved = await store.progress(accountID: "acct_a", videoID: "vid_1")
        XCTAssertEqual(saved?.isCompleted, false, "Landing on the end and leaving is not watching to it")
    }

    /// Two presses of Right on a 20 s clip, 3 s in. While it seeks, the player gives the place it
    /// was asked for as its place, and it gave 13 s and then 19 s before either seek was
    /// recorded: 19 s counted as played to, and the clip was reported watched to its end.
    func testThePlacesAPlayerGivesWhileItSeeksAreNotPlayedTo() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, store) = await playing(as: "acct_a", on: spy, duration: 20)

        await tick(engine, sink, spy, to: 3.25, after: 3.25, of: 20)
        await engine.tick(position: 13.25, duration: 20, isSeeking: true, now: spy.now)
        await engine.recordSeek(from: 3.25, to: 13.25, duration: 20, now: spy.now)
        await engine.tick(position: 19, duration: 20, isSeeking: true, now: spy.now)
        await engine.recordSeek(from: 13.25, to: 19, duration: 20, now: spy.now)
        await sink.settle()

        XCTAssertFalse(spy.reports.contains { $0.hasPrefix("final") }, "Nothing has played near the end")
        XCTAssertEqual(spy.stretches.filter { $0[0] < $0[1] }, [[0, 3.25]], "The first 3 s are all that played")
        let saved = await store.progress(accountID: "acct_a", videoID: "vid_1")
        XCTAssertEqual(saved?.isCompleted, false)
        XCTAssertEqual(saved?.positionSeconds, 19, "The place to resume from is where the last seek went")

        // The player lands a little past the place asked for. What plays next counts from there.
        await engine.recordSeekLanding(at: 19.1, duration: 20)
        await tick(engine, sink, spy, to: 19.1, after: 0, of: 20)
        XCTAssertFalse(spy.reports.contains { $0.hasPrefix("final") }, "Landing near the end is not watching to it")
        await tick(engine, sink, spy, to: 19.5, after: 1, of: 20)
        XCTAssertEqual(spy.reports.suffix(2), ["final started 20", "final watched 20-20"], "Playing on from there is")
    }

    func testPlayingOnFromASeekNearTheEndMarksTheVideoWatched() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, _) = await playing(as: "acct_a", on: spy, duration: 20)

        await tick(engine, sink, spy, to: 1, after: 1, of: 20)
        await engine.recordSeek(from: 1, to: 19.2, duration: 20, now: spy.now)
        await tick(engine, sink, spy, to: 19.2, after: 0, of: 20)
        XCTAssertFalse(spy.reports.contains { $0.hasPrefix("final") }, "Not before it plays on")
        await tick(engine, sink, spy, to: 19.6, after: 1, of: 20)

        XCTAssertEqual(spy.reports.suffix(2), ["final started 20", "final watched 20-20"])
    }

    /// The end was said once for a playing: after going back and watching to the end again,
    /// the second end went unsaid when the place gone back to was the last one reported.
    func testGoingBackAfterTheEndLetsTheVideoBeFinishedAgain() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let (engine, sink, _) = await playing(as: "acct_a", on: spy)

        await tick(engine, sink, spy, to: 1, after: 1)
        await engine.recordPause(position: 100, duration: 600, now: spy.now)
        await tick(engine, sink, spy, to: 575, after: 31)
        await engine.recordSeek(from: 600, to: 100, duration: 600, now: spy.now)
        await tick(engine, sink, spy, to: 580, after: 31)

        XCTAssertEqual(spy.reports, [
            "started 0", "watched 0-1", "watched 1-100",
            "final started 600", "final watched 600-600",
            "watched 100-100",
            "final started 600", "final watched 600-600",
        ])
    }

    func testASignedOutViewersWatchingIsToldToNobody() async {
        let spy = YouTubeSpy(signedInAs: nil)
        let (engine, sink, _) = await playing(as: "guest", on: spy)

        await tick(engine, sink, spy, to: 1, after: 1)
        await engine.recordPause(position: 40, duration: 600, now: spy.now)
        await engine.endSession(position: 50, duration: 600, reason: "exit", now: spy.now)
        await sink.settle()

        XCTAssertEqual(spy.trackingRequests, [])
        XCTAssertEqual(spy.reports, [])
        XCTAssertEqual(spy.statuses, [])
    }

    func testAVideoYouTubeIssuesNoTrackingForIsNotReported() async {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        spy.issuesTracking = false
        let (engine, sink, _) = await playing(as: "acct_a", on: spy)

        await tick(engine, sink, spy, to: 1, after: 1)
        await tick(engine, sink, spy, to: 31, after: 30)
        await engine.endSession(position: 50, duration: 600, reason: "exit", now: spy.now)
        await sink.settle()

        XCTAssertEqual(spy.reports, [])
        XCTAssertEqual(spy.trackingRequests, ["vid_1"], "YouTube is not asked again for the same playing")
        XCTAssertEqual(spy.statuses.last, .noTracking)
    }

    // MARK: - Resuming where the viewer left off, on any device

    private let then = Date(timeIntervalSince1970: 1_800_000_000)

    /// A place saved at `then`, which YouTube took `reportedAfter` seconds later, or never.
    private func saved(at position: Double, reportedAfter: TimeInterval?, completed: Bool = false) -> WatchProgressRecord {
        WatchProgressRecord(
            accountID: "acct_a", videoID: "vid_1", positionSeconds: position, durationSeconds: 600,
            isCompleted: completed, updatedAt: then, origin: .localDeviceOnly,
            reportedAt: reportedAfter.map(then.addingTimeInterval)
        )
    }

    /// YouTube's place on a page asked for this long after `then`.
    private func account(_ seconds: Double, askedAfter: TimeInterval) -> AccountPlace {
        AccountPlace(seconds: seconds, durationSeconds: 600, changedAt: then.addingTimeInterval(askedAfter))
    }

    func testLocalMarkPreservesPositionAndDoesNotReportPlayback() async throws {
        let spy = YouTubeSpy(signedInAs: "acct_a")
        let sink = YouTubeWatchHistorySink(youTube: spy.youTube, accountID: spy.accountID)
        let store = LocalDeviceProgressStore()
        let engine = WatchProgressEngine(localStore: store, remoteSink: sink)
        let video = YouTubeVideo(id: "vid_1", title: "A", channelTitle: "B", durationSeconds: 600)
        await store.save(saved(at: 81, reportedAfter: nil))
        let marked = await engine.markWatchedLocally(accountID: "acct_a", video: video, now: then)
        XCTAssertTrue(marked)
        // Even a late playback acknowledgement with an identical save time belongs to the old place.
        await store.markReported(accountID: "acct_a", videoID: video.id, savedAt: then, reportedAt: then.addingTimeInterval(1))
        await sink.settle()
        XCTAssertEqual(spy.trackingRequests, [])
        XCTAssertEqual(spy.reports, [])
        let saved = await engine.savedPlaces(accountID: "acct_a")
        let local = try XCTUnwrap(saved.first)
        XCTAssertEqual(local.origin, .localDeviceOnly)
        XCTAssertNil(local.reportedAt)
        XCTAssertEqual(local.positionSeconds, 81)
        XCTAssertEqual(ResumePoint.seconds(local: local, account: nil, duration: 600), 0)
        XCTAssertFalse(ResumePoint.accountIsNewer(local: local, account: account(81, askedAfter: 5)))

        var places = AccountPlaces()
        func merge(_ percent: Int, after seconds: Double) -> MergedWatchHistory {
            _ = places.note([YouTubeTVVideo(id: video.id, title: "", durationSeconds: 600, watchPercent: percent)],
                            requestedAt: then.addingTimeInterval(seconds))
            return MergedWatchHistory(accountID: "acct_a", saved: saved, history: [video], places: places)
        }
        let first = merge(20, after: 2)
        XCTAssertEqual(first.completedVideoIDs, [video.id])
        XCTAssertTrue(first.continuing.isEmpty)
        XCTAssertNil(first.progress[video.id])
        XCTAssertEqual(merge(20, after: 3).completedVideoIDs, [video.id])
        let rewatched = merge(50, after: 4)
        XCTAssertTrue(rewatched.completedVideoIDs.isEmpty)
        XCTAssertEqual(rewatched.continuing.first?.positionSeconds, 300)
    }

    func testFailedLocalMarkLeavesTheSavedPositionIntact() async {
        let missingDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = LocalDeviceProgressStore(fileURL: missingDirectory.appendingPathComponent("places.json"))
        let engine = WatchProgressEngine(localStore: store)
        let video = YouTubeVideo(id: "vid_1", title: "A", channelTitle: "B")
        let original = saved(at: 81, reportedAfter: 1)
        await store.save(original)
        let marked = await engine.markWatchedLocally(accountID: "acct_a", video: video, now: then.addingTimeInterval(2))
        XCTAssertFalse(marked)
        let records = await engine.savedPlaces(accountID: "acct_a")
        XCTAssertEqual(records, [original])
    }

    func testNamesSavedTogetherAreTakenApart() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = LocalDeviceProgressStore(fileURL: file)
        let saved = [
            ("dot", "Is big law cooked?", "Good Work • Is big law cooked?"), ("and", "Is big law cooked?", "Good Work and Is big law cooked?"),
            ("shared", "One clock", "Core Memory and WIRED"), ("show", "Tech Support", "WIRED • Anthropologist Answers"),
            ("paid", "Succession", "HBO Max • S1 E1 • Celebration"),
        ]
        for (id, title, channel) in saved {
            await store.save(.init(accountID: "a", videoID: id, title: title, channelTitle: channel, positionSeconds: 5,
                                   durationSeconds: 60, isCompleted: false, updatedAt: then, origin: .localDeviceOnly))
        }
        let engine = WatchProgressEngine(localStore: LocalDeviceProgressStore(fileURL: file))
        for id in ["shared", "show"] {
            await engine.nameSavedVideo(.init(id: id, title: "From YouTube", channelTitle: "WIRED"), accountID: "a")
        }
        await engine.nameSavedVideo(.init(id: "paid", title: "Succession", channelTitle: "HBO Max • S1 E1 • Celebration"), accountID: "a")
        let records = Dictionary(uniqueKeysWithValues: await engine.savedPlaces(accountID: "a").map { ($0.videoID, $0) })
        XCTAssertEqual(records.mapValues(\.channelTitle), ["dot": "Good Work", "and": "Good Work", "shared": "Core Memory and WIRED", "show": "WIRED", "paid": "HBO Max"])
        XCTAssertEqual(records["dot"]?.title, "Is big law cooked?")
        XCTAssertEqual(records["shared"]?.title, "One clock")
        XCTAssertEqual(records["show"]?.title, "From YouTube")
    }

    func testLocalMarksSurviveRelaunchUntilSignOutOrRewatch() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = WatchProgressEngine(localStore: LocalDeviceProgressStore(fileURL: file))
        let video = YouTubeVideo(id: "vid_1", title: "A", channelTitle: "B")
        await engine.markWatchedLocally(accountID: "acct_a", video: video, now: then)
        await engine.markWatchedLocally(accountID: "guest", video: video, now: then)
        let next = WatchProgressEngine(localStore: LocalDeviceProgressStore(fileURL: file))
        let records = await next.savedPlaces(accountID: "acct_a")
        XCTAssertEqual(records.first?.markedWatchedAt, then)
        XCTAssertEqual(records.first?.positionSeconds, 0)
        let other = await next.savedPlaces(accountID: "acct_b")
        XCTAssertTrue(other.isEmpty)
        await next.clearAccountProgress(accountID: "acct_a")
        let cleared = await LocalDeviceProgressStore(fileURL: file).list(accountID: "acct_a")
        XCTAssertTrue(cleared.isEmpty)
        let guest = await next.savedPlaces(accountID: "guest")
        XCTAssertEqual(guest.first?.isCompleted, true)

        await next.beginSession(accountID: "guest", video: video, startPosition: 0, duration: 600, now: then)
        await next.tick(position: 42, duration: 600, now: then.addingTimeInterval(42))
        let duringPlayback = await next.markWatchedLocally(accountID: "guest", video: video, now: then.addingTimeInterval(43))
        XCTAssertFalse(duringPlayback)
        let current = await next.savedPlaces(accountID: "guest")
        XCTAssertNil(current.first?.markedWatchedAt)
        XCTAssertEqual(current.first?.isCompleted, false)
        XCTAssertEqual(current.first?.positionSeconds, 42)
    }

    func testHistoryMergesPagesWithoutRepeatingLocalPlaysOrResumingFinishedVideos() {
        func card(_ id: String) -> YouTubeVideo {
            YouTubeVideo(id: id, title: "Title \(id)", channelTitle: "Channel", durationSeconds: 600)
        }
        var places = AccountPlaces()
        _ = places.note([
            YouTubeTVVideo(id: "vid_1", title: "", durationSeconds: 600, watchPercent: 50, resumePositionSeconds: nil),
            YouTubeTVVideo(id: "finished", title: "", durationSeconds: 600, watchPercent: 96, resumePositionSeconds: nil),
            YouTubeTVVideo(id: "later", title: "", durationSeconds: 600, watchPercent: 25, resumePositionSeconds: nil),
            YouTubeTVVideo(id: "not-in-history", title: "", durationSeconds: 600, watchPercent: 30, resumePositionSeconds: nil)
        ], requestedAt: then)
        let merged = MergedWatchHistory(
            accountID: "acct_a", saved: [saved(at: 600, reportedAfter: nil, completed: true)],
            history: ["finished", "vid_1", "unknown", "finished", "later"].map(card), places: places
        )
        XCTAssertEqual(merged.videos.map(\.id), ["vid_1", "finished", "unknown", "later"])
        XCTAssertEqual(merged.completedVideoIDs, ["vid_1", "finished"])
        XCTAssertEqual(merged.continuing.map(\.videoID), ["later"])
        XCTAssertEqual(merged.continuing.first?.title, "Title later")
        XCTAssertEqual(merged.continuing.first?.positionSeconds, 150)
        XCTAssertEqual(ResumePoint.seconds(local: nil, account: places["finished"], duration: 600), 0)
    }

    func testHistoryFollowsResumeFreshnessAndKeepsGuestPlaysSeparate() {
        let guest = WatchProgressRecord(accountID: "guest", videoID: "guest-only", title: "Guest video",
                                        positionSeconds: 30, durationSeconds: 600, isCompleted: false, origin: .localDeviceOnly)
        let records = [guest, saved(at: 120, reportedAfter: 1)]
        let videos = [YouTubeVideo(id: "vid_1", title: "Account video", channelTitle: "Channel", durationSeconds: 600)]
        var places = AccountPlaces()
        func merge(_ viewer: String?) -> MergedWatchHistory {
            MergedWatchHistory(accountID: viewer, saved: records, history: videos, places: places)
        }
        _ = places.note([YouTubeTVVideo(id: "vid_1", title: "", durationSeconds: 600, watchPercent: 10, resumePositionSeconds: nil)],
                        requestedAt: then.addingTimeInterval(2))
        XCTAssertEqual(merge("acct_a").continuing.map(\.positionSeconds), [120], "First observation may be stale")
        _ = places.note([YouTubeTVVideo(id: "vid_1", title: "", durationSeconds: 600, watchPercent: 50, resumePositionSeconds: nil)],
                        requestedAt: then.addingTimeInterval(3))
        XCTAssertEqual(merge("acct_a").continuing.map(\.positionSeconds), [300])
        let signedOut = merge(nil)
        XCTAssertEqual(signedOut.videos.map(\.id), ["guest-only"])
        XCTAssertEqual(signedOut.continuing.map(\.videoID), ["guest-only"])
        XCTAssertNil(signedOut.progress["vid_1"])
    }

    func testAVideoResumesAtTheNewerOfThisDevicesPlaceAndYouTubes() {
        func start(_ local: WatchProgressRecord?, _ account: AccountPlace?) -> Double {
            ResumePoint.seconds(local: local, account: account, duration: 600)
        }

        XCTAssertEqual(start(nil, nil), 0)
        XCTAssertEqual(start(saved(at: 120, reportedAfter: 1), nil), 120)
        XCTAssertEqual(start(nil, account(300, askedAfter: 0)), 300, "Watched only on another device")
        XCTAssertEqual(start(saved(at: 120, reportedAfter: 1), account(300, askedAfter: 3600)), 300,
                       "Another device went further since YouTube took this one's place")
        XCTAssertEqual(start(saved(at: 120, reportedAfter: 1), account(300, askedAfter: 3)), 300,
                       "However soon after: nothing is guessed about how long YouTube takes")
        XCTAssertEqual(start(saved(at: 120, reportedAfter: 1), account(60, askedAfter: -3600)), 120,
                       "A page asked for before the video was watched here is out of date")
        XCTAssertEqual(start(saved(at: 120, reportedAfter: 200), account(60, askedAfter: 150)), 120,
                       "A page asked for before a late report went through does not count it, whenever it arrives")
        XCTAssertEqual(start(saved(at: 120, reportedAfter: nil), account(60, askedAfter: 3600)), 120,
                       "YouTube was never told this place, so its own is the older one")
        XCTAssertEqual(start(saved(at: 120, reportedAfter: 1), account(120.4, askedAfter: 3600)), 120,
                       "YouTube showing the place it was told is no news")
        XCTAssertEqual(start(saved(at: 600, reportedAfter: 1, completed: true), nil), 0, "A finished video starts over")
        XCTAssertEqual(start(nil, account(597, askedAfter: 0)), 0, "A place in the last 5 s starts the video over")
        XCTAssertEqual(start(nil, account(3, askedAfter: 0)), 0)
    }

    /// YouTube's pages can show the place from before a report for a while after taking it. The
    /// rule that gave it two minutes counted from when the place was saved, so a late report, or
    /// a page that was slow to arrive, let the older place win. And a card without a place wiped
    /// the one a fuller page had given.
    func testAPlaceYouTubeShowedBeforeTheReportIsNotNewsWhenItShowsItAgain() {
        var places = AccountPlaces()
        func card(_ resume: Double?) -> [YouTubeTVVideo] {
            [YouTubeTVVideo(id: "vid_1", title: "", durationSeconds: 600, watchPercent: nil, resumePositionSeconds: resume)]
        }
        func start(_ local: WatchProgressRecord) -> Double {
            ResumePoint.seconds(local: local, account: places["vid_1"], duration: 600)
        }

        // The card showed 60 before the video was played here to 120, which YouTube took.
        XCTAssertTrue(places.note(card(60), requestedAt: then.addingTimeInterval(-300)))
        let local = saved(at: 120, reportedAfter: 1)
        XCTAssertEqual(start(local), 120)

        // YouTube has not caught up: the next page still shows 60.
        _ = places.note(card(60), requestedAt: then.addingTimeInterval(30))
        XCTAssertEqual(start(local), 120, "The same place again is not a newer one")

        // A card that carries no place does not wipe the one known.
        XCTAssertFalse(places.note(card(nil), requestedAt: then.addingTimeInterval(40)))
        XCTAssertEqual(places["vid_1"]?.seconds, 60, "A card that omits the place leaves it known")

        // Watched further on another device: the place changes on a page asked for since.
        XCTAssertTrue(places.note(card(400), requestedAt: then.addingTimeInterval(900)))
        XCTAssertEqual(start(local), 400)

        // A page asked for earlier that arrives now is out of date.
        XCTAssertFalse(places.note(card(60), requestedAt: then.addingTimeInterval(600)))
        XCTAssertEqual(start(local), 400)
    }

    /// The app was closed with a video at 66 s, which YouTube had taken. The first page after it
    /// opened again still carried the 15 s from before. A run began knowing no places, so that
    /// one counted as changed since the report: the video resumed at 15 s and was reported there.
    func testTheFirstPlaceYouTubeShowsIsNotNewsAndThePlacesShownAreKeptBetweenRuns() async {
        func card(_ resume: Double) -> [YouTubeTVVideo] {
            [YouTubeTVVideo(id: "vid_1", title: "", durationSeconds: 600, watchPercent: nil, resumePositionSeconds: resume)]
        }
        func start(_ local: WatchProgressRecord, _ places: AccountPlaces) -> Double {
            ResumePoint.seconds(local: local, account: places["vid_1"], duration: 600)
        }
        let local = saved(at: 66.7, reportedAfter: 1)

        // A run that knows no earlier place for the video.
        var places = AccountPlaces()
        _ = places.note(card(15), requestedAt: then.addingTimeInterval(600))
        XCTAssertEqual(start(local, places), 66.7, "The first place seen may be from any time")
        _ = places.note(card(15), requestedAt: then.addingTimeInterval(700))
        XCTAssertEqual(start(local, places), 66.7)
        _ = places.note(card(66.7), requestedAt: then.addingTimeInterval(800))
        XCTAssertEqual(start(local, places), 66.7, "YouTube has caught up")
        _ = places.note(card(300), requestedAt: then.addingTimeInterval(900))
        XCTAssertEqual(start(local, places), 300, "Another place than the one shown before: watched elsewhere since")

        // The places shown are kept with the device's own, so the next run knows what YouTube
        // showed before it and can tell a change on its first page.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("places-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent().appendingPathComponent("account-places-" + file.lastPathComponent))
        }
        var shown = AccountPlaces()
        _ = shown.note(card(66.7), requestedAt: then.addingTimeInterval(10))
        await LocalDeviceProgressStore(fileURL: file).saveAccountPlaces(shown, accountID: "acct_a")

        let nextRun = LocalDeviceProgressStore(fileURL: file)
        var kept = await nextRun.accountPlaces(accountID: "acct_a")
        XCTAssertEqual(kept, shown)
        let other = await nextRun.accountPlaces(accountID: "acct_b")
        XCTAssertNil(other["vid_1"], "One account's places are not another's")
        _ = kept.note(card(300), requestedAt: then.addingTimeInterval(600))
        XCTAssertEqual(start(local, kept), 300, "Watched further elsewhere while the app was closed")

        await nextRun.clearAccount("acct_a")
        let cleared = await LocalDeviceProgressStore(fileURL: file).accountPlaces(accountID: "acct_a")
        XCTAssertNil(cleared["vid_1"], "Signing out forgets them")
    }

    /// A 20 s stream resumed at 18 s: its card said the video was longer.
    func testTheLastFiveSecondsAreThoseOfTheStreamThatPlays() {
        let local = WatchProgressRecord(
            accountID: "acct_a", videoID: "vid_1", positionSeconds: 18, durationSeconds: 200,
            isCompleted: false, updatedAt: then, origin: .localDeviceOnly
        )
        XCTAssertEqual(ResumePoint.seconds(local: local, account: nil, duration: 200), 18, "Before the stream's length is known")
        XCTAssertEqual(ResumePoint.seconds(local: local, account: nil, duration: 200, streamDuration: 20), 0)
        XCTAssertEqual(ResumePoint.seconds(local: local, account: nil, duration: 200, streamDuration: 30), 18)
    }

    func testACardShowsTheNewerPlacesProgress() {
        let later = account(300, askedAfter: 3600)
        func shown(_ local: WatchProgressRecord?, _ account: AccountPlace?) -> Double? {
            ResumePoint.shown(local: local, account: account, accountID: "acct_a", videoID: "vid_1")?.fraction
        }

        XCTAssertEqual(shown(nil, later), 0.5, "A video watched only on another device has its bar")
        XCTAssertEqual(shown(saved(at: 120, reportedAfter: 1), later), 0.5)
        XCTAssertEqual(shown(saved(at: 120, reportedAfter: nil), later), 0.2)
        XCTAssertNil(shown(saved(at: 600, reportedAfter: nil, completed: true), later), "Local completion clears the resume point")
        XCTAssertNil(shown(nil, nil))
    }

    func testYouTubesPlaceIsReadFromTheTimeOrTheShareItGives() {
        let now = Date()
        func place(percent: Int?, resume: Double?, duration: Double?) -> AccountPlace? {
            AccountPlace(YouTubeTVVideo(id: "v", title: "", durationSeconds: duration, watchPercent: percent, resumePositionSeconds: resume), requestedAt: now)
        }

        XCTAssertEqual(place(percent: 50, resume: 312, duration: 600)?.seconds, 312, "The time is the exact one")
        XCTAssertEqual(place(percent: 25, resume: nil, duration: 600)?.seconds, 150)
        XCTAssertNil(place(percent: nil, resume: nil, duration: 600))
        XCTAssertNil(place(percent: 0, resume: 0, duration: 600))
        XCTAssertNil(place(percent: 40, resume: nil, duration: nil), "A share of an unknown length is no place")
    }

    @MainActor
    func testPhoneSeekAndPlayDiscardTheTVsUncommittedPreview() throws {
        let suite = "preview-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = HandoffPlayer()
        let state = AppState(defaults: defaults, playbackEngine: player)
        let video = YouTubeVideo(id: "vid_1", title: "First", channelTitle: "Channel", durationSeconds: 600)
        state.activeVideo = video
        let controls = PlayerUIModel(session: YouTubePlayerSession(app: state, video: video))
        state.playerControls = controls
        state.playerSnapshot.phase = .loading
        state.handleLoungeCommand(.pause)
        XCTAssertTrue(player.paused, "Phone Pause reaches the engine before the first frame")
        state.playerSnapshot.phase = .paused
        XCTAssertEqual(controls.mode, .loading, "The artwork stays until the first frame, whatever the engine says")
        state.playerSnapshot.firstFrameMs = 100
        XCTAssertNotEqual(controls.mode, .loading)
        controls.scrubberMoved(forward: true)
        XCTAssertTrue(controls.isScrubbing)
        state.handleLoungeCommand(.seekTo(seconds: 48))
        XCTAssertFalse(controls.isScrubbing)
        controls.scrubberMoved(forward: true)
        XCTAssertTrue(controls.isScrubbing)
        state.handleLoungeCommand(.play)
        XCTAssertFalse(controls.isScrubbing)
        XCTAssertFalse(player.paused)
    }

    @MainActor
    func testFailedPhoneCastStopsPreviousVideoAndKeepsItsWatchPosition() async throws {
        let suite = "cast-handoff-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        let player = HandoffPlayer()
        // FixtureYouTubeTVClient has no playable streams, so the replacement will fail.
        let state = AppState(defaults: defaults, playbackEngine: player,
                             youTubeTV: FixtureYouTubeTVClient(baseURL: URL(string: "http://127.0.0.1:1")!))
        let first = YouTubeVideo(id: "cast_first", title: "First", channelTitle: "Channel", durationSeconds: 600)
        state.activeVideo = first
        state.activeStream = try await FoundAtOnce().resolve(videoID: first.id, preferredMaxHeight: 720)
        let sink = GatedSink()
        await state.progressEngine.setRemoteSink(sink)
        await state.progressEngine.beginSession(accountID: "guest", video: first, startPosition: 0, duration: 600)
        var snap = PlaybackSnapshot()
        snap.phase = .playing
        snap.durationSeconds = 600
        snap.positionSeconds = 15
        player.emit(snap)
        await eventually { sink.events.count == 1 }
        snap.positionSeconds = 37
        player.emit(snap)
        let lateSnapshot = try XCTUnwrap(player.onSnapshotChange)
        let lateFrame = try XCTUnwrap(player.onFirstFrame)
        sink.hold()
        defer { sink.release() }
        state.handleLoungeCommand(.setPlaylist(videoID: "cast_second", currentTime: 0, listID: nil))
        XCTAssertEqual(player.stops, 1)
        await eventually { sink.waiting == 1 || state.playerError != nil }
        XCTAssertTrue(state.isResolvingPlayback)
        state.handleLoungeCommand(.pause)
        XCTAssertFalse(player.paused, "Pause belongs to the replacement, not the stopped player")
        snap.positionSeconds = 55
        lateSnapshot(snap)
        lateFrame(123)
        XCTAssertNil(state.lastFirstFrameMs)
        XCTAssertEqual(state.currentLoungeSnapshot().currentTime, 0)
        XCTAssertNotEqual(state.currentLoungeSnapshot().state, .playing)
        sink.release()
        await eventually { state.playerError != nil }
        XCTAssertNotNil(state.playerError)
        player.emit(snap)
        XCTAssertTrue(state.currentLoungeSnapshot().isIdle)
        XCTAssertEqual(state.playerSnapshot.positionSeconds, 0)
        XCTAssertTrue(player.starts.isEmpty)
        state.exitPlayback()
        let saved = await state.progressEngine.resumeRecord(accountID: "guest", videoID: first.id)
        XCTAssertEqual(saved?.positionSeconds, 37)
        XCTAssertEqual(sink.events.map(\.videoID), [first.id, first.id])
        XCTAssertEqual(sink.events.last?.segmentEndSeconds, 37)
    }

    @MainActor
    func testDisconnectBeforeTheReplacementStreamLoadsPausesOnlyThatStart() async throws {
        let suite = "route-handoff-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        let player = HandoffPlayer()
        let state = AppState(defaults: defaults, playbackEngine: player, streamResolver: FoundAtOnce())
        defer { state.exitPlayback() }
        let queue = ["first", "second"].map { YouTubeVideo(id: $0, title: $0, channelTitle: "Channel") }
        state.startPlayback(video: queue[0], queue: queue)
        await eventually { player.starts.count == 1 }
        XCTAssertFalse(player.paused)

        func disconnect() {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        }
        state.setAutoplayQueue(true)
        let session = YouTubePlayerSession(app: state, video: queue[0])
        var ended = PlaybackSnapshot()
        ended.phase = .ended(.verifiedAudioVideoEnd)
        let acceptedReturn = try XCTUnwrap(player.onHeadphoneResume)
        for intermediate in [PlaybackPhase.loading, .buffering] {
            disconnect()
            var snap = PlaybackSnapshot()
            snap.phase = .paused
            player.emit(snap)
            acceptedReturn()
            snap.phase = intermediate
            player.emit(snap)
            snap.phase = .playing
            player.emit(snap)
            player.emit(ended)
            XCTAssertEqual(session.nextVideo?.id, "second", "Resuming before readiness must restore autoplay")
        }

        disconnect()
        player.emit(ended)
        XCTAssertNil(session.nextVideo, "A queued EOF must not override a route pause")

        state.resumePlayback()
        player.emit(ended)
        XCTAssertEqual(session.nextVideo?.id, "second")
        disconnect()
        player.emit(ended)
        XCTAssertNil(session.nextVideo, "A disconnect at EOF must cancel the countdown")

        state.playNextInQueue()
        XCTAssertTrue(state.isResolvingPlayback)
        disconnect()
        acceptedReturn()
        await eventually { player.starts.count == 2 }
        XCTAssertEqual(player.starts.count, 2)
        XCTAssertTrue(player.startedPaused)
        XCTAssertTrue(player.paused, "Auto-next must not start on the TV speakers after a disconnect")

        player.duringLoad = disconnect
        state.retryPlayback()
        await eventually { player.starts.count == 3 }
        XCTAssertEqual(player.starts.count, 3)
        XCTAssertTrue(player.startedPaused, "Loss during adoption must win before the engine requests playback")
        player.duringLoad = nil
        state.retryPlayback()
        await eventually { player.starts.count == 4 }
        XCTAssertEqual(player.starts.count, 4)
        XCTAssertFalse(player.paused, "An explicit retry starts a fresh attempt")
    }

    func testReplacingAnUnplayedSessionDoesNotReportItsStartingPoint() async {
        let sink = GatedSink()
        let progress = WatchProgressEngine(localStore: LocalDeviceProgressStore(), remoteSink: sink)
        let first = YouTubeVideo(id: "first", title: "First", channelTitle: "", durationSeconds: 600)
        let next = YouTubeVideo(id: "next", title: "Next", channelTitle: "", durationSeconds: 600)
        await progress.markWatchedLocally(accountID: "guest", video: first)
        await progress.beginSession(accountID: "guest", video: first, startPosition: 40, duration: 600,
                                    discardIfUnplayed: true)
        await progress.moveSessionStart(to: 80)
        await progress.beginSession(accountID: "guest", video: next, startPosition: 0, duration: 600,
                                    discardIfUnplayed: true)
        await progress.tick(position: 10, duration: 600)
        await progress.endSession(position: 15, duration: 600, reason: "exit")
        XCTAssertEqual(sink.events.map(\.videoID), [next.id, next.id])
        let saved = await progress.resumeRecord(accountID: "guest", videoID: first.id)
        XCTAssertNotNil(saved?.markedWatchedAt)
    }

    @MainActor
    func testPlaybackAndEndWithoutADisplayedFrameLeaveManualMarksAlone() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        let player = HandoffPlayer()
        let state = AppState(defaults: defaults, playbackEngine: player, streamResolver: FoundAtOnce())
        let sink = GatedSink()
        await state.progressEngine.setRemoteSink(sink)
        let video = YouTubeVideo(id: UUID().uuidString, title: "Offscreen", channelTitle: "", durationSeconds: 600)
        await state.markWatched(state.videoActions(for: video))
        state.startPlayback(video: video)
        await eventually { player.starts.count == 1 }
        XCTAssertEqual(player.starts.count, 1)
        var snap = PlaybackSnapshot()
        snap.durationSeconds = 600
        snap.positionSeconds = 12
        snap.phase = .playing
        player.emit(snap)
        snap.phase = .ended(.verifiedAudioVideoEnd)
        player.emit(snap)
        state.exitPlayback()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(state.lastFirstFrameMs)
        XCTAssertTrue(sink.events.isEmpty)
        let saved = await state.progressEngine.resumeRecord(accountID: "guest", videoID: video.id)
        XCTAssertNotNil(saved?.markedWatchedAt)
    }

    /// A phone's seek that comes while the previous session is closing is where the new video
    /// starts, and where its watching starts: begun at 0:00 and started at 0:48, the first report
    /// said 0:00 to 0:48 had been watched.
    @MainActor
    func testASeekThatComesWhileAVideoStartsIsWhereItsWatchingStarts() async throws {
        let suite = "watch-handoff-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "sponsorblock_enabled")
        let player = HandoffPlayer()
        let state = AppState(
            defaults: defaults,
            playbackEngine: player,
            streamResolver: FoundAtOnce()
        )
        let sink = GatedSink()
        await state.progressEngine.setRemoteSink(sink)
        func playing(at position: Double) -> PlaybackSnapshot {
            var snapshot = PlaybackSnapshot()
            snapshot.phase = .playing
            snapshot.positionSeconds = position
            snapshot.durationSeconds = 600
            return snapshot
        }

        state.startPlayback(video: YouTubeVideo(id: "vid_1", title: "First", channelTitle: "A Channel", durationSeconds: 600))
        state.handleLoungeCommand(.pause)
        state.handleLoungeCommand(.play)
        await eventually { player.starts.count == 1 }
        XCTAssertFalse(player.paused, "Play supersedes Pause while resolving")
        player.onFirstFrame?(10)
        player.emit(playing(at: 10))
        await eventually { sink.events.count == 1 }

        // The next video's session waits for the report of the first one's last stretch.
        sink.hold()
        state.startPlayback(video: YouTubeVideo(id: "vid_2", title: "Second", channelTitle: "A Channel", durationSeconds: 600))
        await eventually { sink.waiting == 1 }
        state.handleLoungeCommand(.seekTo(seconds: 48))
        state.handleLoungeCommand(.pause)
        sink.release()
        await eventually { player.starts.count == 2 }
        XCTAssertEqual(player.starts.last, 48, "The video starts where the phone asked")
        XCTAssertTrue(player.paused, "Pause survives the replacement stream loading")

        state.handleLoungeCommand(.play)
        player.emit(playing(at: 53))
        player.onFirstFrame?(10)
        await eventually { sink.events.contains { $0.videoID == "vid_2" } }
        let stretch = try XCTUnwrap(sink.events.first { $0.videoID == "vid_2" })
        XCTAssertEqual(stretch.segmentStartSeconds, 48, "Nothing before the place it started at was watched")
        XCTAssertEqual(stretch.segmentEndSeconds, 53)
        state.exitPlayback()
    }
}

/// Takes the progress engine's reports, and can hold them as a slow network does.
final class GatedSink: AccountWatchProgressSink, @unchecked Sendable {
    let syncStatus: WatchProgressSyncStatus = .unsupportedByOfficialYouTubeAPI
    private let lock = NSLock()
    private var isHolding = false
    private var taken: [WatchProgressCheckpointEvent] = []
    private var held = 0

    var events: [WatchProgressCheckpointEvent] { lock.withLock { taken } }
    var waiting: Int { lock.withLock { held } }
    func hold() { lock.withLock { isHolding = true } }
    func release() { lock.withLock { isHolding = false } }

    func report(_ event: WatchProgressCheckpointEvent) async throws {
        lock.withLock { held += 1 }
        while lock.withLock({ isHolding }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        lock.withLock {
            held -= 1
            taken.append(event)
        }
    }

    func fetchAccountProgress(accountID: String) async throws -> [WatchProgressRecord] { [] }
}

/// Finds every video's stream at once.
private struct FoundAtOnce: StreamResolver {
    func resolve(videoID: String, preferredMaxHeight: Int) async throws -> ResolvedStream {
        ResolvedStream(
            videoID: videoID,
            title: videoID,
            durationSeconds: 600,
            primaryFormat: PlaybackFormat(id: "f", url: URL(string: "https://example.invalid/\(videoID).mp4")!, mimeType: "video/mp4", height: 720, videoCodec: "avc1"),
            resolverEngine: "test"
        )
    }

    func invalidateCache(videoID: String?) async {}
}

/// A player that plays nothing and says where it was asked to start.
@MainActor
final class HandoffPlayer: PlaybackEngine {
    var snapshot = PlaybackSnapshot()
    var onSnapshotChange: ((PlaybackSnapshot) -> Void)?
    var onFirstFrame: ((Int) -> Void)?
    var onDidSeek: ((Double) -> Void)?
    var onHeadphoneResume: (() -> Void)?
    func setLoudness(_ loudness: AudioLoudness, gliding: Bool) {}
    let playingLoudness: AudioLoudness.Track? = nil
    let hasSpareBuffer = false
    let limitsPeaks = false
    private(set) var starts: [Double] = []
    private(set) var loadedURLs: [URL] = []

    func emit(_ snap: PlaybackSnapshot) {
        snapshot = snap
        onSnapshotChange?(snap)
    }

    var duringLoad: (() -> Void)?
    private(set) var startedPaused = false
    func load(url: URL, headers: [String: String], startPosition: Double, title: String, channel: String,
              qualityLabel: String, asset: AVURLAsset?, shouldStartPaused: () -> Bool) {
        duringLoad?()
        startedPaused = shouldStartPaused()
        paused = startedPaused
        starts.append(startPosition)
        loadedURLs.append(url)
    }
    private(set) var paused = false
    func play() { paused = false }
    func pause() { paused = true }
    func togglePlayPause() {}
    func seek(to seconds: Double) {}
    func setRate(_ rate: Float) {}
    func setSidecarCaptionTracks(_ tracks: [CaptionTrack]) {}
    func selectCaptionTrack(id: String?) {}
    func selectAudioTrack(id: String?) {}
    private(set) var selectedQualities: [String?] = []
    func selectQuality(label: String?, shouldStartPaused: () -> Bool) { selectedQualities.append(label) }
    private(set) var stops = 0
    func stop() { stops += 1 }
    func makePlayerView() -> PlatformView { PlatformView() }
}

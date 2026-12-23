import Foundation
import YouTubeTVKit

/// What the account's last video came to at YouTube, for the line in Settings.
public enum WatchHistoryReportStatus: Equatable, Sendable {
    /// Signed in, and nothing has played since the app started.
    case nothingPlayedYet
    /// YouTube took the last report.
    case reported
    /// YouTube's answer for the last video carried nothing to credit a watch by.
    case noTracking
    /// The last report did not reach YouTube, or YouTube refused it.
    case failed
}

/// The calls to YouTube the sink makes, so a test can stand in for YouTube. Each names the
/// account it is for: YouTube is asked and told as that account or not at all.
public struct WatchHistoryYouTube: Sendable {
    public var tracking: @Sendable (_ videoID: String, _ accountID: String) async throws -> YouTubeTVWatchTracking?
    public var send: @Sendable (YouTubeTVWatchPing, _ accountID: String) async throws -> Void

    public init(
        tracking: @escaping @Sendable (_ videoID: String, _ accountID: String) async throws -> YouTubeTVWatchTracking?,
        send: @escaping @Sendable (YouTubeTVWatchPing, _ accountID: String) async throws -> Void
    ) {
        self.tracking = tracking
        self.send = send
    }

    public init(_ client: any YouTubeTVWatchReporting) {
        self.init(
            tracking: { try await client.watchTracking(videoID: $0, accountID: $1) },
            send: { try await client.report($0, accountID: $1) }
        )
    }
}

/// Reports what the signed-in account watches to its YouTube watch history, the way YouTube's TV
/// clients do: a `started` report when a video first plays, which makes the history entry, then a
/// `watched` report for each stretch the progress engine checkpoints (every 30 s of playing, a
/// pause, both ends of a seek, leaving the video, and its end). YouTube keeps the place the last
/// report reached, which is the video's progress bar and resume point on every device.
///
/// The sink reports for one account at a time, the one `accountChanged(to:)` last named. A
/// checkpoint of any other viewer is not taken, and a change of account drops everything still
/// waiting, so nothing one account watched is ever asked or told as another.
///
/// Reports go one at a time in the order the checkpoints came, and never hold up playback:
/// `report` returns at once. At most `pendingLimit` checkpoints wait, and stretches that follow
/// on from each other wait as one. A report that fails makes way for a newer one; the newest
/// place is kept and sent again with the next checkpoint or on `retry()`. When YouTube says it is
/// being asked too often, the sink waits longer each time before it sends again.
public actor YouTubeWatchHistorySink: AccountWatchProgressSink {
    public nonisolated let syncStatus: WatchProgressSyncStatus = .reportsToYouTubeAccount
    /// A video still playing this long after its `started` report gets a new one, as SmartTube sends.
    public static let startedReportLifetime: TimeInterval = 30 * 60
    /// The most checkpoints that wait to be sent. Past it the oldest is dropped.
    public static let pendingLimit = 8
    /// How long to wait after YouTube throttles a report, by how many times in a row it has.
    public static let throttleDelays: [TimeInterval] = [5, 15, 60, 300]

    private let youTube: WatchHistoryYouTube
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let onReported: @Sendable (WatchProgressCheckpointEvent, _ at: Date) async -> Void
    private let onStatus: @Sendable (WatchHistoryReportStatus, _ accountID: String) async -> Void

    /// One playing of a video: the engine's session.
    private struct Playing {
        let nonce: String
        var tracking = Tracking.notAsked
        var startedReportAt: Date?
        /// The end has been reported; leaving the finished video says nothing more.
        var endReported = false
        /// The stretch the last report carried, as sent. One that repeats it, or that has not
        /// moved from its end, as when a paused video is left, has nothing new to say.
        var reported: (from: Double, to: Double)?
    }

    private enum Tracking {
        case notAsked
        /// YouTube answered with nothing to credit a watch by; it is not asked again for this playing.
        case none
        case issued(YouTubeTVWatchTracking)
    }

    private enum Outcome {
        case done, failed, throttled
        /// The account changed while the report was out.
        case overtaken
    }

    private struct Overtaken: Error {}

    private var accountID: String?
    /// Counts the changes of account. Work started under an earlier count is not carried on.
    private var generation = 0
    private var pending: [WatchProgressCheckpointEvent] = []
    private var sending: Task<Void, Never>?
    private var throttled = 0
    /// The wait after a throttled report. A change of account ends it: the new account has not
    /// been throttled, and waited up to five minutes behind the old one's backoff.
    private var throttleWait: Task<Void, Never>?
    private var playing: Playing?

    /// `onReported` is told each checkpoint YouTube took and when; `onStatus` each change for
    /// Settings, with the account it is about.
    public init(
        youTube: WatchHistoryYouTube,
        accountID: String?,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
        onReported: @escaping @Sendable (WatchProgressCheckpointEvent, _ at: Date) async -> Void = { _, _ in },
        onStatus: @escaping @Sendable (WatchHistoryReportStatus, _ accountID: String) async -> Void = { _, _ in }
    ) {
        self.youTube = youTube
        self.accountID = accountID
        self.now = now
        self.sleep = sleep
        self.onReported = onReported
        self.onStatus = onStatus
    }

    /// The account in use changed: signed in, switched, or signed out (nil). What the account
    /// before it still had waiting is dropped, also when the same account signs in again.
    public func accountChanged(to accountID: String?) {
        generation += 1
        self.accountID = accountID
        pending = []
        playing = nil
        throttled = 0
        throttleWait?.cancel()
    }

    public func report(_ event: WatchProgressCheckpointEvent) async throws {
        guard event.accountID == accountID else { return }
        add(event)
        sendPending()
    }

    /// Sends what is still waiting, for when the app comes back to the foreground: the report
    /// made as it left may not have gone out.
    public func retry() {
        sendPending()
    }

    /// YouTube lists no places to read back; they arrive on its pages' cards.
    public func fetchAccountProgress(accountID: String) async throws -> [WatchProgressRecord] {
        []
    }

    /// Returns once nothing more is being sent: every checkpoint handed over so far has gone
    /// out, was dropped, or waits for the next one.
    public func settle() async {
        while let sending {
            await sending.value
        }
    }

    // MARK: - Waiting checkpoints

    /// The place, as the report carries it: thousandths of a second.
    private static func wire(_ seconds: Double) -> Double {
        (seconds * 1000).rounded() / 1000
    }

    /// Two stretches of the same playing, the second starting where the first ends, as one.
    private static func joined(_ first: WatchProgressCheckpointEvent, _ second: WatchProgressCheckpointEvent) -> WatchProgressCheckpointEvent? {
        guard first.sessionNonce == second.sessionNonce, !first.isFinal, !second.isFinal,
              wire(first.segmentEndSeconds) == wire(second.segmentStartSeconds) else { return nil }
        return WatchProgressCheckpointEvent(
            accountID: second.accountID,
            videoID: second.videoID,
            sessionNonce: second.sessionNonce,
            segmentStartSeconds: first.segmentStartSeconds,
            segmentEndSeconds: second.segmentEndSeconds,
            durationSeconds: second.durationSeconds,
            isFinal: false,
            reason: second.reason,
            savedAt: second.savedAt
        )
    }

    private func add(_ event: WatchProgressCheckpointEvent) {
        if let last = pending.last, let both = Self.joined(last, event) {
            pending[pending.count - 1] = both
        } else {
            pending.append(event)
        }
        if pending.count > Self.pendingLimit {
            pending.removeFirst(pending.count - Self.pendingLimit)
        }
    }

    /// Puts a checkpoint that was not sent back at the head of the line.
    private func putBack(_ event: WatchProgressCheckpointEvent) {
        if let next = pending.first, let both = Self.joined(event, next) {
            pending[0] = both
        } else if pending.count < Self.pendingLimit {
            pending.insert(event, at: 0)
        }
    }

    private func sendPending() {
        guard sending == nil, !pending.isEmpty else { return }
        sending = Task { await self.sendWaiting() }
    }

    private func sendWaiting() async {
        defer { sending = nil }
        while !pending.isEmpty {
            let generation = generation
            let event = pending.removeFirst()
            switch await send(event, generation: generation) {
            case .done:
                throttled = 0
            case .overtaken:
                // What waits now is the new account's.
                continue
            case .failed:
                guard let next = pending.first else {
                    // The newest place: kept for the next checkpoint or `retry()`.
                    pending = [event]
                    return
                }
                // A newer place is waiting and goes next, with this stretch when it follows on.
                if let both = Self.joined(event, next) {
                    pending[0] = both
                }
            case .throttled:
                putBack(event)
                let delay = Self.throttleDelays[min(throttled, Self.throttleDelays.count - 1)]
                throttled += 1
                let sleep = self.sleep
                let wait = Task { await sleep(delay) }
                throttleWait = wait
                await wait.value
                throttleWait = nil
            }
        }
    }

    // MARK: - One checkpoint

    private func send(_ event: WatchProgressCheckpointEvent, generation: Int) async -> Outcome {
        var current = playing.flatMap { $0.nonce == event.sessionNonce ? $0 : nil } ?? Playing(nonce: event.sessionNonce)
        let account = event.accountID
        if case .notAsked = current.tracking {
            do {
                let issued = try await youTube.tracking(event.videoID, account)
                guard generation == self.generation else { return .overtaken }
                current.tracking = issued.map(Tracking.issued) ?? .none
                playing = current
            } catch {
                // Not answered: the checkpoint asks again when it is next sent.
                guard generation == self.generation else { return .overtaken }
                await onStatus(.failed, account)
                return Self.isThrottling(error) ? .throttled : .failed
            }
        }
        guard case .issued(let tracking) = current.tracking else {
            await onStatus(.noTracking, account)
            return .done
        }

        /// Sends one report. The playing's state is kept after each, so a checkpoint sent again
        /// does not repeat the reports that went through.
        func deliver(_ kind: YouTubeTVWatchPing.Kind, final: Bool = false) async throws {
            try await youTube.send(YouTubeTVWatchPing(
                tracking: tracking,
                playbackNonce: event.sessionNonce,
                durationSeconds: event.durationSeconds,
                kind: kind,
                isFinal: final
            ), account)
            guard generation == self.generation else { throw Overtaken() }
        }
        do {
            let to = Self.wire(event.segmentEndSeconds)
            // A stretch never runs backwards: a seek can land a hair before the place it aimed at.
            let from = min(Self.wire(event.segmentStartSeconds), to)
            if event.isFinal {
                if !current.endReported {
                    // Watched to the end: YouTube's clients mark that with a pair of final reports.
                    let end = Self.wire(event.durationSeconds)
                    try await deliver(.started(atSeconds: end), final: true)
                    try await deliver(.watched(fromSeconds: end, toSeconds: end), final: true)
                    current.endReported = true
                    current.reported = (end, end)
                    playing = current
                }
            } else {
                // A place short of the end after it was reported: the viewer went back, and the
                // video can be watched to its end again.
                current.endReported = false
                playing = current
                let known = current.reported.map { $0 == (from, to) || (from == to && to == $0.to) } ?? false
                if !known {
                    if current.startedReportAt.map({ now().timeIntervalSince($0) >= Self.startedReportLifetime }) ?? true {
                        // YouTube ignores `watched` reports until a `started` one has gone through.
                        try await deliver(.started(atSeconds: from))
                        current.startedReportAt = now()
                        playing = current
                    }
                    try await deliver(.watched(fromSeconds: from, toSeconds: to))
                    current.reported = (from, to)
                    playing = current
                }
            }
            await onReported(event, now())
            guard generation == self.generation else { return .overtaken }
            await onStatus(.reported, account)
            return .done
        } catch is Overtaken {
            return .overtaken
        } catch {
            guard generation == self.generation else { return .overtaken }
            await onStatus(.failed, account)
            return Self.isThrottling(error) ? .throttled : .failed
        }
    }

    /// YouTube answered that it is being asked too often.
    private static func isThrottling(_ error: Error) -> Bool {
        if case YouTubeTVError.requestFailed(let statusCode, _) = error {
            return statusCode == 429
        }
        return false
    }
}

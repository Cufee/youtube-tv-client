import Foundation

// MARK: - Remote Watch Progress Sink Seam

public enum WatchProgressSyncStatus: Equatable, Sendable {
    /// YouTube Data API v3 does not expose an official endpoint to read or write watch progress.
    /// We state this transparently rather than faking account sync with local bookmarks.
    case unsupportedByOfficialYouTubeAPI
    case verifiedRemoteSyncActive(endpointDescription: String)
    /// What the account watches is reported to its YouTube watch history, as YouTube's own apps
    /// report it. YouTube gives the places reached back on its pages, not as a list of records.
    case reportsToYouTubeAccount
}

public struct WatchProgressCheckpointEvent: Equatable, Codable, Sendable {
    public let accountID: String
    public let videoID: String
    public let sessionNonce: String
    public let segmentStartSeconds: Double
    public let segmentEndSeconds: Double
    public let durationSeconds: Double
    public let isFinal: Bool
    public let reason: String // "start", "periodic", "pause", "seek", "exit", "ended"
    /// When the place was saved on this device, which names the saved place the report is of.
    public let savedAt: Date?

    public init(
        accountID: String,
        videoID: String,
        sessionNonce: String,
        segmentStartSeconds: Double,
        segmentEndSeconds: Double,
        durationSeconds: Double,
        isFinal: Bool,
        reason: String,
        savedAt: Date? = nil
    ) {
        self.accountID = accountID
        self.videoID = videoID
        self.sessionNonce = sessionNonce
        self.segmentStartSeconds = segmentStartSeconds
        self.segmentEndSeconds = segmentEndSeconds
        self.durationSeconds = durationSeconds
        self.isFinal = isFinal
        self.reason = reason
        self.savedAt = savedAt
    }
}

/// Pluggable remote account progress sink.
/// Production under strict official YouTube APIs uses `UnsupportedOfficialYouTubeProgressSink`
/// until/unless an approved YouTube-side sync mechanism is chosen.
/// Deterministic tests use `HTTPAccountWatchProgressSink` (or an in-memory spy) to prove
/// pause, seek, exit, relaunch, account isolation, and cross-device resume behavior.
public protocol AccountWatchProgressSink: Sendable {
    var syncStatus: WatchProgressSyncStatus { get }
    func report(_ event: WatchProgressCheckpointEvent) async throws
    func fetchAccountProgress(accountID: String) async throws -> [WatchProgressRecord]
}

public struct UnsupportedOfficialYouTubeProgressSink: AccountWatchProgressSink {
    public let syncStatus: WatchProgressSyncStatus = .unsupportedByOfficialYouTubeAPI
    public init() {}

    public func report(_ event: WatchProgressCheckpointEvent) async throws {
        // Deliberate no-op: YouTube Data API v3 provides no public write endpoint for Watch History.
    }

    public func fetchAccountProgress(accountID: String) async throws -> [WatchProgressRecord] {
        []
    }
}

/// Fixture / test HTTP sink verifying end-to-end cross-device resume and multi-account isolation
/// against a remote server (distinct from live YouTube account evidence).
public actor HTTPAccountWatchProgressSink: AccountWatchProgressSink {
    public nonisolated let syncStatus: WatchProgressSyncStatus
    private let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
        self.syncStatus = .verifiedRemoteSyncActive(endpointDescription: baseURL.absoluteString)
    }

    public func report(_ event: WatchProgressCheckpointEvent) async throws {
        let base = baseURL.absoluteString.hasSuffix("/") ? baseURL : baseURL.appendingPathComponent("")
        guard let url = URL(string: "v1/test-progress", relativeTo: base) else { return }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(event)
        let (_, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw URLError(.badServerResponse)
        }
    }

    public func fetchAccountProgress(accountID: String) async throws -> [WatchProgressRecord] {
        let base = baseURL.absoluteString.hasSuffix("/") ? baseURL : baseURL.appendingPathComponent("")
        guard var comps = URLComponents(url: URL(string: "v1/test-progress", relativeTo: base)!, resolvingAgainstBaseURL: true) else {
            return []
        }
        comps.queryItems = [URLQueryItem(name: "accountId", value: accountID)]
        guard let url = comps.url else { return [] }
        let (data, response) = try await session.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([WatchProgressRecord].self, from: data)) ?? []
    }
}

// MARK: - Local Device Progress Store (strictly per-account isolated & clearly labeled local-only)

public actor LocalDeviceProgressStore {
    private let fileURL: URL?
    private var recordsByAccount: [String: [String: WatchProgressRecord]] = [:]
    /// The places YouTube's pages have shown each account, kept beside the places saved here:
    /// the two are weighed against each other (`ResumePoint`).
    private var accountPlacesByAccount: [String: AccountPlaces] = [:]

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let decoded = try? decoder.decode([String: [String: WatchProgressRecord]].self, from: data) {
                // Videos cast from a phone were once saved with their ID as the title.
                self.recordsByAccount = decoded.mapValues { records in
                    records.mapValues { record in
                        var record = record
                        if record.title == record.videoID {
                            record.title = ""
                            record.channelTitle = ""
                        }
                        // An episode's title was once saved after its channel's name too.
                        for joint in [" • ", " and "] where !record.title.isEmpty && record.channelTitle.hasSuffix(joint + record.title) {
                            record.channelTitle.removeLast((joint + record.title).count)
                        }
                        return record
                    }
                }
            }
        }
        if let url = Self.accountPlacesURL(beside: fileURL), let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: AccountPlaces].self, from: data) {
            self.accountPlacesByAccount = decoded
        }
    }

    private static func accountPlacesURL(beside fileURL: URL?) -> URL? {
        fileURL.map { $0.deletingLastPathComponent().appendingPathComponent("account-places-" + $0.lastPathComponent) }
    }

    public func accountPlaces(accountID: String) -> AccountPlaces {
        accountPlacesByAccount[accountID] ?? AccountPlaces()
    }

    public func saveAccountPlaces(_ places: AccountPlaces, accountID: String) {
        guard accountPlacesByAccount[accountID] != places else { return }
        accountPlacesByAccount[accountID] = places
        persistAccountPlaces()
    }

    private func persistAccountPlaces() {
        guard let url = Self.accountPlacesURL(beside: fileURL),
              let data = try? JSONEncoder().encode(accountPlacesByAccount) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public static func defaultFileURL() -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        // The simulator can run tests and ordinary viewing under the same app identifier.
        if ProcessInfo.isTestRun {
            return dir.appendingPathComponent("youtubetv-fixture-progress.json")
        }
        #if os(macOS)
        let bundle = Bundle.main.bundleIdentifier ?? "YouTubeTV"
        return dir.appendingPathComponent(bundle + "-local-progress.json")
        #else
        return dir.appendingPathComponent("youtubetv-local-progress.json")
        #endif
    }

    public func save(_ record: WatchProgressRecord) {
        var bucket = recordsByAccount[record.accountID] ?? [:]
        bucket[record.videoID] = record
        recordsByAccount[record.accountID] = bucket
        persist()
    }

    fileprivate func name(accountID: String, video: YouTubeVideo) {
        guard var saved = recordsByAccount[accountID]?[video.id], saved.needsNames else { return }
        saved.title = video.title
        // A paid episode's card lists its facts there, which would have it asked for again at every launch.
        saved.channelTitle = video.channelTitle.components(separatedBy: " • ")[0]
        if !video.channelID.isEmpty { saved.channelID = video.channelID }
        save(saved)
    }

    /// Keep the last actual position. Reading and replacing it in one store operation
    /// prevents a delayed read from restoring a place cleared on sign-out.
    fileprivate func markWatched(accountID: String, video: YouTubeVideo, now: Date) -> Bool {
        let previous = recordsByAccount[accountID]?[video.id]
        if let previous, previous.updatedAt > now { return false }
        let marked = WatchProgressRecord(
            accountID: accountID, videoID: video.id, title: video.title, channelTitle: video.channelTitle,
            channelID: video.channelID.isEmpty ? previous?.channelID : video.channelID,
            thumbnailURL: video.thumbnailURL ?? previous?.thumbnailURL,
            positionSeconds: previous?.positionSeconds ?? 0,
            durationSeconds: video.durationSeconds > 0 ? video.durationSeconds : previous?.durationSeconds ?? 0,
            isCompleted: true, updatedAt: now, origin: .localDeviceOnly, markedWatchedAt: now
        )
        recordsByAccount[accountID, default: [:]][video.id] = marked
        guard persist() else {
            recordsByAccount[accountID]?[video.id] = previous
            return false
        }
        return true
    }

    public func progress(accountID: String, videoID: String) -> WatchProgressRecord? {
        recordsByAccount[accountID]?[videoID]
    }

    public func list(accountID: String) -> [WatchProgressRecord] {
        let list = Array((recordsByAccount[accountID] ?? [:]).values)
        return list.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Marks the saved place as one the account's YouTube history has too, since `reportedAt`.
    /// The place is named by when it was saved: one saved since, which YouTube has not been
    /// told, is left as it is, also when it is the same second of the video.
    public func markReported(accountID: String, videoID: String, savedAt: Date, reportedAt: Date) {
        guard let saved = recordsByAccount[accountID]?[videoID],
              saved.updatedAt == savedAt, saved.reportedAt == nil, saved.markedWatchedAt == nil else { return }
        save(WatchProgressRecord(
            accountID: saved.accountID,
            videoID: saved.videoID,
            title: saved.title,
            channelTitle: saved.channelTitle,
            channelID: saved.channelID,
            thumbnailURL: saved.thumbnailURL,
            positionSeconds: saved.positionSeconds,
            durationSeconds: saved.durationSeconds,
            isCompleted: saved.isCompleted,
            updatedAt: saved.updatedAt,
            origin: .verifiedRemoteAccount,
            reportedAt: reportedAt
        ))
    }

    public func clearAccount(_ accountID: String) {
        recordsByAccount.removeValue(forKey: accountID)
        persist()
        if accountPlacesByAccount.removeValue(forKey: accountID) != nil { persistAccountPlaces() }
    }

    public func clearAll() {
        recordsByAccount.removeAll()
        persist()
        accountPlacesByAccount.removeAll()
        persistAccountPlaces()
    }

    @discardableResult
    private func persist() -> Bool {
        guard let fileURL else { return true }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try encoder.encode(recordsByAccount).write(to: fileURL, options: .atomic)
            return true
        } catch { return false }
    }
}

// MARK: - Watch Progress Engine

/// Manages playback session watch progress:
/// - Periodic 30 s checkpoints during playback
/// - Synchronous segment claim before network awaits (prevents duplicate overlapping reports)
/// - CPN/video-switch guard across seek/exit awaits (prevents stale flushes overwriting a new video)
/// - Near-end completion (≥95%) and rewatch reset on seeking back below completion threshold
/// - Strict per-account scoping so Account A's progress never appears under Account B
public actor WatchProgressEngine {
    public static let checkpointIntervalSeconds: TimeInterval = 30
    public static let completionFractionThreshold: Double = 0.95

    private let localStore: LocalDeviceProgressStore
    private var remoteSink: AccountWatchProgressSink

    private struct ActiveSession {
        let accountID: String
        var video: YouTubeVideo
        let nonce: String
        var segmentStart: Double
        var lastPosition: Double
        var duration: Double
        var didReportFinal: Bool
        var lastCheckpointAt: Date?
        let discardIfUnplayed: Bool
        /// A seek has been recorded and the player has not said where it landed. Until it has,
        /// the place the player gives is the one asked for, and nothing has played from it.
        var awaitingSeekLanding = false
        var seekGeneration = 0
    }

    private var active: ActiveSession?

    public init(
        localStore: LocalDeviceProgressStore = LocalDeviceProgressStore(fileURL: LocalDeviceProgressStore.defaultFileURL()),
        remoteSink: AccountWatchProgressSink = UnsupportedOfficialYouTubeProgressSink()
    ) {
        self.localStore = localStore
        self.remoteSink = remoteSink
    }

    public func setRemoteSink(_ sink: AccountWatchProgressSink) {
        self.remoteSink = sink
    }

    public func syncStatus() -> WatchProgressSyncStatus {
        remoteSink.syncStatus
    }

    /// Explicit completion on this device never starts a session or sends a watch report.
    @discardableResult
    public func markWatchedLocally(accountID: String, video: YouTubeVideo, now: Date = Date()) async -> Bool {
        guard !accountID.isEmpty, !video.id.isEmpty, !video.isLive, !video.isUpcoming,
              video.durationSeconds.isFinite, video.durationSeconds >= 0,
              active?.accountID != accountID || active?.video.id != video.id else { return false }
        return await localStore.markWatched(accountID: accountID, video: video, now: now)
    }

    /// YouTube took the report of this place at `reportedAt`, so the saved place is the
    /// account's too.
    public func markReported(_ event: WatchProgressCheckpointEvent, at reportedAt: Date = Date()) async {
        guard let savedAt = event.savedAt else { return }
        await localStore.markReported(accountID: event.accountID, videoID: event.videoID, savedAt: savedAt, reportedAt: reportedAt)
    }

    /// Starts tracking a new video session. Atomically flushes any previous active session first.
    /// Gives a place saved without its names the title and channel of its video.
    public func nameSavedVideo(_ video: YouTubeVideo, accountID: String) async {
        await localStore.name(accountID: accountID, video: video)
    }

    /// Gives the video being watched its title and channel once they are known: one opened by
    /// a link starts with only its ID. The places saved from then on carry them.
    public func nameSessionVideo(_ video: YouTubeVideo) {
        guard active?.video.id == video.id else { return }
        active?.video = video
    }

    public func beginSession(
        accountID: String,
        video: YouTubeVideo,
        startPosition: Double,
        duration: Double,
        now: Date = Date(),
        discardIfUnplayed: Bool = false
    ) async {
        if let previous = active {
            await flushSession(previous, at: previous.lastPosition, reason: "transition", now: now)
        }
        let clampedDur = max(duration, video.durationSeconds)
        let clampedStart = max(0, min(clampedDur > 0 ? clampedDur : startPosition, startPosition))
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        active = ActiveSession(
            accountID: accountID,
            video: video,
            nonce: String(nonce),
            segmentStart: clampedStart,
            lastPosition: clampedStart,
            duration: clampedDur,
            didReportFinal: false,
            lastCheckpointAt: nil,
            discardIfUnplayed: discardIfUnplayed
        )
    }

    /// The session just begun starts at `position` after all: a seek came while it was being
    /// begun, before anything played. The stretch from the place it was begun at to there was
    /// not watched, and nothing is reported for it.
    public func moveSessionStart(to position: Double) {
        guard var session = active, session.lastCheckpointAt == nil, !session.didReportFinal else { return }
        let moved = max(0, session.duration > 0 ? min(session.duration, position) : position)
        session.segmentStart = moved
        session.lastPosition = moved
        active = session
    }

    /// Called by the player's periodic time observer; throttled to 30 s except near-end completion.
    /// While the player seeks (`isSeeking`), the place it gives is the one it was asked for, not
    /// one it has played to: two presses of Right on a 20 s clip gave 19 s that way, and the clip
    /// was marked watched with 3 s played.
    public func tick(position: Double, duration: Double, isSeeking: Bool = false, now: Date = Date()) async {
        guard !isSeeking else { return }
        guard var session = active, duration > 0 else { return }
        session.duration = duration
        session.lastPosition = max(0, min(duration, position))
        active = session

        // Played into the last part of the video. A seek that landed there has not yet.
        let isFinal = Self.isCompleted(position: session.lastPosition, duration: duration)
            && session.lastPosition > session.segmentStart
        if !isFinal, let last = session.lastCheckpointAt,
           now.timeIntervalSince(last) < Self.checkpointIntervalSeconds {
            return
        }
        await checkpoint(position: session.lastPosition, duration: duration, reason: isFinal ? "ended" : "periodic", now: now)
    }

    /// Flush before pausing.
    public func recordPause(position: Double, duration: Double, now: Date = Date()) async {
        await checkpoint(position: position, duration: duration, reason: "pause", now: now)
    }

    /// Flushes watched segment before a seek, then resets the next segment start to the target position.
    /// Re-opens tracking if the user seeks backward out of the completed tail (rewatch).
    public func recordSeek(
        from currentPosition: Double,
        to targetPosition: Double,
        duration: Double,
        now: Date = Date()
    ) async {
        guard let session = active, duration > 0 else { return }
        let localNonce = session.nonce
        let clampedTarget = max(0, min(duration, targetPosition))

        if session.didReportFinal {
            if !Self.isCompleted(position: clampedTarget, duration: duration) {
                var reopened = session
                reopened.didReportFinal = false
                reopened.segmentStart = clampedTarget
                reopened.lastPosition = clampedTarget
                reopened.lastCheckpointAt = nil
                reopened.awaitingSeekLanding = true
                reopened.seekGeneration += 1
                active = reopened
                await saveAndReport(session: reopened, segStart: clampedTarget, position: clampedTarget, isFinal: false, reason: "seek", now: now)
            }
            return
        }

        // The stretch played up to the seek. After a seek the player has not landed from,
        // `currentPosition` is that seek's target, and nothing has played since.
        var played: (from: Double, to: Double, isFinal: Bool)?
        if currentPosition > 0, !session.awaitingSeekLanding {
            let to = max(0, min(duration, currentPosition))
            let from = min(session.segmentStart, to)
            played = (from, to, Self.isCompleted(position: to, duration: duration) && to > from)
        }

        // The next stretch is claimed from the target before anything is waited for: a tick, a
        // pause or the exit that comes meanwhile then counts from there, not across the seek.
        var current = session
        current.duration = duration
        current.segmentStart = clampedTarget
        current.lastPosition = clampedTarget
        current.lastCheckpointAt = nil
        current.awaitingSeekLanding = true
        current.seekGeneration += 1
        if played?.isFinal == true { current.didReportFinal = true }
        active = current

        if let played {
            await saveAndReport(session: current, segStart: played.from, position: played.to, isFinal: played.isFinal, reason: "seek", now: now)
            // Undo or another seek can replace the destination while the first report waits.
            guard active?.nonce == localNonce, active?.seekGeneration == current.seekGeneration else { return }
        }

        // Also record the seek destination immediately so pause+seek+exit+relaunch resumes at target!
        // Landing near the end is not watching to it: only playing on from there, or the end
        // itself, finishes the video.
        await saveAndReport(session: current, segStart: clampedTarget, position: clampedTarget, isFinal: false, reason: "seek", now: now)
    }

    /// The player has landed from the seek last recorded, at `position`: the stretch watched next
    /// starts there, which can be a little off the place asked for.
    public func recordSeekLanding(at position: Double, duration: Double) {
        guard var session = active, session.awaitingSeekLanding, duration > 0 else { return }
        let landed = max(0, min(duration, position))
        session.awaitingSeekLanding = false
        session.segmentStart = landed
        session.lastPosition = landed
        active = session
    }

    /// Flush on clean playback end or user exit, clearing active session.
    public func endSession(position: Double, duration: Double, reason: String, now: Date = Date()) async {
        guard let session = active else { return }
        active = nil
        let effectiveDuration = max(duration, session.duration)
        await flushSession(session, at: position, overrideDuration: effectiveDuration, reason: reason, now: now)
    }

    /// Resolves best resume position for a given account + video.
    /// Prefers verified remote account progress when available; otherwise uses account-scoped local device progress.
    public func resumeRecord(accountID: String, videoID: String) async -> WatchProgressRecord? {
        if case .verifiedRemoteSyncActive = remoteSink.syncStatus,
           let remoteRecords = try? await remoteSink.fetchAccountProgress(accountID: accountID),
           let remote = remoteRecords.first(where: { $0.videoID == videoID }) {
            return remote
        }
        return await localStore.progress(accountID: accountID, videoID: videoID)
    }

    /// Every place saved on this device for the account, finished videos included.
    public func savedPlaces(accountID: String) async -> [WatchProgressRecord] {
        await localStore.list(accountID: accountID)
    }

    /// The places YouTube's pages showed the account, as far as the device has kept them.
    public func accountPlaces(accountID: String) async -> AccountPlaces {
        await localStore.accountPlaces(accountID: accountID)
    }

    public func keepAccountPlaces(_ places: AccountPlaces, accountID: String) async {
        await localStore.saveAccountPlaces(places, accountID: accountID)
    }

    /// Lists Continue Watching items strictly for `accountID`.
    public func continueWatching(accountID: String) async -> [WatchProgressRecord] {
        var merged: [String: WatchProgressRecord] = [:]
        for local in await localStore.list(accountID: accountID) {
            merged[local.videoID] = local
        }
        if case .verifiedRemoteSyncActive = remoteSink.syncStatus,
           let remotes = try? await remoteSink.fetchAccountProgress(accountID: accountID) {
            for r in remotes {
                if let existing = merged[r.videoID], existing.updatedAt > r.updatedAt {
                    continue
                }
                merged[r.videoID] = r
            }
        }
        return merged.values
            .filter { !$0.isCompleted && $0.positionSeconds >= 5 }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    public func clearAccountProgress(accountID: String) async {
        if active?.accountID == accountID {
            active = nil
        }
        await localStore.clearAccount(accountID)
    }

    // MARK: - Internals

    private func checkpoint(position: Double, duration: Double, reason: String, now: Date) async {
        guard var session = active, duration > 0, !session.didReportFinal else { return }
        let clampedPos = max(0, min(duration, position))
        // A seek can land a hair before the place it aimed at: the stretch starts where it did.
        let segStart = min(session.segmentStart, clampedPos)
        let isFinal = Self.isCompleted(position: clampedPos, duration: duration) && clampedPos > segStart

        // Claim segment synchronously before awaiting network I/O.
        session.duration = duration
        session.lastPosition = clampedPos
        session.lastCheckpointAt = now
        if isFinal {
            session.didReportFinal = true
        } else {
            session.segmentStart = clampedPos
        }
        active = session

        await saveAndReport(session: session, segStart: segStart, position: clampedPos, isFinal: isFinal, reason: reason, now: now)
    }

    private func flushSession(
        _ session: ActiveSession,
        at position: Double,
        overrideDuration: Double? = nil,
        reason: String,
        now: Date
    ) async {
        // The player can be torn down during a retry or implicitly by beginSession.
        // Before display the app only moves the starting point. Neither teardown
        // should report that point or replace a saved place or manual completion.
        if session.discardIfUnplayed, session.lastCheckpointAt == nil,
           session.seekGeneration == 0, reason != "ended" { return }
        let dur = overrideDuration ?? session.duration
        guard dur > 0 else { return }
        let clampedPos = max(0, min(dur, position))
        let segStart = min(session.segmentStart, clampedPos)
        // Finished when the player says the video ended, or when it was played into its last
        // part. A seek that lands there and is left has not watched it.
        let isFinal = session.didReportFinal || reason == "ended"
            || (Self.isCompleted(position: clampedPos, duration: dur) && clampedPos > segStart)
        await saveAndReport(session: session, segStart: segStart, position: clampedPos, isFinal: isFinal, reason: reason, now: now)
    }

    private func saveAndReport(
        session: ActiveSession,
        segStart: Double,
        position: Double,
        isFinal: Bool,
        reason: String,
        now: Date
    ) async {
        let origin: ProgressOrigin
        switch remoteSink.syncStatus {
        case .verifiedRemoteSyncActive: origin = .verifiedRemoteAccount
        // A place YouTube has not taken yet; `markReported` says when it has.
        case .unsupportedByOfficialYouTubeAPI, .reportsToYouTubeAccount: origin = .localDeviceOnly
        }

        let record = WatchProgressRecord(
            accountID: session.accountID,
            videoID: session.video.id,
            title: session.video.title,
            channelTitle: session.video.channelTitle,
            channelID: session.video.channelID,
            thumbnailURL: session.video.thumbnailURL,
            positionSeconds: isFinal ? session.duration : position,
            durationSeconds: session.duration,
            isCompleted: isFinal,
            updatedAt: now,
            origin: origin
        )
        await localStore.save(record)

        let event = WatchProgressCheckpointEvent(
            accountID: session.accountID,
            videoID: session.video.id,
            sessionNonce: session.nonce,
            segmentStartSeconds: isFinal ? session.duration : segStart,
            segmentEndSeconds: isFinal ? session.duration : position,
            durationSeconds: session.duration,
            isFinal: isFinal,
            reason: reason,
            savedAt: now
        )
        try? await remoteSink.report(event)
    }

    public nonisolated static func isCompleted(position: Double, duration: Double) -> Bool {
        guard duration > 0 else { return false }
        return (position / duration) >= completionFractionThreshold
    }
}

import Foundation
import YouTubeTVKit

/// The place YouTube has for the account in a video, as a page's card carried it.
public struct AccountPlace: Equatable, Codable, Sendable {
    public let seconds: Double
    public let durationSeconds: Double
    /// When the page that first carried this place in place of another was asked for. YouTube's
    /// cards do not say when a place was reached; one that replaced another was reached between
    /// the two pages. Nil for the first place YouTube's pages showed for the video: that it was
    /// first seen now says nothing of when it was reached, so it is no newer than anything.
    public let changedAt: Date?
    /// When the newest page that carried it was asked for. A page asked for before then is out
    /// of date, whenever it arrives.
    public let seenAt: Date

    public init(seconds: Double, durationSeconds: Double, changedAt: Date?, seenAt: Date? = nil) {
        self.seconds = seconds
        self.durationSeconds = durationSeconds
        self.changedAt = changedAt
        self.seenAt = seenAt ?? changedAt ?? .distantPast
    }

    /// Nil when YouTube shows the account no place in the video. YouTube gives the place as a
    /// time to resume at, as the share watched that its progress bar draws, or both. The time is
    /// the exact place; with a share beside it, the bar here is as long as YouTube draws it.
    public init?(_ video: YouTubeTVVideo, requestedAt: Date) {
        let duration = video.durationSeconds ?? 0
        let share = video.watchPercent.map { Double(min(100, max(0, $0))) / 100 } ?? 0
        if let seconds = video.resumePositionSeconds, seconds > 0 {
            self.init(seconds: seconds, durationSeconds: share > 0 ? seconds / share : duration, changedAt: nil, seenAt: requestedAt)
        } else if share > 0, duration > 0 {
            self.init(seconds: duration * share, durationSeconds: duration, changedAt: nil, seenAt: requestedAt)
        } else {
            return nil
        }
    }

    /// The place to keep when a page asked for at `seen.seenAt` carried `seen`, and `known` is
    /// what earlier pages carried. The same place keeps the time it changed at, another place
    /// changed when its page was asked for, and a page asked for before the newest one seen
    /// changes nothing.
    public static func merging(_ seen: AccountPlace, into known: AccountPlace?) -> AccountPlace {
        guard let known else { return seen }
        guard seen.seenAt > known.seenAt else { return known }
        guard abs(seen.seconds - known.seconds) >= 1 else {
            return AccountPlace(seconds: known.seconds, durationSeconds: known.durationSeconds, changedAt: known.changedAt, seenAt: seen.seenAt)
        }
        return AccountPlace(seconds: seen.seconds, durationSeconds: seen.durationSeconds, changedAt: seen.seenAt, seenAt: seen.seenAt)
    }
}

/// The places YouTube's pages have shown for the account, by video. They are kept on the device
/// from one run of the app to the next (`LocalDeviceProgressStore`): a place is news only beside
/// the one shown before it, and a run that began knowing none took the first page's places for
/// news, an old one among them, and rewound a video YouTube had been told more of.
public struct AccountPlaces: Equatable, Codable, Sendable {
    /// The most places kept. Past it the ones seen longest ago go.
    public static let limit = 600

    public private(set) var byVideoID: [String: AccountPlace] = [:]

    public init() {}

    public subscript(videoID: String) -> AccountPlace? {
        byVideoID[videoID]
    }

    /// Notes the places on a page asked for at `requestedAt`, and returns whether any changed.
    /// A card without a place leaves the one known: not every page carries them, and one that
    /// does not would otherwise wipe a place a fuller page gave.
    public mutating func note(_ videos: [YouTubeTVVideo], requestedAt: Date) -> Bool {
        var changed = false
        for video in videos {
            guard let seen = AccountPlace(video, requestedAt: requestedAt) else { continue }
            if note(seen, for: video.id) { changed = true }
        }
        return changed
    }

    /// Adds the places `other` holds as ones seen after these, for places noted while the ones
    /// kept on the device were still being read.
    public mutating func note(_ other: AccountPlaces) {
        for (videoID, seen) in other.byVideoID { _ = note(seen, for: videoID) }
    }

    private mutating func note(_ seen: AccountPlace, for videoID: String) -> Bool {
        let place = AccountPlace.merging(seen, into: byVideoID[videoID])
        guard byVideoID[videoID] != place else { return false }
        byVideoID[videoID] = place
        if byVideoID.count > Self.limit {
            let oldest = byVideoID.sorted { $0.value.seenAt < $1.value.seenAt }.prefix(byVideoID.count - Self.limit)
            for (id, _) in oldest { byVideoID[id] = nil }
        }
        return true
    }
}

/// Which of two places in a video counts: the one saved on this device or the one YouTube has
/// for the account. The newer one does, so a video resumes, and shows its progress, from where
/// the viewer left it on any device.
public enum ResumePoint {
    /// YouTube's place is the newer one when there is no place saved here, or when it changed
    /// after YouTube took this device's: its pages then showed another place than before, first
    /// on a page asked for after that report went through, so the viewer has watched elsewhere
    /// since. A page asked for before the report, or one that shows what YouTube already showed
    /// before it, is YouTube not having caught up, and so is the first place its pages show for
    /// the video, which may be from any time. A place YouTube was never told is not in its
    /// answer, so it stands.
    public static func accountIsNewer(local: WatchProgressRecord?, account: AccountPlace?) -> Bool {
        guard let account else { return false }
        guard let local else { return true }
        // Manual marks never get reported. A later change can still be a rewatch, unless
        // YouTube has just caught up with the last place played on this device.
        guard let baseline = local.markedWatchedAt ?? local.reportedAt,
              let changedAt = account.changedAt else { return false }
        return changedAt > baseline && abs(account.seconds - local.positionSeconds) >= 1
    }

    /// Where a video starts when the viewer has not asked for a place. A place in the first or
    /// the last 5 s starts the video over, as does a finished video. The last 5 s are those of
    /// the stream that plays, once it is known (`streamDuration`): a card can give another length.
    public static func seconds(local: WatchProgressRecord?, account: AccountPlace?, duration: Double, streamDuration: Double = 0) -> Double {
        let place: Double
        let length: Double
        if accountIsNewer(local: local, account: account), let account {
            guard !WatchProgressEngine.isCompleted(position: account.seconds, duration: account.durationSeconds) else { return 0 }
            place = account.seconds
            length = max(duration, account.durationSeconds)
        } else {
            place = local.map { $0.isCompleted ? 0 : $0.positionSeconds } ?? 0
            length = max(duration, local?.durationSeconds ?? 0)
        }
        guard place > 5 else { return 0 }
        let end = streamDuration > 0 ? streamDuration : length
        return end > 0 && place >= end - 5 ? 0 : place
    }

    /// Local completions have no resume point. Cards draw their full bar using
    /// completedVideoIDs. A newer account record can replace a local completion.
    public static func shown(local: WatchProgressRecord?, account: AccountPlace?, accountID: String, videoID: String) -> WatchProgressRecord? {
        if accountIsNewer(local: local, account: account), let account {
            return WatchProgressRecord(
                accountID: accountID,
                videoID: videoID,
                positionSeconds: account.seconds,
                durationSeconds: account.durationSeconds,
                isCompleted: WatchProgressEngine.isCompleted(position: account.seconds, duration: account.durationSeconds),
                updatedAt: account.changedAt ?? account.seenAt,
                origin: .verifiedRemoteAccount
            )
        }
        guard let local, !local.isCompleted, local.positionSeconds >= 5 else { return nil }
        return local
    }
}

/// YouTube gives an order, not watch dates. Keep the newest local plays first, then the
/// remaining account videos in page order. A page fetch is not a new play.
struct MergedWatchHistory {
    let videos: [YouTubeVideo]
    let progress: [String: WatchProgressRecord]
    let completedVideoIDs: Set<String>
    let continuing: [WatchProgressRecord]

    init(accountID: String?, saved: [WatchProgressRecord], history: [YouTubeVideo], places: AccountPlaces) {
        let viewer = accountID ?? "guest"
        let remote = accountID == nil ? [] : history
        let account = accountID == nil ? AccountPlaces() : places
        let cards = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let local = Dictionary(saved.filter { $0.accountID == viewer }.map { ($0.videoID, $0) },
                               uniquingKeysWith: { $0.updatedAt >= $1.updatedAt ? $0 : $1 })
        var shown: [String: WatchProgressRecord] = [:]
        var completed = Set<String>()
        for id in Set(local.keys).union(account.byVideoID.keys) {
            shown[id] = ResumePoint.shown(local: local[id], account: account[id], accountID: viewer, videoID: id)
            // A newer account record can show a rewatch in progress.
            if (shown[id] ?? local[id])?.isCompleted == true { completed.insert(id) }
        }
        progress = shown
        completedVideoIDs = completed

        var seen = Set<String>()
        var list = local.values.sorted {
            $0.updatedAt == $1.updatedAt ? $0.videoID < $1.videoID : $0.updatedAt > $1.updatedAt
        }.compactMap { record -> YouTubeVideo? in
            if let card = cards[record.videoID] {
                seen.insert(record.videoID)
                return card
            }
            guard !record.title.isEmpty else { return nil }
            seen.insert(record.videoID)
            return YouTubeVideo(
                id: record.videoID, title: record.title,
                channelID: record.channelID ?? "", channelTitle: record.channelTitle,
                thumbnailURL: record.thumbnailURL, bannerURL: record.thumbnailURL, durationSeconds: record.durationSeconds
            )
        }
        list += remote.filter { seen.insert($0.id).inserted }
        videos = list
        continuing = list.compactMap { video in
            guard let point = shown[video.id], !point.isCompleted,
                  ResumePoint.seconds(local: local[video.id], account: account[video.id], duration: video.durationSeconds) > 0
            else { return nil }
            return WatchProgressRecord(
                accountID: viewer, videoID: video.id, title: video.title, channelTitle: video.channelTitle,
                channelID: video.channelID, thumbnailURL: video.thumbnailURL, positionSeconds: point.positionSeconds,
                durationSeconds: point.durationSeconds, isCompleted: false, updatedAt: point.updatedAt,
                origin: point.origin, reportedAt: point.reportedAt
            )
        }
    }
}

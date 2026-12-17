import Foundation

/// The configured scheme must also be registered in CFBundleURLTypes.
struct WatchLink: Equatable {
    static let scheme = "youtubetv"

    let videoID: String
    /// Where to start. Without it the video starts where the viewer left it.
    let startSeconds: Double?

    init(videoID: String, startSeconds: Double? = nil) {
        self.videoID = videoID
        self.startSeconds = startSeconds
    }

    /// Nil for anything that is not a watch link with a video ID made of the characters YouTube
    /// uses. A start time that is not a time is dropped, and the link still plays.
    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host()?.lowercased() == "watch",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = query.first(where: { $0.name == "v" })?.value,
              Self.isValidID(id) else { return nil }
        videoID = id
        let seconds = query.first(where: { $0.name == "t" })?.value.flatMap(Double.init)
        startSeconds = seconds.flatMap { (0..<1_000_000).contains($0) ? $0 : nil }
    }

    /// Where a link's time starts a video of this length. A time at or past the end, or in the
    /// last 5 s, starts the video over: from there it would be over at once.
    static func startPosition(_ seconds: Double, duration: Double) -> Double {
        duration > 0 && seconds >= duration - 5 ? 0 : seconds
    }

    private static let idCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")

    static func isValidID(_ id: String) -> Bool {
        (1...64).contains(id.count) && id.unicodeScalars.allSatisfy { idCharacters.contains($0) }
    }

    var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "watch"
        components.queryItems = [URLQueryItem(name: "v", value: videoID)]
            + (startSeconds.map { [URLQueryItem(name: "t", value: String(Int($0)))] } ?? [])
        return components.url!
    }
}

/// Cards and playback links for an optional launcher. No account data is included.
struct TopShelfFeed: Codable, Equatable {
    struct Section: Codable, Equatable {
        let title: String
        let items: [Item]
    }

    struct Item: Codable, Equatable {
        let id: String
        let title: String
        var subtitle: String?
        /// The saved thumbnail's path, once there is one.
        var image: String?
        var shape = "wide"
        /// How much of the video has been watched, from 0 to 1.
        var progress: Double?
        let link: String
    }

    var version = 1
    /// When the feed was written, as ISO 8601.
    let updated: String
    let sections: [Section]

    static let itemLimit = 12

    /// Continue Watching, most recently watched first, then Up Next without the videos already in
    /// Continue Watching. A section with nothing in it is left out.
    static func sections(
        continueWatching: [WatchProgressRecord],
        upNext: [YouTubeVideo],
        imagePath: (_ videoID: String) -> String?
    ) -> [Section] {
        var seen = Set<String>()
        let watching = continueWatching
            .filter { !$0.isCompleted && !$0.title.isEmpty && WatchLink.isValidID($0.videoID) }
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter { seen.insert($0.videoID).inserted }
            .prefix(itemLimit)
            .map { record in
                let left = record.durationSeconds - record.positionSeconds
                let known = record.durationSeconds > 0
                return Item(
                    id: record.videoID,
                    title: record.title,
                    subtitle: subtitle(record.channelTitle, known ? "\(max(1, Int((left / 60).rounded(.up)))) min left" : ""),
                    image: imagePath(record.videoID),
                    progress: known ? min(1, max(0, record.positionSeconds / record.durationSeconds)) : nil,
                    link: WatchLink(videoID: record.videoID, startSeconds: record.positionSeconds).url.absoluteString
                )
            }
        let next = upNext
            .filter { !$0.title.isEmpty && WatchLink.isValidID($0.id) && seen.insert($0.id).inserted }
            .prefix(itemLimit)
            .map { video in
                Item(
                    id: video.id,
                    title: video.title,
                    subtitle: subtitle(video.channelTitle, video.isLive ? "Live" : ""),
                    image: imagePath(video.id),
                    link: WatchLink(videoID: video.id).url.absoluteString
                )
            }
        return [Section(title: "Continue Watching", items: Array(watching)), Section(title: "Up Next", items: Array(next))]
            .filter { !$0.items.isEmpty }
    }

    private static func subtitle(_ parts: String...) -> String? {
        let shown = parts.filter { !$0.isEmpty }
        return shown.isEmpty ? nil : shown.joined(separator: " · ")
    }
}

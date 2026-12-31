import Foundation

/// The length, views and date the app has seen of each video. The same video can come back as the
/// tile of its show, which says how many episodes there are instead.
@MainActor
final class VideoNumbers {
    struct Numbers: Equatable {
        var durationSeconds = 0.0
        var views = ""
        var published = ""
    }

    /// One object per video, so numbers that arrive redraw only that video's card.
    @Observable
    fileprivate final class Entry {
        var numbers = Numbers()
    }

    private var entries: [String: Entry] = [:]

    private func entry(_ id: String) -> Entry {
        if let entry = entries[id] { return entry }
        let entry = Entry()
        entries[id] = entry
        return entry
    }

    private func canLackNumbers(_ video: YouTubeVideo) -> Bool {
        video.viewCountLabel.isEmpty && video.publishedLabel.isEmpty
            && !video.isLive && !video.isUpcoming && !video.matchesShortFilter
    }

    func lacksNumbers(_ id: String) -> Bool {
        let known = entry(id).numbers
        return known.durationSeconds <= 0 || (known.views.isEmpty && known.published.isEmpty)
    }

    /// The video with what is known of its numbers, where it came without views and a date.
    func filled(_ video: YouTubeVideo) -> YouTubeVideo {
        guard canLackNumbers(video) else { return video }
        let known = entry(video.id).numbers
        var video = video
        video.viewCountLabel = known.views
        video.publishedLabel = known.published
        if video.durationSeconds <= 0 { video.durationSeconds = known.durationSeconds }
        return video
    }

    /// Remembers the numbers a page or a player gave. Empty ones leave those known.
    func note(_ id: String, durationSeconds: Double?, views: String? = nil, published: String? = nil) {
        let entry = entry(id)
        var numbers = entry.numbers
        if let durationSeconds, durationSeconds > 0 { numbers.durationSeconds = durationSeconds }
        if let views, !views.isEmpty { numbers.views = VideoCaption.compactViews(views) }
        if let published, !published.isEmpty { numbers.published = VideoCaption.compactAge(published) }
        if numbers != entry.numbers { entry.numbers = numbers }
    }
}

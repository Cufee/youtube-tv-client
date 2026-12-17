import Foundation

/// The text under a video card and beside a video's title. YouTube's public pages already send
/// "1.4M views" and "2 days ago"; the Data API sends an ISO date and other sources send counts such as
/// "1420K views", so both are normalised here, in one place.
enum VideoCaption {
    /// The caption's one line, fullest first: "Channel · 1.4M views · 2 days ago", then without the
    /// view count. The card shows the first that fits.
    static func lines(
        for video: YouTubeVideo,
        progress: WatchProgressRecord? = nil,
        showsChannel: Bool = true,
        now: Date = Date()
    ) -> [String] {
        let channel = showsChannel ? video.channelTitle.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if let progress {
            return [join([channel, progress.remainingLabel])]
        }
        let views = views(video.viewCountLabel)
        let age = age(video.publishedLabel, now: now)
        let full = join([channel, views, age])
        // Without a channel there is nothing to give up: the line is already short.
        let short = join(channel.isEmpty ? [views, age] : [channel, age.isEmpty ? views : age])
        return full == short ? [full] : [full, short]
    }

    /// The count and age without the channel, for places that show the channel separately.
    static func details(for video: YouTubeVideo, now: Date = Date()) -> [String] {
        [views(video.viewCountLabel), age(video.publishedLabel, now: now)].filter { !$0.isEmpty }
    }

    /// "1420K views" → "1.4M views", "2500 views" → "2.5K views"; anything else is returned as it came.
    static func views(_ label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = trimmed.firstMatch(of: #/^([0-9][0-9,]*(?:\.[0-9]+)?)\s*([KMB]?)(\s.*)?$/#) else {
            return trimmed
        }
        guard var value = Double(match.1.replacing(",", with: "")) else { return trimmed }
        var unit = String(match.2)
        let rest = match.3.map(String.init) ?? ""
        let units = ["", "K", "M", "B"]
        guard var index = units.firstIndex(of: unit) else { return trimmed }
        guard value >= 1000, index < units.count - 1 else { return trimmed }
        while value >= 1000, index < units.count - 1 {
            value /= 1000
            index += 1
        }
        unit = units[index]
        let number = value >= 100 ? String(format: "%.0f", value) : String(format: "%.1f", value)
        return number.replacing(#/\.0$/#, with: "") + unit + rest
    }

    /// An ISO date ("2026-11-18" or "2026-11-18T09:30:00Z") → "2 weeks ago"; anything else, such as
    /// YouTube's own "2 days ago", is returned as it came.
    static func age(_ label: String, now: Date = Date()) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = trimmed.firstMatch(of: #/^([0-9]{4})-([0-9]{2})-([0-9]{2})(?:T.*)?$/#),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3),
              (1...12).contains(month), (1...31).contains(day) else {
            return trimmed
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else {
            return trimmed
        }
        let days = calendar.dateComponents([.day], from: date, to: now).day ?? 0
        switch days {
        case ..<0: return ""
        case 0: return "Today"
        case 1: return "1 day ago"
        case 2..<7: return "\(days) days ago"
        case 7..<14: return "1 week ago"
        case 14..<30: return "\(days / 7) weeks ago"
        case 30..<60: return "1 month ago"
        case 60..<365: return "\(days / 30) months ago"
        case 365..<730: return "1 year ago"
        default: return "\(days / 365) years ago"
        }
    }

    /// A description without its chapter list ("0:00 Trailhead"), for pages that show the chapters
    /// as buttons right under it.
    static func descriptionWithoutChapterLines(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in
                line.trimmingCharacters(in: .whitespaces)
                    .firstMatch(of: #/^[(\[]?(?:[0-9]{1,2}:)?[0-9]{1,2}:[0-9]{2}[)\]]?\s+\S/#) == nil
            }
            .joined(separator: "\n")
            .replacing(#/\n{3,}/#, with: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func join(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

import Foundation

/// The small preview frames YouTube publishes for a video, packed into sprite sheets, which the
/// player shows while the viewer seeks.
///
/// Built from YouTube's storyboard spec: a URL template followed by one `|`-separated entry per
/// level, `width#height#frameCount#columns#rows#intervalMs#sheetName#signature`. Sheet names
/// contain `$M`, the sheet number.
public struct VideoStoryboard: Equatable, Codable, Sendable {
    /// One preview frame: the sheet holding it and its cell on that sheet.
    public struct Frame: Equatable, Hashable, Sendable {
        public let sheetURL: URL
        public let column: Int
        public let row: Int
        public let columns: Int
        public let frameWidth: Int
        public let frameHeight: Int
    }

    /// Sheet URL with `$M` in place of the sheet number.
    let sheetURLTemplate: String
    let frameWidth: Int
    let frameHeight: Int
    let frameCount: Int
    let columns: Int
    let rows: Int
    /// Seconds of video between two frames.
    let secondsPerFrame: Double

    /// The level with the widest frames no wider than `maxFrameWidth`. Nil when the spec has no usable level.
    public init?(spec: String, durationSeconds: Double, maxFrameWidth: Int = 320) {
        var parts = spec.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return nil }
        var base = parts.removeFirst()
        if !base.hasPrefix("http") { base = "https://i.ytimg.com/" + base.drop { $0 == "/" } }

        var best: VideoStoryboard?
        for (level, entry) in parts.enumerated() {
            let fields = entry.split(separator: "#", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 8,
                  let width = Int(fields[0]), let height = Int(fields[1]), let count = Int(fields[2]),
                  let columns = Int(fields[3]), let rows = Int(fields[4]), let intervalMs = Int(fields[5]),
                  width > 0, height > 0, count > 0, columns > 0, rows > 0, width <= maxFrameWidth
            else { continue }
            let secondsPerFrame = intervalMs > 0 ? Double(intervalMs) / 1000 : durationSeconds / Double(count)
            guard secondsPerFrame > 0 else { continue }
            let name = fields[6]
            let signature = fields[7]
            let template = base
                .replacingOccurrences(of: "$L", with: String(level))
                .replacingOccurrences(of: "$N", with: name)
                + (signature.isEmpty ? "" : (base.contains("?") ? "&" : "?") + "sigh=" + signature)
            let candidate = VideoStoryboard(
                sheetURLTemplate: template, frameWidth: width, frameHeight: height, frameCount: count,
                columns: columns, rows: rows, secondsPerFrame: secondsPerFrame
            )
            if best.map({ width > $0.frameWidth }) ?? true { best = candidate }
        }
        guard let best else { return nil }
        self = best
    }

    init(sheetURLTemplate: String, frameWidth: Int, frameHeight: Int, frameCount: Int, columns: Int, rows: Int, secondsPerFrame: Double) {
        self.sheetURLTemplate = sheetURLTemplate
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.frameCount = frameCount
        self.columns = columns
        self.rows = rows
        self.secondsPerFrame = secondsPerFrame
    }

    /// The frame showing the video at `seconds`: the latest one taken at or before it.
    public func frame(at seconds: Double) -> Frame? {
        guard seconds.isFinite else { return nil }
        let index = min(frameCount - 1, max(0, Int((seconds / secondsPerFrame).rounded(.down))))
        let perSheet = columns * rows
        let cell = index % perSheet
        let sheet = String(index / perSheet)
        guard let url = HTTPStreamResolver.mediaURL(sheetURLTemplate.replacingOccurrences(of: "$M", with: sheet)) else { return nil }
        return Frame(sheetURL: url, column: cell % columns, row: cell / columns, columns: columns, frameWidth: frameWidth, frameHeight: frameHeight)
    }

    /// Sheets to fetch ahead of a seek moving from `seconds` in `direction` (−1 or +1).
    public func sheetURLs(after seconds: Double, direction: Int, count: Int = 2) -> [URL] {
        let span = secondsPerFrame * Double(columns * rows)
        return (1...max(1, count)).compactMap { step in
            frame(at: seconds + Double(direction * step) * span)?.sheetURL
        }
    }
}

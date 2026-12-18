import Foundation

/// Local timing and status diagnostics. Keep only known labels, never arbitrary caller text.
public actor DiagnosticsTrace {
    public static let shared = DiagnosticsTrace()

    public struct ShelfSnapshot: Codable, Sendable {
        public let name: String
        public let status: String
        public let itemCount: Int
        public let error: String?
        public let durationMs: Int
    }

    public struct PlaybackSample: Codable, Sendable {
        public let resolveMs: Int
        public let firstFrameMs: Int
        public let engine: String
        public let timestamp: Date
    }

    public struct VideoOutput: Codable, Sendable {
        let allowHDR: Bool
        let backend: String
        let codec: String
        var width: Int?
        var height: Int?
        var primaries: String?
        var transfer: String?
    }

    public struct TraceDocument: Codable, Sendable {
        var idleDisplay: DisplayOutput?
        public var videoOutput: VideoOutput?
        public var updatedAt: Date
        public var buildConfiguration: String
        public var coldStartToFirstPaintMs: Int?
        public var activeAccountRedacted: String
        public var homeDestination: String
        public var shelves: [String: ShelfSnapshot]
        public var recentPlayback: [PlaybackSample]
        public var notes: [String]
    }

    private var doc: TraceDocument
    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.fileURL = fileURL ?? caches.appendingPathComponent("youtubetv-trace.json")
        #if DEBUG
        let cfg = "Debug"
        #else
        let cfg = "Release"
        #endif
        self.doc = TraceDocument(
            updatedAt: Date(),
            buildConfiguration: cfg,
            coldStartToFirstPaintMs: nil,
            activeAccountRedacted: "signed-out",
            homeDestination: "Home",
            shelves: [:],
            recentPlayback: [],
            notes: []
        )
    }

    public func recordColdStart(ms: Int) {
        doc.coldStartToFirstPaintMs = ms
        flush()
    }

    public func recordAccountState(signedIn: Bool, homeDestination: String) {
        doc.activeAccountRedacted = signedIn ? "signed-in" : "signed-out"
        doc.homeDestination = ["Home", "Library"].contains(homeDestination) ? homeDestination : "Playlist"
        flush()
    }

    public func recordShelf(name: String, status: String, itemCount: Int, error: String? = nil, durationMs: Int) {
        let knownNames = ["playlists", "likedVideos", "subscriptions", "browse_news", "browse_music",
                          "browse_gaming", "browse_learning", "browse_sports", "browse_live"]
        let name = knownNames.contains(name) ? name : "other"
        let status = ["ok", "failed"].contains(status) ? status : "unknown"
        ProfileTrace.event("shelf", ["count": itemCount, "ms": durationMs, "failed": status == "failed"])
        doc.shelves[name] = ShelfSnapshot(
            name: name,
            status: status,
            itemCount: itemCount,
            error: error == nil ? nil : "redacted",
            durationMs: durationMs
        )
        flush()
    }

    public func recordPlayback(resolveMs: Int, firstFrameMs: Int, engine: String) {
        doc.recentPlayback.append(
            PlaybackSample(
                resolveMs: resolveMs,
                firstFrameMs: firstFrameMs,
                engine: ["avplayer", "mpv", "youtubetvkit", "on-device-hls"].contains(engine) ? engine : "other",
                timestamp: Date()
            )
        )
        if doc.recentPlayback.count > 20 {
            doc.recentPlayback.removeFirst(doc.recentPlayback.count - 20)
        }
        flush()
    }

    // Keep provider messages, titles, IDs and URLs out of the on-disk trace.
    func addNote(_ label: StaticString) {
        doc.notes.append("[\(ISO8601DateFormatter().string(from: Date()))] \(label)")
        if doc.notes.count > 40 {
            doc.notes.removeFirst(doc.notes.count - 40)
        }
        flush()
    }

    func recordOutput(_ output: DisplayOutput) {
        doc.idleDisplay = output
        flush()
    }

    func recordBackend(mpv: Bool, format: PlaybackFormat, allowHDR: Bool) {
        let codec = format.videoCodec?.lowercased() ?? ""
        let family = ["vp9.2", "vp09.02", "vp9", "vp09", "av01", "hvc1", "hev1", "avc1"].first { codec.hasPrefix($0) }
        doc.videoOutput = VideoOutput(allowHDR: allowHDR, backend: mpv ? "mpv" : "avplayer",
                                      codec: family ?? (format.isHLS ? "hls" : "other"),
                                      width: format.width, height: format.height)
        flush()
    }

    func recordDisplay(width: Int, height: Int, primaries: String, transfer: String) {
        guard doc.videoOutput?.backend == "mpv" else { return }
        doc.videoOutput?.width = width
        doc.videoOutput?.height = height
        doc.videoOutput?.primaries = ["bt.2020", "bt.709", "display-p3"].contains(primaries) ? primaries : nil
        doc.videoOutput?.transfer = ["pq", "smpte-st-2084", "hlg", "arib-std-b67", "bt.1886", "srgb"].contains(transfer) ? transfer : nil
        flush()
    }

    public func snapshot() -> TraceDocument {
        doc
    }

    public func tracePath() -> String {
        fileURL.path
    }

    private func flush() {
        doc.updatedAt = Date()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(doc) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

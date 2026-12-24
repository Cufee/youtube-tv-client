import Foundation
import Synchronization
import YouTubeTVKit

/// A Kit playback task inherits the calling resolution's timer. Concurrent preparations
/// must never contribute markers to another video's timeline.
final class ResolutionTiming: Sendable {
    @TaskLocal static var current: ResolutionTiming?

    struct Checkpoint: Codable, Sendable {
        enum Stage: String, Codable, Sendable { case player, source, probe }
        enum Delivery: String, Codable, Sendable { case sabr, direct }
        enum PlayerScript: String, Codable, Sendable { case cached, changed, expired, cold, legacy, unused }
        let stage: Stage
        let elapsedMs: Int
        var playerScript: PlayerScript?
        var attempts: Int?
        var served: Bool?
        var delivery: Delivery?
        var category: String?
        var coreCode: String?
        var httpStatus: Int?
    }

    struct Sample: Codable, Sendable {
        let timestamp: Date
        let libraryMs: Int
        let signedIn: Bool?
        let localManifest: Bool?
        let checkpoints: [Checkpoint]
        var listenerRestarts: Int?
    }

    private let start = ContinuousClock.now
    private let checkpoints = Mutex<[Checkpoint]>([])
    private let listenerRestarts = Mutex<Int?>(nil)

    private var elapsedMs: Int {
        let duration = start.duration(to: .now).components
        return Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
    }

    /// Only retain known stage names and bounded counters, never the provider's text.
    static func observe(_ message: String) {
        guard let timer = current else { return }
        let point: Checkpoint
        if message.hasPrefix("listener restarts: ") {
            guard let count = Int(message.dropFirst("listener restarts: ".count)),
                  (0...1_000_000).contains(count) else { return }
            timer.listenerRestarts.withLock { $0 = count }
            return
        } else if message.hasPrefix("player URLs: ") {
            point = Checkpoint(stage: .player, elapsedMs: timer.elapsedMs)
        } else if message.hasPrefix("player script: ") {
            guard let script = Checkpoint.PlayerScript(rawValue: String(message.dropFirst("player script: ".count))) else { return }
            timer.checkpoints.withLock { points in
                guard points.last?.stage == .player, points.last?.playerScript == nil else { return }
                points[points.count - 1].playerScript = script
            }
            return
        } else if message.hasPrefix("playback source: core ") {
            point = Checkpoint(stage: .source, elapsedMs: timer.elapsedMs)
        } else if message.hasPrefix("delivery: ") {
            guard let delivery = Checkpoint.Delivery(rawValue: String(message.dropFirst("delivery: ".count))) else { return }
            timer.checkpoints.withLock { points in
                guard points.last?.stage == .source else { return }
                points[points.count - 1].delivery = delivery
            }
            return
        } else if message.hasPrefix("SABR probe failed: ") {
            let fields = message.split(separator: " ")
            guard fields.count == 6,
                  let category = YouTubeTVPlaybackFailure.Category(rawValue: String(fields[3])),
                  let status = Int(fields[5]), status == 0 || (100...599).contains(status) else { return }
            let code = YouTubeTVPlaybackFailure.CoreCode(rawValue: String(fields[4]))
            guard code != nil || fields[4] == "-" else { return }
            point = Checkpoint(stage: .probe, elapsedMs: timer.elapsedMs, served: false,
                               category: category.rawValue, coreCode: code?.rawValue,
                               httpStatus: status == 0 ? nil : status)
        } else if message.hasPrefix("media probe: served=") {
            let fields = message.split(separator: " ")
            guard fields.count == 4, let served = Bool(String(fields[2].dropFirst("served=".count))),
                  fields[3].hasPrefix("attempts="), let attempts = Int(fields[3].dropFirst("attempts=".count)),
                  (0...100).contains(attempts) else { return }
            point = Checkpoint(stage: .probe, elapsedMs: timer.elapsedMs, attempts: attempts, served: served)
        } else { return }
        timer.checkpoints.withLock { if $0.count < 12 { $0.append(point) } }
    }

    func sample(signedIn: Bool? = nil, localManifest: Bool? = nil) -> Sample {
        Sample(timestamp: Date(), libraryMs: elapsedMs, signedIn: signedIn, localManifest: localManifest,
               checkpoints: checkpoints.withLock { $0 }, listenerRestarts: listenerRestarts.withLock { $0 })
    }
}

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

    /// Offsets from this file's loadfile command. A prepared file can finish loading
    /// or restart before claimMs. A direct start has no claim checkpoint.
    public struct MPVTiming: Codable, Sendable {
        /// Distinguish a seek on open without recording the position.
        public internal(set) var resuming: Bool?
        public internal(set) var fileLoadedMs: Int?
        public internal(set) var firstRestartMs: Int?
        public internal(set) var claimMs: Int?
        public internal(set) var visibleMs: Int?
    }

    /// Relative to the engine load. A resume records no position or video identity.
    public struct AVPlayerTiming: Codable, Sendable {
        public let adopted: Bool
        public let resuming: Bool
        public internal(set) var itemReadyMs: Int?
        public internal(set) var displayReadyMs: Int?
    }

    struct OpenFailure: Codable, Sendable {
        enum Reason: String, Codable, Sendable { case deadline, reconnect, audio, player }
        let timestamp: Date
        let reason: Reason
        let elapsedMs: Int
        let fileLoaded: Bool
        let preparing: Bool
        let code: Int32?
    }

    public struct PlaybackSample: Codable, Sendable {
        public let resolveMs: Int
        public let libraryMs: Int?
        public let firstFrameMs: Int
        /// Engine load or promotion to the first visible refresh.
        public let engineMs: Int?
        public let mpv: MPVTiming?
        public let avPlayer: AVPlayerTiming?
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
        var recentResolutions: [ResolutionTiming.Sample] = []
        var recentOpenFailures: [OpenFailure] = []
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

    func recordResolution(_ sample: ResolutionTiming.Sample) {
        doc.recentResolutions.append(sample)
        if doc.recentResolutions.count > 20 {
            doc.recentResolutions.removeFirst(doc.recentResolutions.count - 20)
        }
        flush()
    }

    func recordOpenFailure(_ failure: OpenFailure) {
        doc.recentOpenFailures.append(failure)
        if doc.recentOpenFailures.count > 10 { doc.recentOpenFailures.removeFirst() }
        flush()
    }

    public func recordPlayback(resolveMs: Int, libraryMs: Int? = nil, firstFrameMs: Int, engine: String,
                               engineMs: Int? = nil, mpv: MPVTiming? = nil, avPlayer: AVPlayerTiming? = nil) {
        doc.recentPlayback.append(
            PlaybackSample(
                resolveMs: resolveMs,
                libraryMs: libraryMs,
                firstFrameMs: firstFrameMs,
                engineMs: engineMs,
                mpv: engine == "mpv" ? mpv : nil,
                avPlayer: engine == "avplayer" ? avPlayer : nil,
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
                                      width: format.isHLS ? nil : format.width, height: format.isHLS ? nil : format.height)
        flush()
    }

    /// An adaptive master's dimensions describe its largest rendition. Record the actual picture
    /// when AVFoundation presents it, including changes between Auto and manual selection.
    func recordNativeDisplay(width: Int, height: Int) {
        guard doc.videoOutput?.backend == "avplayer", width > 0, height > 0,
              doc.videoOutput?.width != width || doc.videoOutput?.height != height else { return }
        doc.videoOutput?.width = width
        doc.videoOutput?.height = height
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

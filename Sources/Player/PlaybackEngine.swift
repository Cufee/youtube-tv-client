import AVFoundation
import AVKit
import Foundation
import MediaAccessibility
import MediaPlayer
import SwiftUI
import TVPlayerKit
#if os(macOS)
import TVPlayerSound
#endif
import VideoToolbox
import YouTubeTVKit

public enum PlaybackPhase: Equatable, Sendable {
    case idle
    case loading
    case playing
    case paused
    case buffering
    case ended(PlaybackEndReason)
    case failed(String)
}

/// Notices a video that stopped moving while it should be playing. On Dec 11 an Apple TV whose
/// AirPods connected and dropped showed each video's first frame and then nothing, in every app,
/// with this one still saying it played. Asked about each moment while the viewer wants the
/// video to play: once it has stood still for `nudgeAfter` the player is nudged, once for
/// `failAfter` the video fails with Retry, which resumes from where it stopped.
struct PlaybackStallWatch {
    enum Action: Equatable { case none, nudge, fail }

    static let nudgeAfter: TimeInterval = 8
    static let failAfter: TimeInterval = 20

    private var lastPosition: Double?
    private var stillSince: Date?
    private var nudged = false

    mutating func observe(position: Double, wantsToPlay: Bool, now: Date) -> Action {
        guard wantsToPlay else {
            self = PlaybackStallWatch()
            return .none
        }
        guard let last = lastPosition, let since = stillSince, abs(position - last) < 0.05 else {
            lastPosition = position
            stillSince = now
            nudged = false
            return .none
        }
        let still = now.timeIntervalSince(since)
        if still >= Self.failAfter {
            self = PlaybackStallWatch()
            return .fail
        }
        if still >= Self.nudgeAfter, !nudged {
            nudged = true
            return .nudge
        }
        return .none
    }
}

#if os(macOS)
/// Notices a player whose clock stands still while it says it plays, as it can after the sound moves
/// to another output. Seeking, pausing and playing don't start it again.
struct StoppedClockWatch {
    static let interval: Duration = .milliseconds(500)
    private static let restartAfter: TimeInterval = 1.5

    private var still: (position: Double, since: Date)?
    private var lastRestart: Double?

    /// True once for each place the clock stops at.
    mutating func needsRestart(position: Double, saysPlaying: Bool, now: Date = Date()) -> Bool {
        guard saysPlaying, position.isFinite else {
            still = nil
            return false
        }
        guard let still, abs(position - still.position) < 0.05 else {
            self.still = (position, now)
            return false
        }
        guard now.timeIntervalSince(still.since) >= Self.restartAfter,
              lastRestart.map({ abs($0 - position) > 1 }) ?? true else { return false }
        lastRestart = position
        return true
    }
}
#endif

public enum PlaybackEndReason: Equatable, Sendable {
    case verifiedAudioVideoEnd
    case networkInterruption
    case seekedPastEnd
    case userStopped
}

/// A stretch of a stream's subtitle with the look the system gave it: the stream's own styling
/// under the viewer's Subtitles & Captioning settings.
public struct PlaybackCaptionRun: Equatable, Sendable {
    public struct Color: Equatable, Sendable {
        public var red, green, blue, alpha: Double
    }

    /// How the edges of the letters are set off from the picture.
    public enum Edge: Equatable, Sendable {
        case none, outline, dropShadow, raised, depressed
    }

    /// The kind of typeface a style asks for where it names none.
    public enum GenericFamily: Equatable, Sendable {
        case serif, sansSerif, monospace, monospaceSerif, monospaceSansSerif, casual, cursive, fantasy, smallCapital

        /// The face the system's captions use for this kind, at `size`: the one the viewer's
        /// Subtitles & Captioning settings name for it, or the system's default for it. None for
        /// a kind those settings do not have.
        public func systemFace(size: CGFloat) -> CTFont? {
            let style: MACaptionAppearanceFontStyle
            switch self {
            case .serif: style = .proportionalWithSerif
            case .sansSerif: style = .proportionalWithoutSerif
            case .monospaceSerif: style = .monospacedWithSerif
            case .monospace, .monospaceSansSerif: style = .monospacedWithoutSerif
            case .casual: style = .casual
            case .cursive: style = .cursive
            case .smallCapital: style = .smallCapital
            case .fantasy: return nil
            }
            let descriptor = MACaptionAppearanceCopyFontDescriptorForStyle(.user, nil, style).takeRetainedValue()
            return CTFontCreateWithFontDescriptor(descriptor, size, nil)
        }
    }

    public var text: String
    public var foreground: Color?
    /// What the whole subtitle sits on. Clear when the viewer's style has no background.
    public var background: Color?
    /// What this stretch's own letters sit on, inside that.
    public var characterBackground: Color?
    public var isBold = false
    public var isItalic = false
    public var isUnderlined = false
    /// The default text size as a share of the picture's height, where the system gave one.
    public var baseSizeFraction: Double?
    /// The text's size against the default, 1 for the default.
    public var relativeSize: Double = 1
    public var fontFamily: String?
    public var genericFamily: GenericFamily?
    public var edge = Edge.none
}

public struct PlaybackSnapshot: Equatable, Sendable {
    public var phase: PlaybackPhase = .idle
    public var positionSeconds: Double = 0
    public var durationSeconds: Double = 0
    public var bufferedSeconds: Double = 0
    /// True from a seek request until the player has the picture at its target.
    public var isSeeking = false
    public var rate: Float = 1.0
    public var firstFrameMs: Int?
    /// The loaded stream's own label, such as "360p" for a single file.
    public var activeQualityLabel: String = "Auto"
    /// For an adaptive stream, the qualities the player can play, best first. Empty for a single file.
    public var qualityOptions: [PlaybackQualityOption] = []
    /// Dynamic range of the video actually being decoded, for host display and UI decisions.
    public var videoDynamicRange: VideoDynamicRange = .sdr
    /// Color metadata reported by the decoder, without stream URLs or credentials.
    public var videoColorPrimaries: String?
    public var videoTransferFunction: String?
    /// Native video dimensions and cadence reported by the decoder.
    public var videoWidth: Int = 0
    public var videoHeight: Int = 0
    public var videoFrameRate: Double = 0
    /// The previous item's last frame while a replacement is loading.
    public var transitionImage: PlatformImage?
    /// The quality the viewer chose from `qualityOptions`; `nil` is Auto.
    public var selectedQualityLabel: String?
    /// The quality on screen now, once the player reports it. During a switch this may still
    /// describe the previous picture.
    public var playingQualityLabel: String?
    /// Audio renditions available for the current item, with the app language first.
    public var audioTracks: [PlaybackAudioTrack] = []
    /// The selected audio rendition, or nil while the system follows preferred languages.
    public var selectedAudioTrackID: String?
    /// Legible tracks available for the current item: embedded `.legible` options first, then resolver sidecars.
    public var captionTracks: [PlaybackCaptionTrack] = []
    /// `nil` means captions are off.
    public var selectedCaptionTrackID: String?
    /// The subtitle to draw over the video now, from the chosen sidecar track or from the item's
    /// own track. The player draws both itself, so they can sit above the bar and the panels.
    public var captionText: String?
    /// `captionText` in styled stretches, when it is the item's own subtitle and the system
    /// styled it. Empty for a sidecar track's, which the player styles itself.
    public var captionRuns: [PlaybackCaptionRun] = []

    public init() {}
}

public enum VideoDynamicRange: String, Equatable, Sendable {
    case sdr
    case hdr10
    case hlg
    case dolbyVision
}

public struct PlaybackAudioTrack: Identifiable, Equatable, Sendable {
    static var appLanguage: String { Bundle.main.preferredLocalizations.first ?? "en" }

    static func matches(_ code: String?, _ language: String) -> Bool {
        guard let code, let base = Locale.Language(identifier: language).languageCode else { return false }
        return Locale.Language(identifier: code).languageCode == base
    }

    public let id: String
    public let label: String
    public let languageCode: String?

    public init(id: String, label: String, languageCode: String?) {
        self.id = id
        self.label = label
        self.languageCode = languageCode
    }
}

public struct PlaybackCaptionTrack: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let languageCode: String?
    public let isEmbedded: Bool

    public init(id: String, label: String, languageCode: String?, isEmbedded: Bool) {
        self.id = id
        self.label = label
        self.languageCode = languageCode
        self.isEmbedded = isEmbedded
    }

    /// The stream's own subtitles, then the resolver's tracks that add something: HLS manifests
    /// carry the uploader's subtitles themselves, so a sidecar in the same language would list
    /// the same subtitles twice. Auto-generated sidecars are always kept.
    static func merged(embedded: [PlaybackCaptionTrack], sidecars: [CaptionTrack]) -> [PlaybackCaptionTrack] {
        let embeddedLanguages = Set(embedded.compactMap { $0.languageCode?.lowercased() })
        return embedded + sidecars
            .filter { $0.isAutoGenerated || !embeddedLanguages.contains($0.languageCode.lowercased()) }
            .map(sidecar)
    }

    static func sidecar(_ track: CaptionTrack) -> PlaybackCaptionTrack {
        PlaybackCaptionTrack(id: "sidecar:\(track.id)", label: track.label, languageCode: track.languageCode, isEmbedded: false)
    }
}

/// One rendition in an adaptive playlist, as the player reports it.
public struct PlaybackVariant: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let frameRate: Double?
    /// The playlist's `BANDWIDTH`, in bits per second.
    public let peakBitRate: Double
    /// AVFoundation named a codec for it. It names none for VP9, even where the chip decodes VP9.
    public let namesCodec: Bool

    public init(width: Int, height: Int, frameRate: Double?, peakBitRate: Double, namesCodec: Bool = true) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.peakBitRate = peakBitRate
        self.namesCodec = namesCodec
    }

    /// The label YouTube gives this picture, such as "720p" or "1080p60". Nil without a picture.
    public var qualityLabel: String? {
        rank.map { $0.fps > 0 ? "\($0.lines)p\($0.fps)" : "\($0.lines)p" }
    }

    /// The picture's step, such as 1080, and its frame rate when the label shows it (48 and up).
    fileprivate var rank: (lines: Int, fps: Int)? {
        guard width > 0, height > 0 else { return nil }
        // YouTube names a video by the 16:9 frame it fills, so 1920×800 is 1080p and a vertical
        // 1080×1920 is 1080p, then rounds to the nearest step.
        let short = Double(min(width, height)), long = Double(max(width, height))
        let lines = max(short, long * 9 / 16)
        let step = Self.steps.min { abs(log(Double($0) / lines)) < abs(log(Double($1) / lines)) }!
        let fps = Int((frameRate ?? 0).rounded())
        return (step, fps >= 48 ? fps : 0)
    }

    private static let steps = [144, 240, 360, 480, 720, 1080, 1440, 2160, 4320]
}

/// An entry of the Quality menu: every variant that shares a label, such as the H.264 and VP9
/// encodings of 1080p60.
public struct PlaybackQualityOption: Identifiable, Equatable, Sendable {
    public let label: String
    public let maxResolution: CGSize
    public let maxPeakBitRate: Double
    public var id: String { label }

    /// For a replacement delivery only. Keep the exact choice, then the same resolution
    /// at another frame rate, then the next lower available step. Labels are best first.
    static func retainedLabel(_ requested: String, in labels: [String]) -> String? {
        if labels.contains(requested) { return requested }
        func lines(_ label: String) -> Int { Int(label.prefix(while: \.isNumber)) ?? 0 }
        let target = lines(requested)
        return labels.first { lines($0) == target } ?? labels.first { lines($0) < target } ?? labels.last
    }

    /// One option per label, best first. Variants without a picture, such as audio-only ones, are
    /// left out, and so are those without a named codec unless the hardware decodes VP9: YouTube's
    /// 1440p and 2160p are VP9 only, and AVFoundation names no codec for them.
    public static func options(from variants: [PlaybackVariant], hardwareDecodesVP9: Bool) -> [PlaybackQualityOption] {
        Dictionary(grouping: variants.filter { $0.rank != nil && ($0.namesCodec || hardwareDecodesVP9) }) { $0.qualityLabel! }
            .values
            .sorted { $0[0].rank! > $1[0].rank! }
            .map { members in
                PlaybackQualityOption(
                    label: members[0].qualityLabel!,
                    maxResolution: CGSize(width: members.map(\.width).max()!, height: members.map(\.height).max()!),
                    maxPeakBitRate: members.map(\.peakBitRate).max()!
                )
            }
    }
}

public struct CaptionCue: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let text: String

    /// Text of every cue active at `seconds` (rolling auto-captions overlap), or `nil` between cues.
    public static func text(at seconds: Double, in cues: [CaptionCue]) -> String? {
        let active = cues.filter { $0.start <= seconds && seconds < $0.end }.map(\.text)
        return active.isEmpty ? nil : active.joined(separator: "\n")
    }
}

/// Minimal WebVTT reader for resolver sidecar captions (YouTube timedtext `fmt=vtt`).
public enum WebVTTParser {
    public static func parse(_ source: String) -> [CaptionCue] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [CaptionCue] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timingIndex].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = timestamp(parts[0].trimmingCharacters(in: .whitespaces)),
                  let endToken = parts[1].trimmingCharacters(in: .whitespaces).split(separator: " ").first,
                  let end = timestamp(String(endToken)),
                  end > start else { continue }
            let text = lines[(timingIndex + 1)...]
                .joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            cues.append(CaptionCue(start: start, end: end, text: text))
        }
        return cues.sorted { $0.start < $1.start }
    }

    /// `hh:mm:ss.ttt` or `mm:ss.ttt`.
    static func timestamp(_ token: String) -> Double? {
        let fields = token.split(separator: ":").map { Double($0) }
        guard (2...3).contains(fields.count), fields.allSatisfy({ $0 != nil }) else { return nil }
        return fields.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }
}

/// Pluggable player backend protocol.
/// Baseline for YouTube is `AVPlayerPlaybackEngine` (HLS/fMP4 hardware decode, low RAM, Match Content).
/// Kept behind this protocol so `libmpv` can be swapped/benchmarked later if 4K VP9/AV1 needs it.
@MainActor
public protocol PlaybackEngine: AnyObject {
    var snapshot: PlaybackSnapshot { get }
    var onSnapshotChange: ((PlaybackSnapshot) -> Void)? { get set }
    var onFirstFrame: ((Int) -> Void)? { get set }
    var onDidSeek: ((Double) -> Void)? { get set }
    var onHeadphoneResume: (() -> Void)? { get set }

    func load(url: URL, headers: [String: String], startPosition: Double, title: String, channel: String,
              qualityLabel: String, asset: AVURLAsset?, shouldStartPaused: () -> Bool)
    func play()
    func pause()
    func togglePlayPause()
    func seek(to seconds: Double)
    func setRate(_ rate: Float)
    func stop()
    func makePlayerView() -> PlatformView
    /// Set before `load`, it gives each audio track its volume. `gliding` hides the change while one plays.
    func setLoudness(_ loudness: AudioLoudness, gliding: Bool)
    /// The audio track that plays, once known.
    var playingLoudness: AudioLoudness.Track? { get }
    /// Whether a limiter holds the peaks of what plays, so that it can be raised past them.
    var limitsPeaks: Bool { get }
    /// Whether enough is buffered for other requests not to hold playback up.
    var hasSpareBuffer: Bool { get }
    /// Resolver sidecar captions for the loaded video; merged with the item's embedded `.legible` options.
    func selectAudioTrack(id: String?)
    func setSidecarCaptionTracks(_ tracks: [CaptionTrack])
    /// Selects a track from `snapshot.captionTracks`, or turns captions off with `nil`. Unknown IDs are ignored.
    func selectCaptionTrack(id: String?)
    /// Plays the exact option from `snapshot.qualityOptions`, or returns
    /// to Auto with `nil`, from the moment it plays now. Unknown labels are ignored.
    func selectQuality(label: String?, shouldStartPaused: () -> Bool)
}

/// Native `AVPlayer` implementation for tvOS and macOS:
/// - Exclusive `.playback` + `.longFormAudio` `AVAudioSession` (AirPods/CEC buttons stay bound here)
/// - `beginReceivingRemoteControlEvents()` + `MPNowPlayingInfoCenter`
/// - Guarded `AVDisplayManager` Match Content (linked via `-Wl,-needed_framework,AVKit`)
/// - Clean EOF vs network stall vs manual seek-past-end classification
@MainActor
public final class AVPlayerPlaybackEngine: NSObject, PlaybackEngine {
    public private(set) var snapshot = PlaybackSnapshot()
    public var onSnapshotChange: ((PlaybackSnapshot) -> Void)?
    public var onFirstFrame: ((Int) -> Void)?
    public var onDidSeek: ((Double) -> Void)?
    public var onHeadphoneResume: (() -> Void)?

    /// Replaced after the system restarts its media services, which leaves the old one unable
    /// to play (see `handleMediaServicesReset`).
    private var player = AVPlayer()
    private var mediaServicesWereReset = false
    private let hostView = PlayerSurfaceView()
    var nextPreparedPlayer: PreparedAVPlayer?
    /// The last good picture while a replacement item loads, so quality changes never go black.
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var bufferObservation: NSKeyValueObservation?
    private var readyDisplayObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var accessLogObserver: NSObjectProtocol?
    private var presentationSizeObservation: NSKeyValueObservation?
    /// Keep the original ladder for Auto and for later changes, even when the playing asset
    /// only contains the viewer's chosen resolution.
    private var qualitySource: AVURLAsset?
    private var qualityMenu: QualityMenu?
    private var playbackUserAgent: String?
    private var fixedAsset: YouTubeTVPlayableAsset?
    private var installedQuality: String?
    private var qualityTask: Task<Void, Never>?
    private var awaitingFixedItem = false
    private var retriedQuality = false
    private var canRenewQuality = false
    private weak var recoveringItem: AVPlayerItem?
    var needsQualityReplacement: Bool { awaitingFixedItem || recoveringItem != nil }
    var onQualityRefresh: ((String?) async -> Bool)?
    var recheckQualityPause: (() -> Bool)?
    private var preferredAudio: AVMediaSelectionOption?
    /// After a quality change, the playhead stays here until the new item plays past it.
    private var heldPositionSeconds: Double?

    private var loadStartedAt: CFTimeInterval?
    private(set) var startupTiming: DiagnosticsTrace.AVPlayerTiming?
    private let firstFrameDisplay = FirstFrameDisplay()
    private var didReportFirstFrame = false
    private var displayMatchTask: Task<Void, Never>?
    /// Fails a video that has not started within `startTimeLimit` of `load`.
    private var startLimitTask: Task<Void, Never>?
    /// AVPlayer waits on a media request that gets no answer for as long as the network holds it,
    /// a minute and more, with the viewer on the loading screen. After this the video fails with
    /// Retry instead. A slow but working connection starts well within it.
    static let startTimeLimit: Duration = .seconds(20)
    private var pendingSeekSeconds: Double?
    private var isSeekInFlight = false
    private var seekGeneration = 0
    private var lastManualSeekAt: Date?
    private var stallWatch = PlaybackStallWatch()
    private var stallWatchTask: Task<Void, Never>?
    #if os(macOS)
    private var clockWatch = StoppedClockWatch()
    private var clockWatchTask: Task<Void, Never>?
    #endif
    private let headphones = HeadphonePlayback()
    private var mediaResetObserver: NSObjectProtocol?
    private var desiredRate: Float = 1.0
    private var currentTitle: String = ""
    private var currentChannel: String = ""

    // Captions: the user's explicit choice outlives quality switches and carries to the next video when the ID matches.
    private var sidecarTracks: [CaptionTrack] = []
    private var embeddedCaptionTracks: [PlaybackCaptionTrack] = []
    private var embeddedOptions: [String: AVMediaSelectionOption] = [:]
    /// The item's audio tracks, to find the forced subtitles that go with the one playing.
    private var audibleGroup: AVMediaSelectionGroup?
    private var audibleOptions: [String: AVMediaSelectionOption] = [:]
    /// The playlist's own names. `displayName` is only the language, so two German tracks share it.
    private var audibleNames: [String: String] = [:]
    private var selectionObserver: NSObjectProtocol?
    var audioFallbackLanguages: [String] = []
    private var loudness = AudioLoudness()
    /// The playing track's name in the playlist, or until that is known, the languages asked for.
    private var playingAudio: (name: String?, languages: [String]) = (nil, [])
    #if os(macOS)
    /// Every item of a video shares it, through quality changes, renewals and sound outputs.
    private var level = SoundLevel()
    private lazy var gain = PlaybackGain { [weak self] in
        guard let self else { return }
        // Only one of the two, or sound would be raised twice.
        level.set(decibels: limitsPeaks ? $0 : 0)
        player.volume = limitsPeaks ? 1 : Float(pow(10, $0 / 20))
    }
    public private(set) var limitsPeaks = true
    /// The item with a tap that may still stop it.
    private weak var tappedItem: AVPlayerItem?
    private var outputObserver: NSObjectProtocol?
    #else
    /// Whether tvOS lets a tap reach streamed sound isn't known.
    public let limitsPeaks = false
    /// The player keeps it through quality changes, renewals and sound outputs. Above 1 it amplifies.
    private lazy var gain = PlaybackGain { [weak self] in self?.player.volume = Float(pow(10, $0 / 20)) }
    #endif
    var nextAudioLanguage: String?
    var nextQualityLabel: String?
    private var legibleGroup: AVMediaSelectionGroup?
    private var hasUserCaptionChoice = false
    private var preferredCaptionID: String?
    private var activeSidecarID: String?
    private var sidecarCues: [CaptionCue] = []
    private var captionLoadGeneration = 0
    /// Hands over the item's own subtitles as text, in place of `AVPlayerLayer` drawing them at
    /// the bottom of the picture, under the playback bar and the panels.
    private var legibleOutput: (item: AVPlayerItem, output: AVPlayerItemLegibleOutput)?
    /// The item's own subtitle for the moment playing now, as the output last gave it, whether or
    /// not it is to show (see `refreshEmbeddedCaption`).
    private var embeddedCue: [PlaybackCaptionRun] = []

    public override init() {
        // tvOS decodes VP9 only once the app registers its supplemental decoder, and YouTube's
        // 1440p and 2160p HLS variants are VP9. Register before the first item is loaded.
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        hostView.playerLayer.player = player
        hostView.playerLayer.videoGravity = .resizeAspect
        installObservers()
        #if os(tvOS)
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        }
        #endif
        stallWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.checkForStall()
            }
        }
        #if os(macOS)
        clockWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: StoppedClockWatch.interval)
                self?.resumeStoppedByTap()
                self?.restartStoppedClock()
            }
        }
        outputObserver = NotificationCenter.default.addObserver(forName: SoundOutput.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.outputChanged() }
        }
        #endif
    }

    isolated deinit {
        qualityTask?.cancel()
        firstFrameDisplay.cancel()
        headphones.stop()
        stallWatchTask?.cancel()
        #if os(macOS)
        clockWatchTask?.cancel()
        if let outputObserver { NotificationCenter.default.removeObserver(outputObserver) }
        #endif
        if let mediaResetObserver { NotificationCenter.default.removeObserver(mediaResetObserver) }
    }

    // MARK: - Recovering from a stopped video

    /// AVPlayer may already have set its rate to zero before the route change arrives.
    private var playingIntent: Bool? {
        let item = player.currentItem
        guard !mediaServicesWereReset, item != nil || awaitingFixedItem,
              item?.status != .failed || recoveringItem === item || qualityTask != nil else { return nil }
        switch snapshot.phase {
        case .loading, .playing, .buffering: return true
        case .paused: return false
        case .idle, .failed, .ended: return nil
        }
    }

    /// Whether the video should be moving now and has what it needs to: it has shown a picture,
    /// is meant to play, no seek is under way, and media is loaded past where it stands. A video
    /// waiting on the network is left to AVPlayer, which carries on once the data comes, as it
    /// did before; one that stands still with media in hand is the stuck case.
    private var wantsToPlay: Bool {
        guard let item = player.currentItem, didReportFirstFrame, !isSeekInFlight, pendingSeekSeconds == nil else { return false }
        switch snapshot.phase {
        case .playing, .buffering: break
        default: return false
        }
        let now = player.currentTime().seconds
        guard now.isFinite else { return false }
        return item.loadedTimeRanges.contains { value in
            let range = value.timeRangeValue
            return range.start.seconds <= now + 0.5 && (range.start + range.duration).seconds >= now + Self.stallMediaAhead
        }
    }

    /// Media loaded this far past the playhead means the player has something to play.
    static let stallMediaAhead: Double = 2

    private func checkForStall() {
        let position = player.currentTime().seconds
        switch stallWatch.observe(position: position.isFinite ? position : 0, wantsToPlay: wantsToPlay, now: Date()) {
        case .none:
            break
        case .nudge:
            ProfileTrace.event("stallNudge", ["position": position])
            // Take the audio again and restart the pipeline where it stands: an output the system
            // dropped (AirPods that connected and went) leaves the player waiting on it.
            activateExclusiveAudioSession()
            let item = player.currentItem
            let generation = seekGeneration
            player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor in
                    // Only for the same video, still meant to play: not a seek another replaced,
                    // nor one the viewer paused or left while it ran. Not `wantsToPlay`: the seek
                    // can drop the media loaded ahead, and the restart was then skipped.
                    guard finished, let self, self.player.currentItem === item, self.seekGeneration == generation,
                          !self.isSeekInFlight, self.pendingSeekSeconds == nil
                    else { return }
                    switch self.snapshot.phase {
                    case .playing, .buffering: self.player.rate = self.desiredRate
                    default: break
                    }
                }
            }
        case .fail:
            ProfileTrace.event("stallFail", ["position": position])
            player.pause()
            if position.isFinite { snapshot.positionSeconds = position }
            snapshot.phase = .failed("Playback stopped and did not start again.")
            emitSnapshot()
        }
    }

    #if os(macOS)
    /// Has an item play through the limiter where the output can, and at the player's volume where it can't.
    private func routeSound(of item: AVPlayerItem) {
        let didLimit = limitsPeaks
        limitsPeaks = SoundOutput.shared.takesTap
        if limitsPeaks {
            if item.audioMix == nil { level.apply(to: item) }
            tappedItem = item
        } else {
            item.audioMix = nil
        }
        if limitsPeaks != didLimit { applyGain() }
    }

    private func outputChanged() {
        guard let item = player.currentItem, SoundOutput.shared.takesTap != limitsPeaks else { return }
        let place = player.currentTime()
        routeSound(of: item)
        resumeStoppedByTap()
        // A paused item moves on a little with a new mix.
        if playingIntent == false, item.status == .readyToPlay, !isSeekInFlight, pendingSeekSeconds == nil {
            performPlayerSeek(to: place.seconds, notifySeekCallback: false)
        }
    }

    /// A tap can stop the player without an error, also a moment after it was taken off. The video goes on without it.
    private func resumeStoppedByTap() {
        guard let item = player.currentItem, item === tappedItem, player.rate == 0, playingIntent == true,
              item.status == .readyToPlay, !awaitingFixedItem, qualityTask == nil,
              // At its end, a video stops by itself.
              !(item.duration.seconds - player.currentTime().seconds < 0.5) else { return }
        Task { await DiagnosticsTrace.shared.addNote("AVPlayer stopped by the limiter's tap") }
        tappedItem = nil
        if limitsPeaks {
            SoundOutput.shared.tapFailed()
            routeSound(of: item)
        }
        player.rate = desiredRate
    }

    private func restartStoppedClock() {
        let position = player.currentTime().seconds
        guard clockWatch.needsRestart(position: position, saysPlaying: wantsToPlay && qualityTask == nil && player.timeControlStatus == .playing),
              let asset = player.currentItem?.asset as? AVURLAsset else { return }
        Task { await DiagnosticsTrace.shared.addNote("AVPlayer clock restarted") }
        replaceQualityItem(asset: asset, handle: fixedAsset)
    }
    #endif

    #if os(tvOS)
    /// The system restarted its audio and video services. The player in hand cannot play any
    /// more: the video stops with Retry, and the next load builds a new player.
    func handleMediaServicesReset() {
        ProfileTrace.event("mediaServicesReset", [:])
        mediaServicesWereReset = true
        headphones.stop()
        guard player.currentItem != nil else { return }
        player.pause()
        snapshot.phase = .failed("The Apple TV restarted its audio and video. Try again.")
        emitSnapshot()
    }
    #endif

    public func makePlayerView() -> PlatformView {
        hostView
    }

    #if os(tvOS)
    private func captureTransitionFrame() {
        let image = AVPlayerItemVideoOutput()
        image.setDelegate(nil, queue: nil)
        if let item = player.currentItem {
            item.add(image)
            let time = item.currentTime()
            if image.hasNewPixelBuffer(forItemTime: time), let buffer = image.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                let ci = CIImage(cvPixelBuffer: buffer)
                let context = CIContext()
                if let cg = context.createCGImage(ci, from: ci.extent) {
                    snapshot.transitionImage = PlatformImage(cgImage: cg)
                }
                emitSnapshot()
            }
            item.remove(image)
        }
    }
    #endif

    /// Removes the transition picture only once AVPlayer has a replacement frame.
    private func clearTransitionFrameIfReady() {
        guard hostView.playerLayer.isReadyForDisplay else { return }
        snapshot.transitionImage = nil
        emitSnapshot()
    }

    public func load(
        url: URL,
        headers: [String: String] = [:],
        startPosition: Double = 0,
        title: String,
        channel: String,
        qualityLabel: String,
        asset: AVURLAsset? = nil,
        shouldStartPaused: () -> Bool = { false }
    ) {
        #if os(tvOS)
        if player.currentItem != nil { captureTransitionFrame() }
        #else
        clockWatch = StoppedClockWatch()
        #endif
        tearDownItemObservers()
        let prepared = mediaServicesWereReset || nextAudioLanguage != nil || nextQualityLabel != nil ? nil : nextPreparedPlayer
        nextPreparedPlayer = nil
        let warmed = prepared?.take()
        if let warmed {
            replacePlayer(with: warmed)
            #if os(macOS)
            if let prepared { level = prepared.level }
            #endif
        } else if mediaServicesWereReset {
            replacePlayer(with: AVPlayer())
            PlaybackPlatform.setPlaybackCategory()
            mediaServicesWereReset = false
        }
        activateExclusiveAudioSession()

        currentTitle = title
        currentChannel = channel
        loadStartedAt = CACurrentMediaTime()
        didReportFirstFrame = false
        seekGeneration += 1
        isSeekInFlight = false
        let clampedStart = max(0, startPosition)
        startupTiming = .init(adopted: warmed != nil, resuming: clampedStart > 0.5)
        let alreadyPositioned = warmed != nil && prepared?.positioned == true
        pendingSeekSeconds = clampedStart > 0.5 && !alreadyPositioned ? clampedStart : nil
        heldPositionSeconds = nil

        let item: AVPlayerItem
        if let current = warmed?.currentItem {
            item = current
            ProfileTrace.event("adopt")
        } else {
            item = PreparedAVPlayer.makeItem(url: url, headers: headers, asset: asset)
            PreparedAVPlayer.configureAudio(player, preferred: nextAudioLanguage, fallback: audioFallbackLanguages)
        }
        #if os(macOS)
        routeSound(of: item)
        #endif
        applyLoudness(track: nil, languages: [nextAudioLanguage, PlaybackAudioTrack.appLanguage].compactMap { $0 } + audioFallbackLanguages)
        nextAudioLanguage = nil

        snapshot = PlaybackSnapshot()
        snapshot.phase = .loading
        snapshot.positionSeconds = clampedStart
        snapshot.rate = desiredRate
        snapshot.activeQualityLabel = qualityLabel
        snapshot.selectedQualityLabel = nextQualityLabel
        nextQualityLabel = nil
        resetQuality()
        qualitySource = item.asset as? AVURLAsset
        playbackUserAgent = headers.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
        resetItemCaptions()
        snapshot.captionTracks = sidecarTracks.map(PlaybackCaptionTrack.sidecar)

        // A Retry or HDR change can carry a fixed choice into a new delivery. Installing
        // the unrestricted item even while paused would let AVPlayer fetch another size.
        if let fixed = snapshot.selectedQualityLabel {
            player.pause()
            player.replaceCurrentItem(with: nil)
            awaitingFixedItem = true
            canRenewQuality = true
            applyQuality(fixed)
        } else {
            observeItem(item)
            if let target = pendingSeekSeconds {
                if warmed == nil {
                    startAt(target, item: item)
                } else if let seek = prepared?.initialSeek {
                    startAt(target, item: item, seek: seek)
                }
            }
            if warmed == nil {
                player.pause()
                player.replaceCurrentItem(with: item)
            }
        }
        headphones.start(
            isPlaying: { [weak self] in self?.playingIntent },
            setPlaying: { [weak self] playing in
                if playing {
                    self?.onHeadphoneResume?()
                    self?.resume()
                } else {
                    self?.pause()
                }
            }
        )
        if shouldStartPaused() {
            snapshot.phase = .paused
        } else if !awaitingFixedItem {
            if alreadyPositioned, item.status == .readyToPlay {
                // The first snapshot can show the controls without constructing a loading backdrop.
                snapshot.phase = .playing
            }
            player.rate = desiredRate
        }
        emitSnapshot()
        updateNowPlayingInfo()

        startLimitTask?.cancel()
        startLimitTask = Task { [weak self] in
            try? await Task.sleep(for: Self.startTimeLimit)
            // An item that became ready while the app was suspended may not have reported it yet.
            guard !Task.isCancelled, let self, self.player.currentItem?.status != .readyToPlay,
                  case .loading = self.snapshot.phase else { return }
            self.qualityTask?.cancel()
            self.awaitingFixedItem = false
            self.tearDownItemObservers()
            self.player.replaceCurrentItem(with: nil)
            self.snapshot.phase = .failed("The video took too long to start.")
            self.emitSnapshot()
        }
    }

    public func play() {
        headphones.cancelResume()
        activateExclusiveAudioSession()
        resume()
    }

    private func resume() {
        if !awaitingFixedItem { player.rate = desiredRate }
        if case .paused = snapshot.phase {
            snapshot.phase = awaitingFixedItem || player.currentItem?.status == .unknown ? .loading : .playing
            emitSnapshot()
        }
        updateNowPlayingInfo()
    }

    public func pause() {
        headphones.cancelResume()
        guard playingIntent != nil else { return }
        player.pause()
        snapshot.phase = .paused
        emitSnapshot()
        updateNowPlayingInfo()
    }

    public func togglePlayPause() {
        if playingIntent == true {
            pause()
        } else {
            play()
        }
    }

    public func seek(to seconds: Double) {
        let clamped = max(0, snapshot.durationSeconds > 0 ? min(snapshot.durationSeconds, seconds) : seconds)
        lastManualSeekAt = Date()
        snapshot.positionSeconds = clamped
        snapshot.isSeeking = true
        // The item's own subtitle belongs to the place left. The output clears it too, but only
        // once the seek is under way; the one for the place reached arrives after it.
        embeddedCue = []
        refreshEmbeddedCaption()
        emitSnapshot()

        guard let item = player.currentItem, item.status == .readyToPlay else {
            // A phone seek can replace a resume while the playlist is still loading.
            // Only a missing item (e.g. while selecting fixed quality) has to wait.
            seekGeneration += 1
            isSeekInFlight = false
            if let item = player.currentItem, item.status == .unknown {
                startAt(clamped, item: item)
            } else {
                pendingSeekSeconds = clamped
            }
            return
        }

        pendingSeekSeconds = nil
        performPlayerSeek(to: clamped, notifySeekCallback: true)
    }

    private func startAt(_ position: Double, item: AVPlayerItem, seek: InitialItemSeek? = nil) {
        let generation = seekGeneration
        let seek = seek ?? InitialItemSeek(item: item, seconds: position)
        pendingSeekSeconds = nil
        heldPositionSeconds = nil
        isSeekInFlight = true
        seek.onFinish = { [weak self, weak item] finished in
            guard let self, let item, player.currentItem === item, seekGeneration == generation else { return }
            isSeekInFlight = false
            if !finished {
                // A canceled initial seek still needs the normal ready-time seek.
                if item.status == .readyToPlay {
                    let end = item.duration.seconds
                    performPlayerSeek(to: end.isFinite && end > 0 ? min(position, end) : position, notifySeekCallback: true)
                } else {
                    pendingSeekSeconds = position
                }
                return
            }
            snapshot.isSeeking = false
            heldPositionSeconds = position
            emitSnapshot()
            guard player.currentItem === item, seekGeneration == generation else { return }
            scheduleFirstFrame()
            onDidSeek?(position)
        }
    }

    private func performPlayerSeek(to seconds: Double, notifySeekCallback: Bool) {
        let clamped = max(0, snapshot.durationSeconds > 0 ? min(snapshot.durationSeconds, seconds) : seconds)
        heldPositionSeconds = nil
        seekGeneration += 1
        let gen = seekGeneration
        isSeekInFlight = true
        snapshot.positionSeconds = clamped
        snapshot.isSeeking = true

        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekGeneration == gen else { return }
                self.isSeekInFlight = false
                self.snapshot.isSeeking = false
                let actual = self.player.currentTime().seconds
                if actual.isFinite, actual >= 0 {
                    self.snapshot.positionSeconds = actual
                } else {
                    self.snapshot.positionSeconds = clamped
                }
                // A rewind from EOF leaves AVPlayer paused without a rate change notification.
                if finished, case .ended(.verifiedAudioVideoEnd) = self.snapshot.phase,
                   self.snapshot.positionSeconds < self.snapshot.durationSeconds {
                    self.snapshot.phase = self.player.rate == 0 ? .paused : .playing
                }
                self.refreshCaptionText()
                self.emitSnapshot()
                self.scheduleFirstFrame()
                self.updateNowPlayingInfo()
                if finished && notifySeekCallback {
                    self.onDidSeek?(self.snapshot.positionSeconds)
                }
            }
        }
    }

    public func setRate(_ rate: Float) {
        desiredRate = max(0.5, min(2.0, rate))
        snapshot.rate = desiredRate
        if player.rate > 0 {
            player.rate = desiredRate
        }
        emitSnapshot()
        updateNowPlayingInfo()
    }

    public func stop() {
        startLimitTask?.cancel()
        loadStartedAt = nil
        gain.endGlide()
        headphones.stop()
        tearDownItemObservers()
        seekGeneration += 1
        pendingSeekSeconds = nil
        isSeekInFlight = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        PlaybackPlatform.releaseAudio()
        clearDisplayCriteria()
        resetItemCaptions()
        sidecarTracks = []
        snapshot.captionTracks = []
        snapshot.selectedCaptionTrackID = nil
        resetQuality()
        snapshot.qualityOptions = []
        snapshot.selectedQualityLabel = nil
        snapshot.playingQualityLabel = nil
        snapshot.phase = .ended(.userStopped)
        emitSnapshot()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - Captions

    public func setSidecarCaptionTracks(_ tracks: [CaptionTrack]) {
        sidecarTracks = tracks
        reconcileCaptionTracks()
    }

    public func selectCaptionTrack(id: String?) {
        if let id, !snapshot.captionTracks.contains(where: { $0.id == id }) { return }
        hasUserCaptionChoice = true
        preferredCaptionID = id
        applyCaptionSelection(id)
    }

    private func resetMediaGroups() {
        legibleGroup = nil
        embeddedOptions = [:]
        audibleGroup = nil
        audibleOptions = [:]
        audibleNames = [:]
        // The previous item's audio IDs cannot be selected on the replacement.
        snapshot.audioTracks = []
        snapshot.selectedAudioTrackID = nil
        embeddedCaptionTracks = []
        embeddedCue = []
    }

    private func resetItemCaptions() {
        resetMediaGroups()
        activeSidecarID = nil
        sidecarCues = []
        captionLoadGeneration += 1
        snapshot.selectedCaptionTrackID = nil
        snapshot.captionText = nil
        snapshot.captionRuns = []
    }

    private func discoverEmbeddedCaptions(for item: AVPlayerItem) {
        Task {
            let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            let audible = try? await item.asset.loadMediaSelectionGroup(for: .audible)
            var names: [String: String] = [:]
            for (index, option) in (audible?.options ?? []).enumerated() {
                let titles = AVMetadataItem.metadataItems(from: option.commonMetadata, filteredByIdentifier: .commonIdentifierTitle)
                names["audio_\(index)"] = try? await titles.first?.load(.stringValue)
            }
            guard player.currentItem === item else { return }
            audibleGroup = audible
            audibleNames = names
            if let audible {
                audibleOptions = Dictionary(uniqueKeysWithValues: audible.options.enumerated().map { index, option in
                    ("audio_\(index)", option)
                })
                snapshot.audioTracks = audible.options.enumerated().map { index, option in
                    PlaybackAudioTrack(id: "audio_\(index)", label: option.displayName,
                                       languageCode: option.extendedLanguageTag)
                }
                // YouTube often puts the original last, below the visible Settings rows.
                let language = PlaybackAudioTrack.appLanguage
                snapshot.audioTracks.sort {
                    PlaybackAudioTrack.matches($0.languageCode, language) && !PlaybackAudioTrack.matches($1.languageCode, language)
                }
                // A new master owns different selection groups. Playlist indexes can change
                // when the selected variant references a different rendition group.
                if let preferredAudio, let match = matchingAudio(preferredAudio, in: audible) {
                    item.select(match, in: audible)
                }
                refreshAudioSelection()
            } else {
                snapshot.audioTracks = []
                snapshot.selectedAudioTrackID = nil
            }
            if let group {
                var unlisted: [AVMediaCharacteristic] = [.containsOnlyForcedSubtitles]
                #if os(macOS)
                // macOS adds a transcription of its own to a video without subtitles and turns it on.
                unlisted.append(AVMediaCharacteristic(rawValue: "com.apple.machine-generated"))
                #endif
                let options = AVMediaSelectionGroup.mediaSelectionOptions(
                    from: group.options, withoutMediaCharacteristics: unlisted
                )
                var tracks: [PlaybackCaptionTrack] = []
                var map: [String: AVMediaSelectionOption] = [:]
                for option in options {
                    let tag = option.extendedLanguageTag ?? option.locale?.identifier ?? option.displayName
                    var id = "embedded:\(tag)"
                    var n = 2
                    while map[id] != nil { id = "embedded:\(tag)#\(n)"; n += 1 }
                    map[id] = option
                    tracks.append(PlaybackCaptionTrack(id: id, label: option.displayName, languageCode: option.extendedLanguageTag, isEmbedded: true))
                }
                legibleGroup = group
                embeddedOptions = map
                embeddedCaptionTracks = tracks
            }
            reconcileCaptionTracks()
        }
    }

    public func selectAudioTrack(id: String?) {
        guard let group = audibleGroup, let item = player.currentItem else { return }
        if let id {
            guard let option = audibleOptions[id] else { return }
            preferredAudio = option
            item.select(option, in: group)
        } else {
            preferredAudio = nil
            PreparedAVPlayer.configureAudio(player, preferred: nil, fallback: audioFallbackLanguages)
            item.selectMediaOptionAutomatically(in: group)
        }
        refreshAudioSelection()
    }

    private func matchingAudio(_ option: AVMediaSelectionOption, in group: AVMediaSelectionGroup) -> AVMediaSelectionOption? {
        if let match = group.mediaSelectionOption(withPropertyList: option.propertyList()) { return match }
        let sameLanguage = group.options.filter { $0.extendedLanguageTag == option.extendedLanguageTag }
        return sameLanguage.first { $0.displayName == option.displayName } ?? sameLanguage.first
    }

    private func refreshAudioSelection() {
        guard let group = audibleGroup, let item = player.currentItem else { return }
        let id = item.currentMediaSelection.selectedMediaOption(in: group)
            .flatMap { selected in audibleOptions.first { $0.value == selected }?.key }
        guard id != snapshot.selectedAudioTrackID else { return }
        snapshot.selectedAudioTrackID = id
        if let playing = snapshot.audioTracks.first(where: { $0.id == id }) {
            applyLoudness(track: audibleNames[playing.id], languages: [playing.languageCode].compactMap { $0 })
        }
        emitSnapshot()
    }

    private func applyLoudness(track: String?, languages: [String]) {
        playingAudio = (track, languages)
        applyGain()
    }

    private func applyGain(gliding: Bool = false) {
        gain.set(loudness.gain(for: playingLoudness, limited: limitsPeaks), gliding: gliding, limited: limitsPeaks)
    }

    public var playingLoudness: AudioLoudness.Track? {
        loudness.track(playingAudio.name, languages: playingAudio.languages)
    }

    public func setLoudness(_ loudness: AudioLoudness, gliding: Bool) {
        self.loudness = loudness
        applyGain(gliding: gliding)
    }

    public var hasSpareBuffer: Bool {
        snapshot.bufferedSeconds >= min(snapshot.positionSeconds + (limitsPeaks ? 2 : 10), snapshot.durationSeconds - 1)
    }

    /// Rebuilds the track list and re-applies the user's choice (or mirrors AVFoundation's automatic pick).
    private func reconcileCaptionTracks() {
        snapshot.captionTracks = PlaybackCaptionTrack.merged(embedded: embeddedCaptionTracks, sidecars: sidecarTracks)
        let desired: String?
        if hasUserCaptionChoice {
            desired = preferredCaptionID.flatMap { id in snapshot.captionTracks.contains { $0.id == id } ? id : nil }
        } else if let group = legibleGroup, let selected = player.currentItem?.currentMediaSelection.selectedMediaOption(in: group) {
            desired = embeddedOptions.first { $0.value == selected }?.key
        } else {
            desired = nil
        }
        applyCaptionSelection(desired)
    }

    private func applyCaptionSelection(_ id: String?) {
        snapshot.selectedCaptionTrackID = id
        if let group = legibleGroup, let item = player.currentItem {
            let playing = item.currentMediaSelection.selectedMediaOption(in: group)
            if let id, let option = embeddedOptions[id] {
                item.select(option, in: group)
            } else if id == nil, let forced = forcedOption(in: group, of: item) {
                // Off: the forced subtitles stay, as they do in every player.
                item.select(forced, in: group)
            } else if group.allowsEmptySelection {
                item.select(nil, in: group)
            }
            // The subtitle the output last gave is the playing track's: kept while that track
            // plays on, as when the choice follows the system's, and dropped with it.
            if item.currentMediaSelection.selectedMediaOption(in: group) != playing { embeddedCue = [] }
        }
        if let id, let track = sidecarTracks.first(where: { PlaybackCaptionTrack.sidecar($0).id == id }) {
            if activeSidecarID != id { loadSidecarCues(track, id: id) }
        } else {
            activeSidecarID = nil
            sidecarCues = []
            captionLoadGeneration += 1
            refreshEmbeddedCaption()
        }
        emitSnapshot()
    }

    private func loadSidecarCues(_ track: CaptionTrack, id: String) {
        activeSidecarID = id
        sidecarCues = []
        snapshot.captionText = nil
        snapshot.captionRuns = []
        captionLoadGeneration += 1
        let generation = captionLoadGeneration
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: track.url),
                  let text = String(data: data, encoding: .utf8) else { return }
            let cues = WebVTTParser.parse(text)
            guard captionLoadGeneration == generation else { return }
            sidecarCues = cues
            refreshCaptionText()
            emitSnapshot()
        }
    }

    private func refreshCaptionText() {
        guard activeSidecarID != nil else { return }
        snapshot.captionText = CaptionCue.text(at: snapshot.positionSeconds, in: sidecarCues)
    }

    /// The item's own subtitle for the moment playing now; none when the last one ends.
    private func showEmbeddedCaption(_ runs: [PlaybackCaptionRun], from output: AVPlayerItemLegibleOutput) {
        guard legibleOutput?.output === output else { return }
        embeddedCue = runs
        let shown = snapshot.captionRuns
        refreshEmbeddedCaption()
        if snapshot.captionRuns != shown { emitSnapshot() }
    }

    /// The forced subtitles that go with the audio playing: the lines a film needs whatever the
    /// viewer chose, such as speech in another language or a sign. The app does not offer them as
    /// a track; they play when no subtitles are chosen. Nil when the stream has none.
    private func forcedOption(in group: AVMediaSelectionGroup, of item: AVPlayerItem) -> AVMediaSelectionOption? {
        let forced = group.options.filter { $0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
        guard !forced.isEmpty else { return nil }
        // AVFoundation matches them to the audio itself. Its choice is taken where it is a
        // forced track; it is a full one when the system's setting asks for subtitles always.
        item.selectMediaOptionAutomatically(in: group)
        if let automatic = item.currentMediaSelection.selectedMediaOption(in: group), forced.contains(automatic) {
            return automatic
        }
        let audio = audibleGroup.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
        if let language = audio?.locale?.language.languageCode {
            return forced.first { $0.locale?.language.languageCode == language }
        }
        // The audio names no language, as a stream with one unlabelled audio track does not:
        // the forced track in the viewer's own language, by their order of preference.
        return AVMediaSelectionGroup.mediaSelectionOptions(
            from: forced,
            filteredAndSortedAccordingToPreferredLanguages: Locale.preferredLanguages
        ).first
    }

    /// Whether the item's own subtitles are to show: those of the track the viewer chose, or the
    /// system chose for them, while it is the track the item plays. Off shows only forced
    /// subtitles, and none of a full track, also when the stream does not let its track be turned
    /// off. A chosen sidecar track shows its own cues instead.
    private var showsEmbeddedCues: Bool {
        guard activeSidecarID == nil, let group = legibleGroup, let item = player.currentItem,
              let playing = item.currentMediaSelection.selectedMediaOption(in: group) else { return false }
        if let id = snapshot.selectedCaptionTrackID { return embeddedOptions[id] == playing }
        return playing.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
    }

    /// Puts the item's own subtitle in the snapshot, or takes it out when it is not to show.
    /// A chosen sidecar track's cues come from `refreshCaptionText` instead.
    private func refreshEmbeddedCaption() {
        guard activeSidecarID == nil else { return }
        let runs = showsEmbeddedCues ? embeddedCue : []
        snapshot.captionRuns = runs
        snapshot.captionText = runs.isEmpty ? nil : runs.map(\.text).joined()
    }

    // MARK: - Quality

    private func resetQuality() {
        qualityTask?.cancel()
        qualityTask = nil
        awaitingFixedItem = false
        retriedQuality = false
        canRenewQuality = false
        recoveringItem = nil
        fixedAsset = nil
        installedQuality = nil
        qualitySource = nil
        playbackUserAgent = nil
        preferredAudio = nil
        qualityMenu = nil
    }

    public func selectQuality(label: String?, shouldStartPaused: () -> Bool) {
        guard label != snapshot.selectedQualityLabel,
              label.map({ qualityMenu?.urls[$0] != nil }) ?? true else { return }
        if playingIntent == true, shouldStartPaused() { pause() }
        retriedQuality = false
        canRenewQuality = true
        snapshot.selectedQualityLabel = label
        applyQuality(label)
        emitSnapshot()
    }

    private func applyQuality(_ label: String?) {
        qualityTask?.cancel()
        qualityTask = nil
        guard let source = qualitySource else { return }
        guard let label else {
            if fixedAsset != nil || recoveringItem != nil || awaitingFixedItem { replaceQualityItem(asset: source, handle: nil) }
            return
        }
        // Keep the playing item until the new master is available. A newer choice, Stop or
        // another video cancels this task before it can replace the item.
        qualityTask = Task { [weak self, playbackUserAgent, qualityMenu, awaitingFixedItem] in
            do {
                let menu: QualityMenu
                if let qualityMenu { menu = qualityMenu }
                else { menu = try await QualityMenu(asset: source) }
                try Task.checkCancellation()
                let selection = try await menu.select(
                    label, in: source, userAgent: playbackUserAgent, replacingUnavailable: awaitingFixedItem
                )
                guard !Task.isCancelled, let self, qualitySource === source else { return }
                qualityTask = nil
                self.qualityMenu = menu
                snapshot.qualityOptions = menu.options
                snapshot.selectedQualityLabel = selection.label
                replaceQualityItem(asset: selection.handle?.makeAVAsset() ?? source, handle: selection.handle)
            } catch {
                guard !Task.isCancelled, let self, qualitySource === source else { return }
                qualityTask = nil
                if !recoverQuality() { finishFailedSelection() }
            }
        }
    }

    /// Retry a transient read once, then request one fresh delivery for the viewer's choice.
    /// A renewed asset inherits the choice without starting another renewal loop.
    private func recoverQuality() -> Bool {
        if let label = snapshot.selectedQualityLabel, !retriedQuality {
            retriedQuality = true
            applyQuality(label)
            return true
        }
        guard canRenewQuality, let onQualityRefresh else { return false }
        canRenewQuality = false
        qualityTask = Task { [weak self, label = snapshot.selectedQualityLabel] in
            guard !Task.isCancelled else { return }
            let renewed = await onQualityRefresh(label)
            guard !Task.isCancelled, let self else { return }
            qualityTask = nil
            if !renewed { finishFailedSelection() }
        }
        return true
    }

    private func finishFailedSelection() {
        // A playlist read failure doesn't imply that the installed media also failed.
        if awaitingFixedItem {
            awaitingFixedItem = false
            snapshot.phase = .failed("The selected video playlist could not be loaded.")
        } else {
            snapshot.selectedQualityLabel = installedQuality
        }
        if let failed = recoveringItem {
            recoveringItem = nil
            snapshot.phase = .failed(failed.error?.localizedDescription ?? "Playback interrupted")
        }
        emitSnapshot()
    }

    private func recoverQualityFailure(of item: AVPlayerItem) -> Bool {
        guard fixedAsset != nil || canRenewQuality || qualityTask != nil else { return false }
        // The status observer and end-of-playback notification can signal the same failure.
        if recoveringItem === item { return true }
        recoveringItem = item
        if qualityTask != nil || recoverQuality() { return true }
        recoveringItem = nil
        return false
    }

    private func replaceQualityItem(asset: AVURLAsset, handle: YouTubeTVPlayableAsset?) {
        guard player.currentItem != nil || awaitingFixedItem, !mediaServicesWereReset else { return }
        let wasPlaying: Bool
        switch snapshot.phase {
        case .playing, .buffering, .loading: wasPlaying = true
        case .paused: wasPlaying = false
        default: return
        }
        let item = AVPlayerItem(asset: asset)
        #if os(macOS)
        routeSound(of: item)
        #endif
        let time = player.currentItem?.currentTime().seconds ?? snapshot.positionSeconds
        let position = pendingSeekSeconds ?? (isSeekInFlight ? snapshot.positionSeconds : nil)
            ?? heldPositionSeconds ?? (time.isFinite ? time : snapshot.positionSeconds)
        if isSeekInFlight || pendingSeekSeconds != nil {
            seekGeneration += 1
            isSeekInFlight = false
            pendingSeekSeconds = position
        } else if !awaitingFixedItem {
            item.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                      toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
            heldPositionSeconds = position
        }
        snapshot.positionSeconds = position
        snapshot.bufferedSeconds = position
        snapshot.playingQualityLabel = nil
        snapshot.videoWidth = 0
        snapshot.videoHeight = 0
        tearDownItemObservers()
        resetMediaGroups()
        refreshEmbeddedCaption()
        if let language = preferredAudio?.extendedLanguageTag {
            PreparedAVPlayer.configureAudio(player, preferred: language, fallback: audioFallbackLanguages)
        }
        observeItem(item)
        player.pause()
        if let target = pendingSeekSeconds {
            startAt(target, item: item)
        }
        player.replaceCurrentItem(with: item)
        awaitingFixedItem = false
        fixedAsset = handle
        recoveringItem = nil
        installedQuality = snapshot.selectedQualityLabel
        if wasPlaying {
            if recheckQualityPause?() == true { snapshot.phase = .paused }
            else { player.rate = desiredRate }
        }
        emitSnapshot()
    }

    private struct QualityMenu {
        let variants: [PlaybackVariant]
        let urls: [String: Set<URL>]
        let options: [PlaybackQualityOption]

        init(asset: AVURLAsset) async throws {
            let inventory = try await asset.load(.variants)
            let unnamedCodecAllowed = asset.url.scheme == "yttv-hls" || VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
            var urls: [String: Set<URL>] = [:]
            variants = inventory.compactMap { variant in
                guard let video = variant.videoAttributes else { return nil }
                let rendition = PlaybackVariant(
                    width: Int(video.presentationSize.width.rounded()),
                    height: Int(video.presentationSize.height.rounded()),
                    frameRate: video.nominalFrameRate,
                    peakBitRate: variant.peakBitRate ?? 0,
                    namesCodec: !video.codecTypes.isEmpty
                )
                if let label = rendition.qualityLabel, rendition.namesCodec || unnamedCodecAllowed {
                    urls[label, default: []].insert(variant.url)
                }
                return rendition
            }
            self.urls = urls
            options = PlaybackQualityOption.options(from: variants, hardwareDecodesVP9: unnamedCodecAllowed)
        }

        func select(_ requested: String?, in asset: AVURLAsset, userAgent: String?, replacingUnavailable: Bool) async throws
            -> (label: String?, handle: YouTubeTVPlayableAsset?) {
            guard let requested else { return (nil, nil) }
            // Only a successfully inspected new master can prove a choice disappeared.
            // If there is no ladder at all, let AVPlayer play the sole media playlist.
            let label = replacingUnavailable ? PlaybackQualityOption.retainedLabel(requested, in: options.map(\.label)) : requested
            guard let label else { return (nil, nil) }
            guard let urls = urls[label] else { throw YouTubeTVError.streamsUnavailable }
            return (label, try await YouTubeTVPlayableAsset.selectingHLSVariants(urls, in: asset, userAgent: userAgent))
        }
    }

    /// Build the selected master before retiring the previous delivery. This also prevents a
    /// renewed session from briefly playing Auto and fetching an unrequested video rendition.
    func installRenewedQuality(_ stream: ResolvedStream, label: String?, stillCurrent: () -> Bool) async -> Bool {
        guard let asset = stream.playbackAsset, let menu = try? await QualityMenu(asset: asset),
              !Task.isCancelled, stillCurrent() else { return false }
        let agent = stream.primaryFormat.headers.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
        guard let selection = try? await menu.select(label, in: asset, userAgent: agent, replacingUnavailable: needsQualityReplacement)
        else { return false }
        guard !Task.isCancelled, stillCurrent(), playingIntent != nil, label == snapshot.selectedQualityLabel else { return false }
        qualitySource = asset
        qualityMenu = menu
        playbackUserAgent = agent
        audioFallbackLanguages = stream.audioFallbackLanguages
        snapshot.qualityOptions = menu.options
        snapshot.selectedQualityLabel = selection.label
        replaceQualityItem(asset: selection.handle?.makeAVAsset() ?? asset, handle: selection.handle)
        return true
    }

    /// Reads the original master once. A replacement's single quality never replaces the menu.
    private func discoverQualities(for item: AVPlayerItem) {
        guard let asset = qualitySource, item.asset === asset, qualityMenu == nil else {
            refreshPlayingQuality()
            return
        }
        Task {
            guard let menu = try? await QualityMenu(asset: asset), player.currentItem === item else { return }
            qualityMenu = menu
            snapshot.qualityOptions = menu.options
            refreshPlayingQuality()
            emitSnapshot()
        }
    }

    /// Use the picture size first. Bitrate only distinguishes encodings of the same size.
    private func refreshPlayingQuality() {
        guard let item = player.currentItem, let reportedVariants = qualityMenu?.variants, !reportedVariants.isEmpty else { return }
        let size = item.presentationSize
        guard size.width > 0, size.height > 0 else { return }
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        if snapshot.videoWidth != width || snapshot.videoHeight != height {
            snapshot.videoWidth = width
            snapshot.videoHeight = height
            Task { await DiagnosticsTrace.shared.recordNativeDisplay(width: width, height: height) }
        }
        let bitRate = item.accessLog()?.events.last?.indicatedBitrate ?? 0
        let sameSize = reportedVariants.filter {
            $0.width == width && $0.height == height && (installedQuality == nil || $0.qualityLabel == installedQuality)
        }
        let playing = sameSize.min { abs($0.peakBitRate - bitRate) < abs($1.peakBitRate - bitRate) }
        snapshot.playingQualityLabel = (playing ?? PlaybackVariant(
            width: width, height: height, frameRate: nil, peakBitRate: bitRate
        )).qualityLabel
    }

    // MARK: - Observers

    private func installObservers() {
        installTimeObserver()
        hostView.onAttach = { [weak self] in
            guard let self, let item = player.currentItem, item.status == .readyToPlay else { return }
            applyDisplayCriteriaIfAvailable(for: item)
            scheduleFirstFrame()
        }
        observeDisplay()
    }

    private func observeDisplay() {
        readyDisplayObservation = hostView.playerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor in
                self?.scheduleFirstFrame()
                self?.clearTransitionFrameIfReady()
            }
        }
    }

    private func installTimeObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak player] time in
            Task { @MainActor in
                guard let self, player === self.player else { return }
                self.handlePeriodicTick(time: time)
            }
        }
    }

    private func replacePlayer(with replacement: AVPlayer) {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player.replaceCurrentItem(with: nil)
        player = replacement
        // During a rapid Next the old layer can become unready again after the
        // replacement starts. Keep the mounted view, give each player its own layer.
        hostView.resetPlayerLayer()
        observeDisplay()
        player.automaticallyWaitsToMinimizeStalling = true
        hostView.playerLayer.player = player
        installTimeObserver()
    }

    private func observeItem(_ item: AVPlayerItem) {
        selectionObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item else { return }
                self.refreshAudioSelection()
            }
        }
        let output = AVPlayerItemLegibleOutput()
        output.suppressesPlayerRendering = true
        output.setDelegate(self, queue: .main)
        item.add(output)
        legibleOutput = (item, output)
        // A prepared item can already be ready before the engine starts observing it.
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, change in
            guard change.newValue != .unknown else { return }
            Task { @MainActor in
                guard let self, self.player.currentItem === observed else { return }
                switch observed.status {
                case .readyToPlay:
                    guard self.playingIntent != nil else { return }
                    let dur = observed.duration.seconds
                    if dur.isFinite, dur > 0 {
                        self.snapshot.durationSeconds = dur
                    }
                    self.scheduleFirstFrame()
                    self.applyDisplayCriteriaIfAvailable(for: observed)
                    self.discoverEmbeddedCaptions(for: observed)
                    self.discoverQualities(for: observed)
                    if self.playingIntent == true { self.snapshot.phase = .playing }
                    if let target = self.pendingSeekSeconds {
                        self.pendingSeekSeconds = nil
                        self.emitSnapshot()
                        self.performPlayerSeek(to: target, notifySeekCallback: true)
                    } else {
                        self.emitSnapshot()
                        self.updateNowPlayingInfo()
                    }
                case .failed:
                    if self.recoverQualityFailure(of: observed) { return }
                    let msg = observed.error?.localizedDescription ?? "Playback failed"
                    self.snapshot.phase = .failed(msg)
                    self.emitSnapshot()
                default:
                    break
                }
            }
        }

        bufferObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === observed, self.playingIntent == true else { return }
                if observed.isPlaybackBufferEmpty && self.player.rate > 0 {
                    self.snapshot.phase = .buffering
                    self.emitSnapshot()
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item, self.playingIntent != nil else { return }
                self.headphones.cancelResume()
                let reason: PlaybackEndReason
                if let seekAt = self.lastManualSeekAt, Date().timeIntervalSince(seekAt) < 1.5 {
                    reason = .seekedPastEnd
                } else {
                    reason = .verifiedAudioVideoEnd
                }
                self.snapshot.phase = .ended(reason)
                self.emitSnapshot()
            }
        }

        // The access log starts an entry at each variant switch; the picture's size changes once it shows.
        accessLogObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newAccessLogEntryNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item else { return }
                self.refreshPlayingQuality()
                self.emitSnapshot()
            }
        }
        presentationSizeObservation = item.observe(\.presentationSize, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === observed else { return }
                self.refreshPlayingQuality()
                self.emitSnapshot()
            }
        }

        failObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item, !self.mediaServicesWereReset else { return }
                if self.recoverQualityFailure(of: item) { return }
                self.snapshot.phase = .ended(.networkInterruption)
                self.emitSnapshot()
            }
        }
    }

    private func tearDownItemObservers() {
        firstFrameDisplay.cancel()
        displayMatchTask?.cancel()
        displayMatchTask = nil
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        selectionObserver = nil
        if let legibleOutput {
            legibleOutput.output.setDelegate(nil, queue: nil)
            legibleOutput.item.remove(legibleOutput.output)
        }
        legibleOutput = nil
        statusObservation?.invalidate()
        statusObservation = nil
        bufferObservation?.invalidate()
        bufferObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        failObserver = nil
        if let accessLogObserver { NotificationCenter.default.removeObserver(accessLogObserver) }
        accessLogObserver = nil
        presentationSizeObservation?.invalidate()
        presentationSizeObservation = nil
    }

    private func handlePeriodicTick(time: CMTime) {
        if isSeekInFlight || pendingSeekSeconds != nil {
            return
        }
        let secs = time.seconds
        guard secs.isFinite, secs >= 0 else { return }
        // A new item reports its target, then the keyframe before it, then plays on from the target.
        if let held = heldPositionSeconds, secs > held + 0.01 {
            heldPositionSeconds = nil
        }
        if heldPositionSeconds == nil {
            snapshot.positionSeconds = secs
        }
        if let item = player.currentItem {
            let dur = item.duration.seconds
            if dur.isFinite, dur > 0 {
                snapshot.durationSeconds = dur
            }
            if let lastRange = item.loadedTimeRanges.last?.timeRangeValue {
                let end = (lastRange.start + lastRange.duration).seconds
                if end.isFinite {
                    snapshot.bufferedSeconds = end
                }
            }
            if player.rate > 0 && item.status == .readyToPlay {
                if case .buffering = snapshot.phase, item.isPlaybackLikelyToKeepUp {
                    snapshot.phase = .playing
                } else if case .loading = snapshot.phase {
                    snapshot.phase = .playing
                }
            }
        }
        refreshCaptionText()
        emitSnapshot()
        if !didReportFirstFrame, isSoundOnly { scheduleFirstFrame() }
    }

    /// Then no picture will ever be ready.
    private var isSoundOnly: Bool {
        let tracks = player.currentItem?.tracks ?? []
        return !tracks.isEmpty && !tracks.contains { $0.assetTrack?.mediaType != .audio }
    }

    /// Item readiness can precede the first picture, the resume seek and the player cover.
    private var canShowFirstFrame: Bool {
        !didReportFirstFrame && loadStartedAt != nil && playingIntent != nil
            && pendingSeekSeconds == nil && !isSeekInFlight && player.currentItem?.status == .readyToPlay
            && hostView.window != nil && (hostView.playerLayer.isReadyForDisplay || isSoundOnly)
    }

    private func scheduleFirstFrame() {
        guard !didReportFirstFrame, let started = loadStartedAt else { return }
        let elapsed = max(0, Int((CACurrentMediaTime() - started) * 1000))
        if startupTiming?.itemReadyMs == nil, player.currentItem?.status == .readyToPlay {
            startupTiming?.itemReadyMs = elapsed
        }
        guard canShowFirstFrame else { return }
        if startupTiming?.displayReadyMs == nil { startupTiming?.displayReadyMs = elapsed }
        firstFrameDisplay.schedule(in: hostView) { [weak self] in self?.firstRefresh() }
    }

    private func firstRefresh() {
        guard canShowFirstFrame, let started = loadStartedAt else { return }
        didReportFirstFrame = true
        let ms = max(1, Int((CACurrentMediaTime() - started) * 1000))
        // The startup buffer also covers Play taking over a pending preroll.
        // Restore normal adaptive buffering once the picture is visible.
        player.currentItem?.preferredForwardBufferDuration = 0
        snapshot.firstFrameMs = ms
        emitSnapshot()
        onFirstFrame?(ms)
    }

    // MARK: - Audio Focus, Now Playing & Match Content

    /// Sets the audio session's category ahead of the first video, off the main thread. The first
    /// time, setting it blocked the main thread for about 45 ms in the frame where that video
    /// loaded (simulator figure). Setting a category does not take audio from other apps; only
    /// activating the session, when a video loads, does.
    nonisolated public static func prepareAudioSession() {
        Task.detached(priority: .utility) {
            // Clear of the frames that lay out Home's topics as they land.
            try? await Task.sleep(for: .seconds(2))
            let start = Date()
            setPlaybackCategory()
            ProfileTrace.event("audioPrepared", ["ms": Int(Date().timeIntervalSince(start) * 1000)])
        }
    }

    nonisolated private static func setPlaybackCategory() {
        PlaybackPlatform.setPlaybackCategory()
    }

    private func activateExclusiveAudioSession() {
        PlaybackPlatform.activateExclusiveAudio()
    }

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentTitle,
            MPMediaItemPropertyArtist: currentChannel,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.positionSeconds,
            MPNowPlayingInfoPropertyPlaybackRate: player.rate,
        ]
        if snapshot.durationSeconds > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = snapshot.durationSeconds
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func applyDisplayCriteriaIfAvailable(for item: AVPlayerItem) {
        displayMatchTask?.cancel()
        displayMatchTask = PlaybackPlatform.matchDisplay(to: item, in: hostView)
    }

    private func clearDisplayCriteria() {
        PlaybackPlatform.clearDisplayMatch(in: hostView)
    }

    private func emitSnapshot() {
        onSnapshotChange?(snapshot)
    }
}

extension AVPlayerPlaybackEngine: AVPlayerItemLegibleOutputPushDelegate {
    // Both are called on the main queue (see `observeItem`).
    public nonisolated func legibleOutput(
        _ output: AVPlayerItemLegibleOutput,
        didOutputAttributedStrings strings: [NSAttributedString],
        nativeSampleBuffers nativeSamples: [Any],
        forItemTime itemTime: CMTime
    ) {
        let runs = PlaybackCaptionRun.runs(of: strings)
        MainActor.assumeIsolated { showEmbeddedCaption(runs, from: output) }
    }

    /// A seek: what was showing belongs to the place left.
    public nonisolated func outputSequenceWasFlushed(_ output: AVPlayerItemOutput) {
        MainActor.assumeIsolated {
            guard let legible = output as? AVPlayerItemLegibleOutput else { return }
            showEmbeddedCaption([], from: legible)
        }
    }
}

extension PlaybackCaptionRun {
    /// The lines the output gives for one moment, one under the other, each stretch with the
    /// colours, weight, slant, underline, size and typeface the system resolved for it.
    static func runs(of lines: [NSAttributedString]) -> [PlaybackCaptionRun] {
        var runs: [PlaybackCaptionRun] = []
        for line in lines {
            let whole = line.string as NSString
            let kept = whole.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !kept.isEmpty else { continue }
            if !runs.isEmpty { runs[runs.count - 1].text += "\n" }
            let range = whole.range(of: kept)
            line.enumerateAttributes(in: range) { attributes, part, _ in
                func value(_ key: CFString) -> Any? { attributes[NSAttributedString.Key(key as String)] }
                func color(_ key: CFString) -> Color? {
                    guard let argb = (value(key) as? [NSNumber])?.map(\.doubleValue), argb.count == 4 else { return nil }
                    return Color(red: argb[1], green: argb[2], blue: argb[3], alpha: argb[0])
                }
                func flag(_ key: CFString) -> Bool { (value(key) as? NSNumber)?.boolValue ?? false }
                var run = PlaybackCaptionRun(text: whole.substring(with: part))
                run.foreground = color(kCMTextMarkupAttribute_ForegroundColorARGB)
                // Behind the whole subtitle, and behind this stretch's letters. A style without
                // a background gives both as clear, which is kept.
                run.background = color(kCMTextMarkupAttribute_BackgroundColorARGB)
                run.characterBackground = color(kCMTextMarkupAttribute_CharacterBackgroundColorARGB)
                run.isBold = flag(kCMTextMarkupAttribute_BoldStyle)
                run.isItalic = flag(kCMTextMarkupAttribute_ItalicStyle)
                run.isUnderlined = flag(kCMTextMarkupAttribute_UnderlineStyle)
                if let percent = (value(kCMTextMarkupAttribute_RelativeFontSize) as? NSNumber)?.doubleValue, percent > 0 {
                    run.relativeSize = percent / 100
                }
                if let percent = (value(kCMTextMarkupAttribute_BaseFontSizePercentageRelativeToVideoHeight) as? NSNumber)?.doubleValue, percent > 0 {
                    #if os(macOS)
                    // macOS sizes subtitles for a desk: 3.06% of the picture against tvOS's 4.31%.
                    run.baseSizeFraction = percent / 100 * 155 / 110
                    #else
                    run.baseSizeFraction = percent / 100
                    #endif
                }
                run.fontFamily = value(kCMTextMarkupAttribute_FontFamilyName) as? String
                if let generic = value(kCMTextMarkupAttribute_GenericFontFamilyName) as? String {
                    switch generic as CFString {
                    case kCMTextMarkupGenericFontName_Serif, kCMTextMarkupGenericFontName_ProportionalSerif:
                        run.genericFamily = .serif
                    case kCMTextMarkupGenericFontName_SansSerif, kCMTextMarkupGenericFontName_ProportionalSansSerif:
                        run.genericFamily = .sansSerif
                    case kCMTextMarkupGenericFontName_Monospace: run.genericFamily = .monospace
                    case kCMTextMarkupGenericFontName_MonospaceSerif: run.genericFamily = .monospaceSerif
                    case kCMTextMarkupGenericFontName_MonospaceSansSerif: run.genericFamily = .monospaceSansSerif
                    case kCMTextMarkupGenericFontName_Casual: run.genericFamily = .casual
                    case kCMTextMarkupGenericFontName_Cursive: run.genericFamily = .cursive
                    case kCMTextMarkupGenericFontName_Fantasy: run.genericFamily = .fantasy
                    case kCMTextMarkupGenericFontName_SmallCapital: run.genericFamily = .smallCapital
                    default: break
                    }
                }
                if let edge = value(kCMTextMarkupAttribute_CharacterEdgeStyle) as? String {
                    switch edge as CFString {
                    case kCMTextMarkupCharacterEdgeStyle_Uniform: run.edge = .outline
                    case kCMTextMarkupCharacterEdgeStyle_DropShadow: run.edge = .dropShadow
                    case kCMTextMarkupCharacterEdgeStyle_Raised: run.edge = .raised
                    case kCMTextMarkupCharacterEdgeStyle_Depressed: run.edge = .depressed
                    default: run.edge = .none
                    }
                }
                runs.append(run)
            }
        }
        return runs
    }
}

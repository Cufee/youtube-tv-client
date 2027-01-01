import Foundation
import AVFoundation
import YouTubeTVKit

// MARK: - Core YouTube Domain Models

public struct YouTubeVideo: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let title: String
    public var channelID: String
    public let channelTitle: String
    /// The channel's avatar, where the list the video came from shows one next to it.
    public var channelAvatarURL: String?
    public let descriptionText: String
    public let thumbnailURL: String?
    public let bannerURL: String?
    public internal(set) var durationSeconds: Double
    public let publishedYear: Int?
    public internal(set) var publishedLabel: String
    public internal(set) var viewCountLabel: String
    public let chapters: [VideoChapter]
    public let accentHex: String?
    /// True while the video is an ongoing live stream (shows a LIVE badge instead of a duration).
    public let isLive: Bool
    var isUpcoming = false
    /// True when the item is a YouTube Short (reel/shorts lockup, `/shorts/` URL, or `#shorts` short-form item).
    public let isShort: Bool
    /// Preserve unknown or newer core classifications separately from the two display filters.
    var contentKind: String?
    var contentKindSource: String?
    /// Listing metadata only. Viewer access is checked in memory for the current account.
    var access: YouTubeTVCardAccess?

    public init(
        id: String,
        title: String,
        channelID: String = "",
        channelTitle: String,
        channelAvatarURL: String? = nil,
        descriptionText: String = "",
        thumbnailURL: String? = nil,
        bannerURL: String? = nil,
        durationSeconds: Double = 0,
        publishedYear: Int? = nil,
        publishedLabel: String = "",
        viewCountLabel: String = "",
        chapters: [VideoChapter] = [],
        accentHex: String? = nil,
        isLive: Bool = false,
        isShort: Bool = false
    ) {
        self.id = id
        self.title = title
        self.channelID = channelID
        self.channelTitle = channelTitle
        self.channelAvatarURL = channelAvatarURL
        self.descriptionText = descriptionText
        self.thumbnailURL = thumbnailURL
        self.bannerURL = bannerURL
        self.durationSeconds = durationSeconds
        self.publishedYear = publishedYear
        self.publishedLabel = publishedLabel
        self.viewCountLabel = viewCountLabel
        self.chapters = chapters
        self.accentHex = accentHex
        self.isLive = isLive
        self.isShort = isShort
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, channelID, channelTitle, channelAvatarURL, descriptionText, thumbnailURL, bannerURL
        case durationSeconds, publishedYear, publishedLabel, viewCountLabel, chapters, accentHex, isLive, isUpcoming, isShort
        case contentKind, contentKindSource
    }

    /// Older saved cards may omit the broadcast flags, Shorts flag, or channel avatar.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        channelID = try c.decode(String.self, forKey: .channelID)
        channelTitle = try c.decode(String.self, forKey: .channelTitle)
        channelAvatarURL = try c.decodeIfPresent(String.self, forKey: .channelAvatarURL)
        descriptionText = try c.decode(String.self, forKey: .descriptionText)
        thumbnailURL = try c.decodeIfPresent(String.self, forKey: .thumbnailURL)
        bannerURL = try c.decodeIfPresent(String.self, forKey: .bannerURL)
        durationSeconds = try c.decode(Double.self, forKey: .durationSeconds)
        publishedYear = try c.decodeIfPresent(Int.self, forKey: .publishedYear)
        publishedLabel = try c.decode(String.self, forKey: .publishedLabel)
        viewCountLabel = try c.decode(String.self, forKey: .viewCountLabel)
        chapters = try c.decode([VideoChapter].self, forKey: .chapters)
        accentHex = try c.decodeIfPresent(String.self, forKey: .accentHex)
        isLive = try c.decodeIfPresent(Bool.self, forKey: .isLive) ?? false
        isUpcoming = try c.decodeIfPresent(Bool.self, forKey: .isUpcoming) ?? false
        isShort = try c.decodeIfPresent(Bool.self, forKey: .isShort) ?? false
        contentKind = try c.decodeIfPresent(String.self, forKey: .contentKind)
        contentKindSource = try c.decodeIfPresent(String.self, forKey: .contentKindSource)
    }

    /// True if flagged as a Short by the parser or explicitly tagged `#shorts` / `#short`.
    public var matchesShortFilter: Bool {
        if isShort { return true }
        return Self.containsShortHashtag(title) || Self.containsShortHashtag(descriptionText)
    }

    public static func containsShortHashtag(_ text: String) -> Bool {
        guard text.contains("#") else { return false }
        let lower = text.lowercased()
        for token in lower.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            let trimmed = token.trimmingCharacters(in: .punctuationCharacters.subtracting(CharacterSet(charactersIn: "#")))
            if trimmed == "#shorts" || trimmed == "#short" {
                return true
            }
        }
        return false
    }

    public var durationLabel: String {
        Self.formatDuration(durationSeconds)
    }

    /// Plain unformatted year string (never locale-comma formatted like "2,026").
    public var yearLabel: String? {
        publishedYear.map { String($0) }
    }

    public static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

extension Array where Element == YouTubeVideo {
    /// A later listing can carry the only access badge. Keep the first card's order and progress.
    func sharingAccess() -> Self {
        var gates: [String: YouTubeTVCardAccess] = [:]
        for video in self where gates[video.id] != .offer {
            if let access = video.access { gates[video.id] = access }
        }
        guard !gates.isEmpty else { return self }
        return map { video in
            guard let gate = gates[video.id] else { return video }
            var copy = video
            copy.access = gate
            return copy
        }
    }

    mutating func appendUniqueVideos(_ page: Self) -> Self {
        let oldCount = count
        var seen = Set(map(\.id))
        self = (self + page).sharingAccess().enumerated().compactMap { index, video in
            index < oldCount || seen.insert(video.id).inserted ? video : nil
        }
        return Array(dropFirst(oldCount))
    }
}

public struct VideoChapter: Identifiable, Hashable, Codable, Sendable {
    public var id: String { "\(Int(startSeconds))-\(title)" }
    public let title: String
    public let startSeconds: Double
    public let endSeconds: Double
    /// YouTube's own frame for the chapter, sharper than a storyboard cell.
    public var thumbnailURL: URL? = nil
    var thumbnailFrame: VideoStoryboard.Frame?

    public init(title: String, startSeconds: Double, endSeconds: Double, thumbnailURL: URL? = nil) {
        self.title = title
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.thumbnailURL = thumbnailURL
    }
}

extension YouTubeVideo {
    /// The uploading channel, when the video identifies one.
    public var channel: YouTubeChannel? {
        channelID.isEmpty ? nil : YouTubeChannel(id: channelID, title: channelTitle, avatarURL: channelAvatarURL)
    }
}

public struct YouTubeChannel: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let title: String
    public let handle: String?
    public let subscriberLabel: String
    public let avatarURL: String?
    public let uploadsPlaylistID: String?
    public let likesPlaylistID: String?

    public init(
        id: String,
        title: String,
        handle: String? = nil,
        subscriberLabel: String = "",
        avatarURL: String? = nil,
        uploadsPlaylistID: String? = nil,
        likesPlaylistID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.handle = handle
        self.subscriberLabel = subscriberLabel
        self.avatarURL = avatarURL
        self.uploadsPlaylistID = uploadsPlaylistID
        self.likesPlaylistID = likesPlaylistID
    }

    /// The avatar at `pixels` square. YouTube's pages offer an avatar only small (88 px in a
    /// list, at most 160 in a channel's header), but the size is part of its address
    /// (`…=s88-c-k-c0x00ffffff-no-rj`) and YouTube's image hosts serve whichever size is asked
    /// for. Any other address is returned as it is.
    public func avatarURL(pixels: Int) -> String? {
        avatarURL.map { Self.avatarURL($0, pixels: pixels) }
    }

    static func avatarURL(_ address: String, pixels: Int) -> String {
        guard var components = URLComponents(string: address),
              let host = components.host?.lowercased(),
              host.hasSuffix("googleusercontent.com") || host.hasSuffix("ggpht.com"),
              // The options follow the last "=" of the path; the size leads them.
              let size = components.percentEncodedPath.range(of: "=s[0-9]+(?=-[^/=]*$|$)", options: .regularExpression)
        else { return address }
        components.percentEncodedPath.replaceSubrange(size, with: "=s\(pixels)")
        return components.string ?? address
    }
}

public enum YouTubeBrowseCategory: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case news
    case music
    case gaming
    case learning
    case sports
    case live

    public var id: String { rawValue }

    public var chipTitle: String {
        switch self {
        case .news: return "News"
        case .music: return "Music"
        case .gaming: return "Gaming"
        case .learning: return "Learning"
        case .sports: return "Sports"
        case .live: return "Live"
        }
    }

    public var shelfTitle: String {
        switch self {
        case .news: return "Top Stories & News"
        case .music: return "Trending Music"
        case .gaming: return "Gaming"
        case .learning: return "Science & Learning"
        case .sports: return "Sports"
        case .live: return "Live Now"
        }
    }

    /// Public YouTube topic/hub channel browse IDs accessible without sign-in or API keys.
    public var browseID: String {
        switch self {
        case .news: return "UCYfdidRxbB8Qhf0Nx7ioOYw"
        case .music: return "UC-9-kyTW8ZkZNDHQJ6FgpwQ"
        case .gaming: return "UCOpNcN46UbXVtpKMrmU4Abg"
        case .learning: return "UCtFRv9O2AHqOZjjynzrv-xg"
        case .sports: return "UCEgdi0XIXXZ-qJOFPf4JSKw"
        case .live: return "UC4R8DWoMoI7CAwX8_LjQHig"
        }
    }
}

/// One page of a paginated browse/search feed; `continuationToken` is nil on the last page.
public struct PublicBrowsePage: Equatable, Sendable {
    public let videos: [YouTubeVideo]
    public let channels: [YouTubeChannel]
    public let continuationToken: String?

    public init(videos: [YouTubeVideo], channels: [YouTubeChannel] = [], continuationToken: String? = nil) {
        self.videos = videos
        self.channels = channels
        self.continuationToken = continuationToken
    }
}

struct VideoContext {
    let video: YouTubeVideo
    let owner: YouTubeChannel?
    let rating: YouTubeTVRating?
    /// A failed listing is retryable even if the video itself loaded.
    let relatedVideos: [YouTubeVideo]?
}

struct ChannelPage {
    let channel: YouTubeChannel
    let bannerURL: String?
    let descriptionText: String
    let videos: [YouTubeVideo]?
    let continuation: String?
}

public struct YouTubePlaylist: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let title: String
    public let itemCount: Int
    public let thumbnailURL: String?
    public let channelTitle: String

    public init(
        id: String,
        title: String,
        itemCount: Int = 0,
        thumbnailURL: String? = nil,
        channelTitle: String = ""
    ) {
        self.id = id
        self.title = title
        self.itemCount = itemCount
        self.thumbnailURL = thumbnailURL
        self.channelTitle = channelTitle
    }
}

// MARK: - Shelf State (Pending / Loaded / Empty / Failed are strictly distinct)

public enum ShelfKey: String, CaseIterable, Hashable, Codable, Sendable {
    case continueWatching
    case subscriptionsLatest
    case likedVideos
    case playlists
    case customPlaylist
}

public enum ShelfLoadState<Item: Sendable & Equatable>: Equatable, Sendable {
    case pending
    case loaded([Item])
    case empty(reason: String)
    case failed(message: String, retryCount: Int)

    public var items: [Item] {
        if case .loaded(let items) = self { return items }
        return []
    }

    public var isPending: Bool {
        if case .pending = self { return true }
        return false
    }

    /// Loaded or known to be empty: nothing left to fetch.
    public var hasResult: Bool {
        switch self {
        case .loaded, .empty: return true
        case .pending, .failed: return false
        }
    }
}

/// Unique card identity combining shelf and video ID so the same video in two shelves
/// never collides inside LazyHStack/ForEach or breaks focus memory.
public struct ShelfVideoEntry: Identifiable, Hashable, Sendable {
    public let shelfID: String
    public let video: YouTubeVideo

    public var id: String { "\(shelfID)::\(video.id)" }

    public init(shelfID: String, video: YouTubeVideo) {
        self.shelfID = shelfID
        self.video = video
    }
}

// MARK: - Configurable Home Destination

public enum HomeDestination: Hashable, Codable, Sendable {
    case defaultHome
    case library
    case playlist(id: String, title: String)

    public var displayTitle: String {
        switch self {
        case .defaultHome: return "Home"
        case .library: return "Library"
        case .playlist(_, let title): return title
        }
    }

    public var subtitle: String {
        switch self {
        case .defaultHome: return "Featured feed, categories, Continue Watching, and personal shelves"
        case .library: return "Continue Watching, playlists, and Liked Videos"
        case .playlist(let id, _): return "Playlist (\(id))"
        }
    }
}

// MARK: - Playback Format & Stream Resolution Models

public struct PlaybackFormat: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let url: URL
    public let mimeType: String
    public let height: Int?
    public let fps: Double?
    public let videoCodec: String?
    public let audioCodec: String?
    public let isHLS: Bool
    public let headers: [String: String]
    /// The picture's width and the stream's bit rate, when the library reports them.
    public var width: Int?
    public var bitrate: Int?

    public init(
        id: String,
        url: URL,
        mimeType: String,
        width: Int? = nil,
        height: Int? = nil,
        fps: Double? = nil,
        bitrate: Int? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        isHLS: Bool = false,
        headers: [String: String] = [:]
    ) {
        self.id = id
        self.url = url
        self.mimeType = mimeType
        self.width = width
        self.bitrate = bitrate
        self.height = height
        self.fps = fps
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.isHLS = isHLS
        self.headers = headers
    }

    public var qualityLabel: String {
        if let height {
            if let fps, fps >= 48 {
                return "\(height)p\(Int(fps.rounded()))"
            }
            return "\(height)p"
        }
        return isHLS ? "Auto HLS" : "Stream"
    }

    /// YouTube uses short VP9 profile names as well as full codec strings with
    /// transfer characteristics (16 = PQ, 18 = HLG).
    public var isHDR: Bool {
        let codec = videoCodec?.lowercased() ?? ""
        let fields = codec.split(separator: ".")
        if codec.hasPrefix("dvh") { return true }
        if codec.hasPrefix("av01."), fields.count > 7 { return ["16", "18"].contains(fields[7]) }
        if codec.hasPrefix("vp09."), fields.count > 6 { return ["16", "18"].contains(fields[6]) }
        return codec.hasPrefix("vp09.02") || codec.hasPrefix("vp9.2")
    }

    var isVP9: Bool {
        let codec = videoCodec?.lowercased() ?? ""
        return codec.hasPrefix("vp9") || codec.hasPrefix("vp09")
    }

    /// The picture of a playlist, without its sound.
    static let playlistPicture = "codec-hls-"
    var isPlaylistPicture: Bool { id.hasPrefix(Self.playlistPicture) }

    var needsAlternateBackend: Bool { isVP9 || isPlaylistPicture }

    var isSDRFile: Bool {
        let codec = videoCodec?.lowercased() ?? ""
        return !isHLS && !isHDR && (isVP9 || codec.hasPrefix("avc1") || codec.hasPrefix("h264"))
    }

    /// Keep the row's identity when switching between SDR and HDR at the same resolution.
    var qualityID: String? {
        guard let height, height > 0 else { return nil }
        let variant = PlaybackVariant(width: width ?? height * 16 / 9, height: height, frameRate: fps, peakBitRate: 0)
        return variant.qualityLabel
    }

    public var menuLabel: String? {
        qualityID.map { isHDR ? "\($0) HDR" : $0 }
    }

    /// The Quality menu for a video played one file at a time: one entry per picture YouTube
    /// names, best first, each the highest bit rate of the files the backend in use can play.
    /// With an HDR file, its SDR twin is left out, as YouTube does on an HDR display.
    public static func menuChoices(_ formats: [PlaybackFormat], alternateBackend: Bool, hdrCapable: Bool) -> [PlaybackFormat] {
        let playable = formats.filter { format in
            guard !format.isHLS, format.menuLabel != nil else { return false }
            let codec = format.videoCodec?.lowercased() ?? ""
            if codec.hasPrefix("av01"), !format.isPlaylistPicture { return false }
            if !hdrCapable && !format.isSDRFile { return false }
            // The alternate backend plays a picture beside a separate sound; the native
            // one plays files with both.
            return alternateBackend == format.needsAlternateBackend
        }
        var best: [String: PlaybackFormat] = [:]
        for format in playable {
            let key = format.qualityID!
            if let held = best[key] {
                let better = (format.isHDR ? 1 : 0, format.bitrate ?? 0) > (held.isHDR ? 1 : 0, held.bitrate ?? 0)
                if better { best[key] = format }
            } else {
                best[key] = format
            }
        }
        return best.values.sorted {
            (($0.height ?? 0), ($0.fps ?? 0), ($0.bitrate ?? 0)) > (($1.height ?? 0), ($1.fps ?? 0), ($1.bitrate ?? 0))
        }
    }
}

public struct CaptionTrack: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let languageCode: String
    public let label: String
    public let url: URL
    /// YouTube's speech recognition wrote it, rather than the uploader.
    public let isAutoGenerated: Bool

    public init(id: String, languageCode: String, label: String, url: URL, isAutoGenerated: Bool = false) {
        self.id = id
        self.languageCode = languageCode
        self.label = label
        self.url = url
        self.isAutoGenerated = isAutoGenerated
    }

    /// `label`, saying "auto-generated" when YouTube's own name for the track doesn't.
    public static func label(_ name: String, isAutoGenerated: Bool) -> String {
        isAutoGenerated && !name.localizedCaseInsensitiveContains("auto") ? "\(name) (auto-generated)" : name
    }
}

public struct ResolvedStream: Equatable, Codable, Sendable {
    public let videoID: String
    public let title: String
    public let durationSeconds: Double
    public private(set) var primaryFormat: PlaybackFormat
    public private(set) var alternateFormats: [PlaybackFormat]
    public let captions: [CaptionTrack]
    public let chapters: [VideoChapter]
    /// Preview frames to show while seeking. Nil when the resolver found none.
    public let storyboard: VideoStoryboard?
    public let resolvedAt: Date
    public let expiresAt: Date
    public let resolverEngine: String
    public let resolveLatencyMs: Int
    /// From the same response as the streams. Do not persist expiring playback metadata.
    var metadata: YouTubeTVVideoMetadata?
    /// A library-provided AVFoundation transport for this stream, excluded from persistence.
    public var playbackAsset: AVURLAsset? = nil
    /// Original, then provider default, when the app's language is unavailable.
    public var audioFallbackLanguages: [String] = []
    public var separateAudio: [MPVSeparateAudio] = []
    var loudness = AudioLoudness()
    /// Where the app can read an audio track by itself.
    func audioSource(_ track: String) -> LoudnessScan.Source? {
        // Core reads for the player and the app in one session. Anything else would ask YouTube twice.
        guard primaryFormat.url.host == "127.0.0.1" else { return nil }
        if primaryFormat.isHLS { return .init(location: .rendition(track, master: primaryFormat.url), headers: primaryFormat.headers) }
        return separateAudio.first { $0.label == track }.map {
            .init(location: primaryFormat.isPlaylistPicture ? .playlist(MPVPlaylist.source($0.url)) : .file($0.url), headers: primaryFormat.headers)
        }
    }
    struct PrimedFiles: Equatable, Sendable {
        let video: URL
        let audio: URL
        let signedIn: Bool
        /// The WebM cue belongs to this exact video and audio selection.
        var videoSegment: Range<TimeInterval>?
    }
    /// A quality change can select a different pair from the one Core primed.
    var primedFiles: PrimedFiles?
    /// The independent video segment for this resolution, excluded from persisted metadata.
    var sabrVideoSegment: Range<TimeInterval>?

    func automaticResumePosition(_ saved: TimeInterval) -> TimeInterval {
        guard saved > 5, saved.isFinite else { return saved }
        let segment: Range<TimeInterval>?
        if primaryFormat.isHLS || primaryFormat.isPlaylistPicture {
            segment = sabrVideoSegment
        } else if needsAlternateBackend, let files = selectedPrimedFiles, files.signedIn {
            segment = files.videoSegment
        } else {
            return saved
        }
        guard let segment, segment.contains(saved) else { return saved }
        // Starting just inside the segment avoids rounding into the preceding
        // fragment. Never go forward or replay more than five seconds.
        let earliest = max(saved - 5, segment.lowerBound, 0.5)
        return min(saved, earliest + 0.05)
    }

    var selectedPrimedFiles: PrimedFiles? {
        guard let primedFiles, primaryFormat.url == primedFiles.video,
              separateAudio.first?.url == primedFiles.audio else { return nil }
        return primedFiles
    }
    /// Retains the library's resource loader for as long as this stream is in use.
    public var playableAsset: YouTubeTVPlayableAsset? = nil

    struct PlaybackOptions {
        let unrestricted: ResolvedStream
        let sdr: ResolvedStream?
        let offersHDR: Bool
        let needsSDRRefresh: Bool

        func stream(allowHDR: Bool) throws -> ResolvedStream {
            if allowHDR { return unrestricted }
            if needsSDRRefresh { throw StreamResolverError.resolverUnavailable("Could not read the media playlist") }
            guard let sdr else {
                throw StreamResolverError.playbackBlocked("Couldn’t find a playable SDR version. Set HDR to On in Settings to try HDR.")
            }
            return sdr
        }
    }

    /// Keep both selections so turning HDR off never removes the way to turn it back on.
    /// - Parameters:
    ///   - raisesVolume: Whether a quiet video goes to mpv, which can raise it past its peaks.
    ///   - levelsVoices: Whether any video goes to mpv, whose voices can be levelled.
    func playbackOptions(raisesVolume: Bool = false, levelsVoices: Bool = false) async -> PlaybackOptions {
        let files = [primaryFormat] + alternateFormats
        let vp9 = PlaybackFormat.menuChoices(files, alternateBackend: true, hdrCapable: true)
        let sdrFiles = files.filter(\.isSDRFile)
        let standard = PlaybackFormat.menuChoices(sdrFiles, alternateBackend: true, hdrCapable: false).first
        let native = PlaybackFormat.menuChoices(sdrFiles, alternateBackend: false, hdrCapable: false).first
        let best = (native?.height ?? 0, native?.fps ?? 0) > (standard?.height ?? 0, standard?.fps ?? 0) ? native : standard
        var sdr = best.map { selecting($0, from: sdrFiles) }
        var needsSDRRefresh = false
        var unrestricted = vp9.first.map { selecting($0, from: files) } ?? self
        var hasHDR = vp9.contains(where: \.isHDR) || (vp9.isEmpty && primaryFormat.isHDR)
        let limit = primaryFormat.height ?? Int.max
        if primaryFormat.isHLS, (standard?.height ?? 0) <= limit {
            func freshAsset() -> AVURLAsset {
                playableAsset?.makeAVAsset() ?? AVURLAsset(
                    url: primaryFormat.url, options: ["AVURLAssetHTTPHeaderFieldsKey": primaryFormat.headers]
                )
            }
            var asset = playbackAsset ?? freshAsset()
            var variants = try? await asset.load(.variants)
            // AVFoundation remembers a failed manifest load on the asset. Give a transient
            // failure a fresh read before deciding which dynamic ranges the stream offers.
            if variants == nil, !Task.isCancelled {
                asset = freshAsset()
                variants = try? await asset.load(.variants)
            }
            var playlist = self
            playlist.playbackAsset = variants == nil ? freshAsset() : asset
            playlist.alternateFormats = []
            let video = (variants ?? []).filter { $0.videoAttributes != nil }
            let standardVideo = video.filter { $0.videoAttributes?.videoRange == .sdr }
            if variants == nil {
                // An unreadable master says nothing about the available dynamic ranges.
                needsSDRRefresh = sdr == nil
            } else if video.isEmpty {
                // A media playlist can have no variant inventory.
                if sdr == nil { sdr = playlist }
            } else if standardVideo.count == video.count {
                sdr = playlist
            } else if !standardVideo.isEmpty,
                      (standardVideo.compactMap { $0.videoAttributes?.presentationSize.height }.max() ?? 0) >= CGFloat(best?.height ?? 0) {
                // Keep every SDR quality while excluding an HDR twin of the same size.
                do {
                    let handle = try await YouTubeTVPlayableAsset.selectingHLSVariants(
                        Set(standardVideo.map(\.url)), in: asset, userAgent: primaryFormat.headers["User-Agent"]
                    )
                    var restricted = playlist
                    restricted.playableAsset = handle
                    restricted.playbackAsset = handle.makeAVAsset()
                    sdr = restricted
                } catch {
                    needsSDRRefresh = sdr == nil
                }
            }
            let playlistHDR = video.contains { variant in
                let range = variant.videoAttributes?.videoRange
                return range == .hlg || range == .pq
            }
            let fileHeight = vp9.first?.height ?? 0
            if fileHeight <= limit, !hasHDR || (playlistHDR && fileHeight < limit) {
                unrestricted = playlist
                hasHDR = playlistHDR
            }
            if raisesVolume || levelsVoices, let separated = await separated(standardVideo, onlyToRaise: !levelsVoices) {
                if sdr?.primaryFormat.isHLS == true { sdr = separated }
                if !hasHDR, unrestricted.primaryFormat.isHLS { unrestricted = separated }
            }
        }
        return PlaybackOptions(unrestricted: unrestricted, sdr: sdr, offersHDR: hasHDR && sdr != nil,
                               needsSDRRefresh: needsSDRRefresh)
    }

    /// The same playlist as a picture and a sound that mpv opens side by side.
    private func separated(_ variants: [AVAssetVariant], onlyToRaise: Bool) async -> Self? {
        func text(_ url: URL) async -> String? {
            (try? await URLSession.shared.data(from: url)).map { String(decoding: $0.0, as: UTF8.self) }
        }
        guard primaryFormat.url.host == "127.0.0.1", durationSeconds > 0, let master = await text(primaryFormat.url) else { return nil }
        let sounds = master.split(separator: "\n").filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=AUDIO") }
        let languages = [PlaybackAudioTrack.appLanguage] + audioFallbackLanguages
        func rank(_ sound: Substring) -> (Int, Int) {
            let language = LoudnessScan.attribute("LANGUAGE", in: sound)
            return (languages.firstIndex { PlaybackAudioTrack.matches(language, $0) } ?? languages.count, sound.contains("DEFAULT=YES") ? 0 : 1)
        }
        var audio = sounds.sorted { rank($0) < rank($1) }.enumerated().compactMap { index, sound -> MPVSeparateAudio? in
            guard let name = LoudnessScan.attribute("NAME", in: sound),
                  let url = LoudnessScan.attribute("URI", in: sound).flatMap({ URL(string: $0, relativeTo: primaryFormat.url) }) else { return nil }
            return MPVSeparateAudio(id: "\(index)-hls", url: url.absoluteURL, label: name, languageCode: LoudnessScan.attribute("LANGUAGE", in: sound),
                                    loudness: loudness.tracks.first { $0.name == name }?.lufs)
        }
        guard let first = audio.first, !onlyToRaise || AudioLoudness.needsRaise(first.loudness ?? loudness.video), let playlist = await text(first.url) else { return nil }
        audio = audio.map { .init(id: $0.id, url: MPVPlaylist.address($0.url, of: playlist), label: $0.label, languageCode: $0.languageCode, loudness: $0.loudness) }
        let video = variants.enumerated().compactMap { index, variant -> PlaybackFormat? in
            guard let picture = variant.videoAttributes else { return nil }
            let codec = picture.codecTypes.first.map { type in String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: type >> $0) }, as: UTF8.self) }
            return PlaybackFormat(id: PlaybackFormat.playlistPicture + "\(index)", url: MPVPlaylist.address(variant.url, of: playlist), mimeType: "application/x-mpegURL",
                                  width: Int(picture.presentationSize.width), height: Int(picture.presentationSize.height),
                                  fps: picture.nominalFrameRate, bitrate: variant.peakBitRate.map(Int.init),
                                  videoCodec: codec, audioCodec: nil, isHLS: false, headers: primaryFormat.headers)
        }
        guard let best = PlaybackFormat.menuChoices(video, alternateBackend: true, hdrCapable: true).first else { return nil }
        var separated = selecting(best, from: video)
        separated.separateAudio = audio
        return separated
    }

    /// A renewed delivery can change URLs or switch from an HLS master to separate files.
    func selectingQuality(_ label: String, replacingUnavailable: Bool) -> Self? {
        guard !primaryFormat.isHLS else { return nil }
        let files = [primaryFormat] + alternateFormats
        let choices = PlaybackFormat.menuChoices(files, alternateBackend: needsAlternateBackend, hdrCapable: true)
        let selected = replacingUnavailable ? PlaybackQualityOption.retainedLabel(label, in: choices.compactMap(\.qualityID)) : label
        guard let match = choices.first(where: { $0.qualityID == selected }) else { return nil }
        return selecting(match, from: files)
    }

    private func selecting(_ best: PlaybackFormat, from files: [PlaybackFormat]) -> Self {
        var selected = self
        selected.primaryFormat = best
        selected.alternateFormats = files.filter { !$0.isHLS && $0.id != best.id && $0.needsAlternateBackend == best.needsAlternateBackend }
        selected.playbackAsset = nil
        selected.playableAsset = nil
        return selected
    }

    private enum CodingKeys: String, CodingKey {
        case videoID, title, durationSeconds, primaryFormat, alternateFormats, captions, chapters
        case storyboard, resolvedAt, expiresAt, resolverEngine, resolveLatencyMs
    }

    public init(
        videoID: String,
        title: String,
        durationSeconds: Double,
        primaryFormat: PlaybackFormat,
        alternateFormats: [PlaybackFormat] = [],
        captions: [CaptionTrack] = [],
        chapters: [VideoChapter] = [],
        storyboard: VideoStoryboard? = nil,
        resolvedAt: Date = Date(),
        expiresAt: Date = Date().addingTimeInterval(3600),
        resolverEngine: String,
        resolveLatencyMs: Int = 0
    ) {
        self.videoID = videoID
        self.title = title
        self.durationSeconds = durationSeconds
        self.primaryFormat = primaryFormat
        self.alternateFormats = alternateFormats
        self.captions = captions
        self.chapters = chapters
        self.storyboard = storyboard
        self.resolvedAt = resolvedAt
        self.expiresAt = expiresAt
        self.resolverEngine = resolverEngine
        self.resolveLatencyMs = resolveLatencyMs
    }

    public static func == (lhs: ResolvedStream, rhs: ResolvedStream) -> Bool {
        lhs.videoID == rhs.videoID && lhs.title == rhs.title && lhs.durationSeconds == rhs.durationSeconds
            && lhs.primaryFormat == rhs.primaryFormat && lhs.alternateFormats == rhs.alternateFormats
            && lhs.captions == rhs.captions && lhs.chapters == rhs.chapters && lhs.storyboard == rhs.storyboard
            && lhs.resolvedAt == rhs.resolvedAt && lhs.expiresAt == rhs.expiresAt
            && lhs.resolverEngine == rhs.resolverEngine && lhs.resolveLatencyMs == rhs.resolveLatencyMs
    }

    public func isFresh(now: Date = Date()) -> Bool {
        now.addingTimeInterval(120) < expiresAt
    }
}

// MARK: - Watch Progress Models (strictly separating local vs verified remote account history)

public enum ProgressOrigin: String, Codable, Hashable, Sendable {
    case localDeviceOnly = "local_device_only"
    case verifiedRemoteAccount = "verified_remote_account"

    public var badgeLabel: String {
        switch self {
        case .localDeviceOnly: return "This \(PlaybackPlatform.deviceName)"
        case .verifiedRemoteAccount: return "Account Synced"
        }
    }
}

public struct WatchProgressRecord: Identifiable, Hashable, Codable, Sendable {
    public var id: String { "\(accountID)::\(videoID)" }
    public let accountID: String
    public let videoID: String
    /// Empty until YouTube names a video that a link or a phone started by its ID.
    public internal(set) var title: String
    public internal(set) var channelTitle: String
    /// Optional so records saved before it existed still decode.
    public internal(set) var channelID: String?
    public let thumbnailURL: String?
    public let positionSeconds: Double
    public let durationSeconds: Double
    public let isCompleted: Bool
    public let updatedAt: Date
    public let origin: ProgressOrigin
    /// When the account's YouTube watch history took this place. Nil when YouTube has not been
    /// told it.
    public let reportedAt: Date?
    /// A local completion chosen by the viewer. Ordinary playback replaces this mark.
    public let markedWatchedAt: Date?

    public init(
        accountID: String,
        videoID: String,
        title: String = "",
        channelTitle: String = "",
        channelID: String? = nil,
        thumbnailURL: String? = nil,
        positionSeconds: Double,
        durationSeconds: Double,
        isCompleted: Bool,
        updatedAt: Date = Date(),
        origin: ProgressOrigin,
        reportedAt: Date? = nil,
        markedWatchedAt: Date? = nil
    ) {
        self.accountID = accountID
        self.videoID = videoID
        self.title = title
        self.channelTitle = channelTitle
        self.channelID = channelID
        self.thumbnailURL = thumbnailURL
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.isCompleted = isCompleted
        self.updatedAt = updatedAt
        self.origin = origin
        self.reportedAt = reportedAt
        self.markedWatchedAt = markedWatchedAt
    }

    /// Whether YouTube still has to name the video. "Channel • Episode" was once saved as a channel.
    var needsNames: Bool { title.isEmpty || channelTitle.contains(" • ") }

    public var fraction: Double {
        guard durationSeconds > 0 else { return 0 }
        return min(1, max(0, positionSeconds / durationSeconds))
    }

    public var remainingLabel: String {
        let remaining = max(0, durationSeconds - positionSeconds)
        if isCompleted || remaining < 30 {
            return "Watched"
        }
        // The nearest minute, at least one, and never more whole minutes than the video has:
        // rounded up, 3:20 left of a 3:24 video read "4 min left" beside its 3:24 badge.
        let mins = max(1, min(Int((remaining / 60).rounded()), Int(durationSeconds / 60)))
        return "\(mins) min left"
    }
}

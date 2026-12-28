import Foundation
import YouTubeTVKit

/// Maps the client's playback result for both signed-in and anonymous viewers.
public actor YouTubeTVStreamResolver: StreamResolver {
    public nonisolated let supportsDeliveryRecovery = true
    private let client: any YouTubeTVPlaybackClient

    public init(client: any YouTubeTVPlaybackClient) {
        self.client = client
    }

    /// Warms the library's in-flight resolution for a card the viewer may select.
    public func prepare(videoID: String) async {
        await client.prepare(videoID: videoID)
    }

    // The client owns prepared results. A second cache keyed only by video would survive account changes.
    public func invalidateCache(videoID: String? = nil) async {
        if let videoID { await client.invalidatePlayback(videoID: videoID) }
    }

    public func resolve(videoID: String, preferredMaxHeight: Int = 2160) async throws -> ResolvedStream {
        try await resolve(videoID: videoID, preferredMaxHeight: preferredMaxHeight) { _ in }
    }

    public func resolve(videoID: String, preferredMaxHeight: Int,
                        onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void) async throws -> ResolvedStream {
        let timing = ResolutionTiming()
        let playback: YouTubeTVPlayback
        do {
            playback = try await ResolutionTiming.$current.withValue(timing) {
                try await client.playback(videoID: videoID, startingAt: Self.startupPosition, onFailure: onFailure)
            }
        } catch {
            let sample = timing.sample()
            Task { await DiagnosticsTrace.shared.recordResolution(sample) }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw Self.resolverError(error)
        }
        let sample = timing.sample(signedIn: playback.authorizedAccountID != nil,
                                   localManifest: playback.hlsManifest?.url.host == "127.0.0.1")
        Task { await DiagnosticsTrace.shared.recordResolution(sample) }
        guard let stream = Self.stream(from: playback, resolveLatencyMs: sample.libraryMs) else {
            throw StreamResolverError.decodingFailed
        }
        return stream
    }

    // MARK: - Mapping

    /// The Kit task which probes this delivery inherits the same display preference as Play.
    @TaskLocal static var startupAllowsHDR = false
    @TaskLocal static var startupPosition: Double = 0

    /// When a separate file wins without inspecting the HLS variants, use it and the
    /// selected language for the existing media check. Leave ambiguous ties to HLS.
    static func startupSelection(_ playback: YouTubeTVPlayback, allowHDR: Bool) -> (video: URL, audio: URL)? {
        guard let limit = playback.hlsManifest?.maxHeight else { return nil }
        let files = separateVideoFormats(playback)
        let choices = PlaybackFormat.menuChoices(files, alternateBackend: true, hdrCapable: allowHDR)
        guard let best = choices.first, let height = best.height,
              height > limit || (height == limit && allowHDR && choices.contains(where: \.isHDR)),
              let audio = separateAudio(playback.formats.filter { $0.content == .audioOnly }).first else { return nil }
        return (best.url, audio.url)
    }

    private static func separateVideoFormats(_ playback: YouTubeTVPlayback) -> [PlaybackFormat] {
        playback.formats.filter { format in
            guard format.content == .videoOnly, let codec = format.videoCodecText?.lowercased() else { return false }
            return codec.hasPrefix("vp9") || codec.hasPrefix("vp09") || (playback.hlsManifest == nil && codec.hasPrefix("av01"))
        }.sorted { ($0.height ?? 0) > ($1.height ?? 0) }.map { format in
            PlaybackFormat(
                id: "codec-\(format.id)", url: format.url,
                mimeType: format.mimeType ?? "video/webm",
                width: format.width, height: format.height, fps: format.fps, bitrate: format.bitrate,
                videoCodec: format.videoCodecText, audioCodec: nil,
                isHLS: false, headers: playback.requestHeaders
            )
        }
    }

    /// Converts what the library reports into the app's stream model. The manifest is the primary
    /// format when there is one, otherwise the best stream with both picture and sound. Nil when
    /// the library holds nothing this player can play.
    public static func stream(from playback: YouTubeTVPlayback, now: Date = Date(), resolveLatencyMs: Int = 0) -> ResolvedStream? {
        var formats: [PlaybackFormat] = []
        if let manifest = playback.hlsManifest {
            formats.append(PlaybackFormat(
                id: "hls",
                url: manifest.url,
                mimeType: "application/x-mpegURL",
                height: manifest.maxHeight,
                fps: manifest.maxFPS,
                videoCodec: nil,
                audioCodec: nil,
                isHLS: true,
                headers: playback.requestHeaders
            ))
        }
        // AVPlayer plays one address, so only streams with both picture and sound are offered,
        // best first. Separate video or audio streams are left out.
        for format in playback.formats.filter({ $0.content == .progressive }).reversed() {
            formats.append(PlaybackFormat(
                id: format.id,
                url: format.url,
                mimeType: format.mimeType ?? "video/mp4",
                width: format.width,
                height: format.height,
                fps: format.fps,
                bitrate: format.bitrate,
                videoCodec: format.videoCodecText,
                audioCodec: nil,
                isHLS: false,
                headers: playback.requestHeaders
            ))
        }
        // Keep separate files even at the manifest's height: they may be the only way
        // to select SDR without letting an adaptive player switch back to HDR.
        let canUseSeparateVideo = formats.isEmpty || playback.formats.contains { $0.content == .audioOnly }
        let alternateCodecs = canUseSeparateVideo ? separateVideoFormats(playback) : []
        formats.append(contentsOf: alternateCodecs)
        guard let primary = formats.first(where: { !$0.id.hasPrefix("codec-") }) ?? formats.first else { return nil }

        let chapters = playback.metadata?.chapters.map(YouTubeTVMapping.chapter) ?? []
        var stream = ResolvedStream(
            videoID: playback.videoID,
            title: playback.metadata?.title ?? playback.title ?? "",
            durationSeconds: playback.metadata?.durationSeconds ?? playback.durationSeconds ?? 0,
            primaryFormat: primary,
            alternateFormats: Array(formats.dropFirst()),
            captions: playback.captions.map { track in
                CaptionTrack(
                    id: track.id,
                    languageCode: track.languageCode,
                    label: CaptionTrack.label(track.label, isAutoGenerated: track.isAutoGenerated),
                    url: track.url,
                    isAutoGenerated: track.isAutoGenerated
                )
            },
            chapters: chapters.isEmpty ? playback.chapters.map { chapter in
                VideoChapter(title: chapter.title, startSeconds: chapter.startSeconds, endSeconds: chapter.endSeconds, thumbnailURL: chapter.thumbnailURL)
            } : chapters,
            storyboard: playback.metadata?.storyboard.flatMap(VideoStoryboard.init),
            resolvedAt: now,
            expiresAt: playback.expiresAt,
            resolverEngine: playback.authorizedAccountID == nil ? "youtubetvkit" : "youtubetvkit+account",
            resolveLatencyMs: resolveLatencyMs
        )
        stream.metadata = playback.metadata
        stream.sabrVideoSegment = playback.sabrVideoSegment
        stream.primedFiles = playback.primedFiles.map {
            .init(video: $0.video, audio: $0.audio, signedIn: playback.authorizedAccountID != nil,
                  videoSegment: playback.sabrFileSegment)
        }
        stream.playbackAsset = try? playback.makeAVAsset()
        stream.playableAsset = playback.playableAsset
        let audio = playback.formats.filter { $0.content == .audioOnly }
        let tracks = audio.compactMap(\.audioTrack).filter { !$0.isDescriptive }
        stream.audioFallbackLanguages = [tracks.first(where: \.isOriginal), tracks.first(where: \.isDefault)].compactMap { $0?.languageCode }
        if !alternateCodecs.isEmpty { stream.separateAudio = separateAudio(audio) }
        stream.loudness.video = playback.loudness ?? playback.formats.lazy.compactMap(\.loudness).first
        stream.loudness.tracks = (playback.hlsManifest?.audio ?? []).compactMap { rendition in
            rendition.loudness.map { .init(name: rendition.name, languageCode: rendition.languageCode, lufs: $0) }
        } + stream.separateAudio.compactMap { file in
            file.loudness.map { .init(name: file.label, languageCode: file.languageCode, lufs: $0) }
        }
        return stream
    }

    /// One file per rendition, without YouTube's compressed or voice-boosted copies where the track has a
    /// plain one. Bitrate chooses an encoding, never a language.
    static func separateAudio(_ formats: [YouTubeTVStreamFormat], language: String = PlaybackAudioTrack.appLanguage) -> [MPVSeparateAudio] {
        var seen = Set<YouTubeTVStreamFormat.AudioTrack?>()
        let choices = formats
            .sorted { ($0.isAlteredMix ? 1 : 0, -($0.bitrate ?? 0)) < ($1.isAlteredMix ? 1 : 0, -($1.bitrate ?? 0)) }
            .filter { seen.insert($0.audioTrack).inserted }
        func rank(_ format: YouTubeTVStreamFormat) -> (Int, Int, Int, Int, String) {
            let track = format.audioTrack
            return (track?.isDescriptive == true ? 1 : 0,
                    PlaybackAudioTrack.matches(track?.languageCode, language) ? 0 : 1, track?.isOriginal == true ? 0 : 1,
                    track?.isDefault == true ? 0 : 1, track?.displayName ?? "")
        }
        return choices.sorted { rank($0) < rank($1) }.enumerated().map { index, format in
            let track = format.audioTrack
            let name = track?.displayName ?? track?.languageCode.flatMap { Locale.current.localizedString(forIdentifier: $0) }
            return MPVSeparateAudio(id: "\(index)-\(format.id)", url: format.url, label: name ?? "Audio",
                                    languageCode: track?.languageCode, loudness: format.loudness)
        }
    }

    /// Keep YouTube's playback decisions separate from transient resolver failures.
    static func resolverError(_ error: any Error) -> StreamResolverError {
        guard let failure = error as? YouTubeTVError else {
            return .resolverUnavailable(error.localizedDescription)
        }
        switch failure {
        case .playbackVerificationRequired:
            return .verificationRequired
        case .playbackBlocked(let block):
            switch block {
            case .ageRestricted:
                return .ageRestricted
            case .regionBlocked:
                return .geoBlocked
            case .requiresSignIn:
                return .loginRequired
            case .unavailable:
                return .playbackBlocked("This video is private, removed or otherwise unavailable")
            case .membersOnly:
                return .playbackBlocked("This video is for channel members only")
            case .offline:
                return .playbackBlocked("This live stream has not started or has ended")
            case .other(let reason):
                return .playbackBlocked(reason.isEmpty ? "YouTube blocked playback of this video." : reason)
            }
        case .streamsUnavailable:
            return .formatUnavailable("No HLS or progressive stream returned")
        case .invalidResponse:
            return .decodingFailed
        case .network(let message), .requestFailed(_, let message), .playbackSolverFailed(let message):
            return .resolverUnavailable(message)
        case .notSignedIn, .unknownAccount, .signInExpired, .signInDeclined, .sessionExpired:
            return .resolverUnavailable(failure.localizedDescription)
        }
    }
}

private extension YouTubeTVStreamFormat {
    /// The video codec of a MIME type such as `video/mp4; codecs="avc1.640028"`, when it names one.
    var videoCodecText: String? {
        if let codec = codecs?.split(separator: ",").first { return String(codec) }
        guard let mimeType, let start = mimeType.range(of: "codecs=\"") else { return nil }
        let codecs = mimeType[start.upperBound...].prefix { $0 != "\"" }
        return codecs.split(separator: ",").first.map(String.init)
    }
}

import AVFoundation
import Foundation
import Synchronization
#if os(macOS)
import TVPlayerSound
#endif
import YouTubeTVKit

/// One speculative start. Play can take the resolution while it is in flight, or
/// the player as well once its source and start position have been selected.
@MainActor
final class PlaybackPreparation {
    nonisolated static let lifetime: TimeInterval = 600

    struct Source: Sendable {
        let resolved: ResolvedStream
        let options: ResolvedStream.PlaybackOptions

        func isCurrent(now: Date = Date()) -> Bool {
            // Keep the same maximum age and expiry margin as the library's playback cache.
            let age = now.timeIntervalSince(resolved.resolvedAt)
            return (0..<PlaybackPreparation.lifetime).contains(age) && resolved.isFresh(now: now)
        }
    }

    struct ResolutionFailure: Error {
        let original: Error
        let report: YouTubeTVPlaybackFailure?
    }

    let videoID: String
    let accountID: String?
    let accountGeneration: Int
    let owner: UUID
    let source: Task<Source?, Error>
    private(set) var failedBeforePlay = false
    private var prebuffer: Task<Void, Never>?
    private var format: PlaybackFormat?
    private var start: Double?
    private(set) var native: PreparedAVPlayer?
    private(set) var alternate: MPVPlaybackEngine?

    var readyToPlay: Bool {
        if let native { return native.positioned && native.item.status == .readyToPlay }
        return alternate?.canPromote == true && alternate?.hasDecodedFrame == true
    }

    init(video: YouTubeVideo, accountID: String?, accountGeneration: Int, owner: UUID,
         resolver: any StreamResolver, progress: WatchProgressEngine, accountPlace: AccountPlace?,
         explicitStart: Double?, displayedProgress: WatchProgressRecord?, allowHDR: Bool, levelsVolume: Bool) {
        videoID = video.id
        self.accountID = accountID
        self.accountGeneration = accountGeneration
        self.owner = owner
        source = Task {
            try Task.checkCancellation()
            let failure = Mutex<YouTubeTVPlaybackFailure?>(nil)
            let stream: ResolvedStream
            do {
                // The card already has the merged place. Avoid another account lookup
                // for this hint. The player still checks the latest record below.
                let hint = explicitStart ?? ResumePoint.seconds(
                    local: displayedProgress, account: nil, duration: video.durationSeconds
                )
                stream = try await resolver.resolve(videoID: video.id, allowHDR: allowHDR, startingAt: hint) { report in
                    failure.withLock { $0 = report }
                }
            } catch {
                throw ResolutionFailure(original: error, report: failure.withLock { $0 })
            }
            try Task.checkCancellation()
            guard stream.videoID == video.id, stream.isFresh() else { return nil }
            let options = await stream.playbackOptions()
            try Task.checkCancellation()
            return Source(resolved: stream, options: options)
        }
        prebuffer = Task { [weak self, source] in
            guard let source = try? await source.value else {
                self?.failedBeforePlay = true
                return
            }
            guard !Task.isCancelled, let stream = try? source.options.stream(allowHDR: allowHDR) else { return }
            let local = explicitStart == nil
                ? await progress.resumeRecord(accountID: accountID ?? "guest", videoID: video.id) : nil
            guard let self, !Task.isCancelled else { return }
            let position = explicitStart ?? stream.automaticResumePosition(ResumePoint.seconds(
                local: local, account: accountPlace, duration: video.durationSeconds,
                streamDuration: stream.durationSeconds
            ))
            format = stream.primaryFormat
            start = position
            if stream.needsAlternateBackend {
                let player = MPVPlaybackEngine()
                player.prepare(stream: stream, startPosition: position)
                alternate = player
            } else {
                native = PreparedAVPlayer(stream: stream, startPosition: position, levelsVolume: levelsVolume)
            }
            ProfileTrace.event("prebuffer")
        }
    }

    isolated deinit {
        source.cancel()
        prebuffer?.cancel()
    }

    func claim() {
        // Never make Play wait for a speculative seek or preroll to finish.
        prebuffer?.cancel()
    }

    func matches(_ stream: ResolvedStream, startPosition: Double) -> Bool {
        videoID == stream.videoID && format == stream.primaryFormat && start == startPosition
    }
}

extension ResolvedStream {
    var needsAlternateBackend: Bool {
        primaryFormat.isVP9 || primaryFormat.videoCodec?.lowercased().hasPrefix("av01") == true
    }
}

/// Set the initial time before installing an item so HLS opens at the resume
/// segment. Play can take over the pending seek without restarting it.
@MainActor
final class InitialItemSeek {
    var onFinish: ((Bool) -> Void)?

    init(item: AVPlayerItem, seconds: Double) {
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        item.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [self] finished in
            Task { @MainActor in
                onFinish?(finished)
                onFinish = nil
            }
        }
    }
}

/// A paused player has no playback callbacks, audio-session ownership or Now Playing entry.
/// Keep the item installed when the engine takes it, including an unfinished media request.
@MainActor
final class PreparedAVPlayer {
    let player = AVPlayer()
    let item: AVPlayerItem
    #if os(macOS)
    let level = SoundLevel()
    #endif
    private(set) var initialSeek: InitialItemSeek?
    private var itemStatus: NSKeyValueObservation?
    private var playerStatus: NSKeyValueObservation?
    private var claimed = false
    private(set) var positioned: Bool

    init(stream: ResolvedStream, startPosition: Double, levelsVolume: Bool) {
        positioned = startPosition <= 0.5
        let format = stream.primaryFormat
        item = Self.makeItem(url: format.url, headers: format.headers, asset: stream.playbackAsset, preparing: true)
        Self.configureAudio(player, preferred: nil, fallback: stream.audioFallbackLanguages)
        #if os(macOS)
        if levelsVolume, SoundOutput.shared.takesTap {
            // Prebuffered sound already has its gain when Play takes it.
            let loudness = stream.loudness.playing(format)
            let track = loudness.track(nil, languages: [PlaybackAudioTrack.appLanguage] + stream.audioFallbackLanguages)
            level.set(decibels: loudness.gain(for: track, limited: true))
        }
        if SoundOutput.shared.takesTap { level.apply(to: item) }
        #endif
        if !positioned {
            initialSeek = InitialItemSeek(item: item, seconds: startPosition)
            initialSeek?.onFinish = { [weak self] finished in
                guard let self, !claimed else { return }
                initialSeek = nil
                positioned = finished
                prepareIfReady()
            }
        }
        player.replaceCurrentItem(with: item)
        playerStatus = player.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.prepareIfReady() }
        }
        itemStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.prepareIfReady() }
        }
    }

    static func makeItem(url: URL, headers: [String: String], asset: AVURLAsset?, preparing: Bool = false) -> AVPlayerItem {
        let options = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let item = AVPlayerItem(asset: asset ?? AVURLAsset(url: url, options: options))
        // Core places the rendition it just fetched first. Let Auto adapt
        // after opening that rendition instead of downloading a second one.
        let coreMaster = url.host == "127.0.0.1" && url.path.hasPrefix("/d/") && url.lastPathComponent == "master.m3u8"
        if coreMaster { item.startsOnFirstEligibleVariant = true }
        if preparing || coreMaster { item.preferredForwardBufferDuration = 3 }
        return item
    }

    static func configureAudio(_ player: AVPlayer, preferred: String?, fallback: [String]) {
        let languages = [preferred, PlaybackAudioTrack.appLanguage].compactMap { $0 } + fallback
        let criteria = AVPlayerMediaSelectionCriteria(preferredLanguages: languages, preferredMediaCharacteristics: nil)
        player.setMediaSelectionCriteria(criteria, forMediaCharacteristic: .audible)
    }

    private func prepareIfReady() {
        guard !claimed, positioned, itemStatus != nil, item.status == .readyToPlay, player.status == .readyToPlay else { return }
        itemStatus = nil
        playerStatus = nil
        guard player.rate == 0 else { return }
        player.preroll(atRate: 1) { finished in
            if finished { ProfileTrace.event("prepared") }
        }
    }

    func take() -> AVPlayer? {
        guard !claimed, player.status != .failed, item.status != .failed else { return nil }
        claimed = true
        itemStatus = nil
        playerStatus = nil
        player.cancelPendingPrerolls()
        return player
    }

    isolated deinit {
        if !claimed {
            player.cancelPendingPrerolls()
            item.cancelPendingSeeks()
            player.replaceCurrentItem(with: nil)
        }
    }
}

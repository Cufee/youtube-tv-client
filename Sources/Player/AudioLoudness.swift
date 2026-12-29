import Foundation
import TVPlayerKit

extension PlaybackLoudness {
    /// On the Mac, a limiter holds the peaks of raised sound. Whether tvOS lets it reach streamed sound isn't known,
    /// so there a raise waits for the track's peak and stops at it.
    #if os(macOS)
    static let hasLimiter = true
    #else
    static let hasLimiter = false
    #endif
}

/// The loudness of a video's audio tracks, and the one fixed gain it gives each.
public struct AudioLoudness: Equatable, Sendable {
    public struct Track: Equatable, Sendable {
        let name: String
        let languageCode: String?
        /// In LUFS, as YouTube measured it.
        var lufs: Double?
        /// The highest true peak of the whole track in dBTP. YouTube gives none.
        var peak: Double?
    }

    /// In LUFS, for a track without a value of its own.
    var video: Double?
    /// The default track first.
    var tracks: [Track] = []

    /// Before the player names its track, the languages it was asked for predict it.
    func track(_ name: String?, languages: [String] = []) -> Track? {
        tracks.first { $0.name == name }
            ?? languages.lazy.compactMap { language in
                tracks.first { PlaybackAudioTrack.matches($0.languageCode, language) }
            }.first
            ?? tracks.first
    }

    /// In dB. A track of unknown loudness keeps its level.
    func gain(for track: Track?) -> Double {
        guard let lufs = track?.lufs ?? video else { return 0 }
        return PlaybackLoudness.hasLimiter ? PlaybackLoudness.gain(for: lufs) : PlaybackLoudness.gain(for: lufs, peak: track?.peak)
    }

    mutating func add(_ result: LoudnessScan.Result, to track: Track) {
        for i in tracks.indices where tracks[i] == track {
            tracks[i].lufs = tracks[i].lufs ?? video ?? result.loudness
            tracks[i].peak = result.peak
        }
    }

    /// Whether reading the track could change its gain by a decibel or more.
    func isWorthMeasuring(_ track: Track) -> Bool {
        guard track.peak == nil else { return false }
        return (track.lufs ?? video).map { !PlaybackLoudness.hasLimiter && PlaybackLoudness.target - $0 >= 1 } ?? true
    }

    /// A progressive file's one track is the video's own, whatever dubs the other formats offer.
    func playing(_ format: PlaybackFormat) -> Self {
        format.isHLS || format.id.hasPrefix("codec-") ? self : Self(video: video)
    }
}

/// The gain a player's sound has now.
@MainActor
final class PlaybackGain {
    private var current = 0.0
    private var target = 0.0
    private var glide: Task<Void, Never>?
    private let apply: @MainActor (Double) -> Void

    init(apply: @escaping @MainActor (Double) -> Void) { self.apply = apply }

    /// Leaves the rest of a glide out, for the next video.
    func endGlide() {
        glide?.cancel()
        glide = nil
        current = target
    }

    /// - Parameter gliding: For a change the viewer didn't ask for. Slow, unless it comes in the first seconds.
    func set(_ gain: Double, gliding: Bool = false) {
        // Nothing new, but the player may be. A glide goes on.
        if gain == target { return apply(current) }
        target = gain
        guard gliding else {
            endGlide()
            return apply(gain)
        }
        guard glide == nil else { return }
        glide = Task { [weak self] in
            while let self, !Task.isCancelled, current != target {
                let step = PlaybackLoudness.hasLimiter ? 0.75 : 0.125
                current += min(max(target - current, -step), step)
                apply(current)
                try? await Task.sleep(for: .milliseconds(250))
            }
            if !Task.isCancelled { self?.glide = nil }
        }
    }
}

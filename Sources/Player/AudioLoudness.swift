import Foundation
import TVPlayerKit

/// The loudness YouTube measured for a video's audio, in LUFS, and the one fixed gain it gives each track.
public struct AudioLoudness: Equatable, Sendable {
    struct Track: Equatable, Sendable {
        let name: String
        let languageCode: String?
        let lufs: Double
    }

    /// YouTube's own target: a video without a value must not play louder than the rest.
    private static let assumed = -14.0

    var video: Double?
    /// The default track first.
    var tracks: [Track] = []

    /// In dB. Before the player names its track, the languages it was asked for predict it.
    func gain(track name: String?, languages: [String] = []) -> Double {
        let track = tracks.first { $0.name == name }
            ?? languages.lazy.compactMap { language in
                tracks.first { PlaybackAudioTrack.matches($0.languageCode, language) }
            }.first
            ?? tracks.first
        return PlaybackLoudness.gain(for: track?.lufs ?? video ?? Self.assumed)
    }
}

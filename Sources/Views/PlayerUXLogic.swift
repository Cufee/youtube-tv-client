import Foundation

/// Pure in-player decisions, kept out of the view so they are unit-tested.
enum PlayerUXLogic {
    static let upNextCountdownSeconds = 5
    /// The video played to its end and nothing is on its way to replace that: no seek and no
    /// stream resolve.
    static func endedByItself(phase: PlaybackPhase, isSeekingOrRecovering: Bool) -> Bool {
        phase == .ended(.verifiedAudioVideoEnd) && !isSeekingOrRecovering
    }

    /// The video is over: it played to its end, or a seek landed on its end, and no seek or
    /// stream resolve is still running. With nothing to follow, the player then closes.
    static func isOver(phase: PlaybackPhase, isSeekingOrRecovering: Bool) -> Bool {
        (phase == .ended(.verifiedAudioVideoEnd) || phase == .ended(.seekedPastEnd)) && !isSeekingOrRecovering
    }

    /// The queue entry after `currentVideoID`, offered only after a verified natural end:
    /// never after a stall (`networkInterruption`), a seek past the end, a user stop, or a failure,
    /// and never while a seek or stream resolve is still in flight.
    static func upNextVideo(
        phase: PlaybackPhase,
        currentVideoID: String?,
        queue: [YouTubeVideo],
        isSeekingOrRecovering: Bool
    ) -> YouTubeVideo? {
        guard endedByItself(phase: phase, isSeekingOrRecovering: isSeekingOrRecovering),
              let currentVideoID,
              let index = queue.firstIndex(where: { $0.id == currentVideoID }),
              index + 1 < queue.count else { return nil }
        return queue[index + 1]
    }

    /// The quality as the playback bar shows it: the choice, then what plays when that differs,
    /// such as "Auto (1080p60)" or "1080p60 (playing 720p60)". A single file shows its own label.
    static func qualityStatus(_ snapshot: PlaybackSnapshot) -> String {
        guard !snapshot.qualityOptions.isEmpty else { return snapshot.activeQualityLabel }
        let choice = snapshot.selectedQualityLabel ?? "Auto"
        guard let playing = snapshot.playingQualityLabel, playing != snapshot.selectedQualityLabel else { return choice }
        return snapshot.selectedQualityLabel == nil ? "Auto (\(playing))" : "\(choice) (playing \(playing))"
    }

    /// A playback rate as the viewer reads it: 1x, 1.25x.
    static func rateLabel(_ rate: Float) -> String {
        String(format: "%gx", Double(rate))
    }

    /// The chapter whose start is the latest one at or before `seconds`; `nil` before the first chapter.
    static func currentChapter(at seconds: Double, in chapters: [VideoChapter]) -> VideoChapter? {
        chapters.filter { $0.startSeconds <= seconds }.max { $0.startSeconds < $1.startSeconds }
    }
}

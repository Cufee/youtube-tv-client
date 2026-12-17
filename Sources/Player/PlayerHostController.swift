import MediaPlayer
import TVPlayerKit

/// System transport controls (AirPods, Control Center and media keys) for one player session.
@MainActor
final class PlayerMediaCommands {
    private var tokens: [(MPRemoteCommand, Any)] = []
    private var handler: (@MainActor (TVPlayerKit.RemoteCommand) -> Void)?

    func activate(_ handler: @escaping @MainActor (TVPlayerKit.RemoteCommand) -> Void) {
        deactivate()
        self.handler = handler
        let center = MPRemoteCommandCenter.shared()

        func bind(_ command: MPRemoteCommand, map: @escaping @Sendable (MPRemoteCommandEvent) -> RemoteCommand?) {
            command.isEnabled = true
            let token = command.addTarget { @Sendable [weak self] event in
                guard let input = map(event) else { return .commandFailed }
                Task { @MainActor in self?.handler?(input) }
                return .success
            }
            tokens.append((command, token))
        }

        bind(center.playCommand) { _ in .play }
        bind(center.pauseCommand) { _ in .pause }
        bind(center.togglePlayPauseCommand) { _ in .playPause }
        bind(center.stopCommand) { _ in .stop }
        bind(center.nextTrackCommand) { _ in .nextEpisode }
        bind(center.previousTrackCommand) { _ in .previousEpisode }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        bind(center.skipForwardCommand) { _ in .skipForward(seconds: 10) }
        bind(center.skipBackwardCommand) { _ in .skipBackward(seconds: 10) }
        bind(center.changePlaybackPositionCommand) { event in
            guard let position = event as? MPChangePlaybackPositionCommandEvent else { return nil }
            return .seekAbsolute(seconds: position.positionTime)
        }
    }

    func deactivate() {
        handler = nil
        for (command, token) in tokens { command.removeTarget(token) }
        tokens.removeAll()
    }
}

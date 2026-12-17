import SwiftUI
#if os(macOS)
import AppKit
import TVPlayerKit
import TVUIKit
#endif

extension View {
    func withYouTubePlayerHost() -> some View {
        #if os(macOS)
        environment(\.playerHost, PlayerHostProvider(id: "youtube") { configuration in
            AnyView(
                PlayerSurface(engine: configuration.engine)
                    .accessibilityIdentifier("player_screen")
                    .overlay { configuration.overlay.spatialFocusLayer(1) }
                    .background { PlayerKeys(configuration: configuration) }
            )
        })
        .environment(\.tvFocusBridge, TVFocusBridge(
            id: "youtube",
            control: { AnyView(PlayerControl(content: $0, trigger: $1)) },
            section: { AnyView($0.focusSection()) },
            move: { AnyView($0.focusedValue(\.playerMove, $1)) },
            focusObserver: { AnyView($0.environment(\.playerFocusChanged, $1)) }
        ))
        #else
        self
        #endif
    }
}

#if os(macOS)
private extension EnvironmentValues {
    @Entry var playerFocusChanged: (@MainActor (Bool) -> Void)? = nil
}

private extension FocusedValues {
    @Entry var playerMove: (@MainActor (MoveCommandDirection) -> Bool)?
    @Entry var playerSelect: (@MainActor () -> Void)?
}

private struct PlayerControl: View {
    let content: AnyView
    let trigger: @MainActor () -> Void
    @FocusState private var focused: Bool
    @Environment(\.playerFocusChanged) private var focusChanged

    var body: some View {
        content
            .environment(\.tvControlIsFocused, focused)
            .remoteFocused($focused)
            .focusedValue(\.playerSelect, trigger)
            .onChange(of: focused) { _, value in focusChanged?(value) }
    }
}

/// Offer keys to the player before SpatialFocus moves between overlay controls.
private struct PlayerKeys: NSViewRepresentable {
    let configuration: PlayerHostConfiguration
    @FocusedValue(\.playerMove) private var move
    @FocusedValue(\.playerSelect) private var select

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        SpatialFocus.shared.interceptor = { [weak coordinator] event in
            guard let coordinator, let key = MacRemoteKey(event) else { return false }
            let down = event.type == .keyDown
            if down { configuration.onActivity() }

            // A scan can cross into an overlay before the key comes up.
            if key == coordinator.heldKey {
                if !down { coordinator.release(key, send: configuration.onCommand) }
                return true
            }
            if key != .back, key != .playPause, !configuration.hostOwnsDirectionalPresses() {
                guard down else { return false }
                switch key {
                case .select:
                    guard let select else { return false }
                    if !event.isARepeat { select() }
                    return true
                case .left: return move?(.left) ?? false
                case .right: return move?(.right) ?? false
                case .up: return move?(.up) ?? false
                case .down: return move?(.down) ?? false
                default: return false
                }
            }

            guard down, !event.isARepeat else { return true }
            switch key {
            case .back: configuration.onCommand(.menu)
            case .playPause: configuration.onCommand(.playPause)
            case .up: configuration.onCommand(.showHUD)
            case .down: configuration.onCommand(.openEpisodes)
            case .select: configuration.onCommand(.select)
            case .left, .right: coordinator.hold(key, send: configuration.onCommand)
            }
            return true
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        SpatialFocus.shared.interceptor = nil
        coordinator.holdTask?.cancel()
    }

    @MainActor
    final class Coordinator {
        var heldKey: MacRemoteKey?
        var holdTask: Task<Void, Never>?
        private var scanning = false

        func hold(_ key: MacRemoteKey, send: @escaping @MainActor (RemoteCommand) -> Void) {
            guard heldKey == nil else { return }
            heldKey = key
            holdTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                scanning = true
                send(.scanBegin(direction: key == .right ? 1 : -1))
            }
        }

        func release(_ key: MacRemoteKey, send: @MainActor (RemoteCommand) -> Void) {
            holdTask?.cancel()
            holdTask = nil
            heldKey = nil
            if scanning {
                scanning = false
                send(.scanEnd)
            } else {
                send(key == .right ? .skipForward(seconds: 10) : .skipBackward(seconds: 10))
            }
        }
    }
}
#endif

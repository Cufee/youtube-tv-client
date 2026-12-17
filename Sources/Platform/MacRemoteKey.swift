#if os(macOS)
import AppKit

/// Keyboard equivalents for remote buttons.
enum MacRemoteKey: Equatable {
    case up, down, left, right, select, back, playPause

    init?(_ event: NSEvent) {
        switch event.keyCode {
        case 126: self = .up
        case 125: self = .down
        case 123: self = .left
        case 124: self = .right
        case 36, 76: self = .select
        case 53, 51: self = .back
        case 49: self = .playPause
        default: return nil
        }
    }
}
#endif

#if os(tvOS)
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// What the system has focus on, which SwiftUI's focus state only knows for the views bound to it.
@MainActor
enum SystemFocus {
    /// Whether anything in the app's window has focus.
    static var isOnSomething: Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { return false }
        return UIFocusSystem.focusSystem(for: window)?.focusedItem != nil
    }
}

/// Hears the Siri Remote's presses wherever focus is, and when it is nowhere: SwiftUI's own
/// commands reach only a focused view.
@MainActor
enum NextRemotePress {
    enum Press { case left, back, other }

    private static var action: ((Press) -> Bool)?
    private static weak var watcher: PressWatcher?

    /// Offers each press to `action` until it returns true, which ends the listening. The press
    /// still does whatever it does otherwise. Nil stops listening.
    static func onNext(_ action: ((Press) -> Bool)?) {
        self.action = action
        if action != nil { install() }
    }

    private static func report(_ press: Press) {
        if let action, action(press) { self.action = nil }
    }

    private static func install() {
        guard watcher == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { return }
        let watcher = PressWatcher()
        window.addGestureRecognizer(watcher)
        self.watcher = watcher
    }

    /// Never recognizes anything, so every press still goes where it would.
    private final class PressWatcher: UIGestureRecognizer {
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
            for press in presses {
                switch press.type {
                case .leftArrow: NextRemotePress.report(.left)
                case .menu: NextRemotePress.report(.back)
                default: NextRemotePress.report(.other)
                }
            }
            state = .failed
        }
    }
}
#endif

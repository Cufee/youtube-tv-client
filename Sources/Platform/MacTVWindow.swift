#if os(macOS)
import AppKit
import notify

/// Saves playback in both modes. Only a configured launcher needs a borderless window,
/// a shelf feed and bundle-scoped ready/quit notifications.
@MainActor
enum MacTVWindow {
    private static var readyPosted = false

    static func install(appState: AppState) {
        SpatialFocus.shared.install()
        let center = NotificationCenter.default
        let publisher = TopShelfPublisher.shared
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                Task {
                    await appState.savePlaybackPlace()
                    await publisher?.publish(from: appState)
                }
            }
        }
        center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                appState.savePlaybackPlaceBeforeQuitting()
                publisher?.publishNow(from: appState)
            }
        }

        guard let publisher else { return }
        NSApplication.shared.presentationOptions = [.hideDock, .hideMenuBar, .disableAppleMenu, .disableHideApplication]
        NSCursor.hide()
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.didChangeScreenNotification, NSApplication.didBecomeActiveNotification,
                     NSApplication.didChangeScreenParametersNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { configureWindows(bundleID: publisher.bundleID) }
            }
        }
        registerQuit(publisher.bundleID + ".quit")
        publisher.follow(appState)
    }

    /// Register off the main actor so the launcher can request exit even if the UI stalls.
    nonisolated private static func registerQuit(_ name: String) {
        var token: Int32 = 0
        notify_register_dispatch(name, &token, .global()) { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { leaveApp() } }
            exitSoon()
        }
    }

    /// Return to the launcher at the app's root. Standalone windows use normal app controls.
    static func leaveApp() {
        guard TopShelfPublisher.shared != nil else { return }
        NSApplication.shared.terminate(nil)
        exitSoon()
    }

    nonisolated private static func exitSoon() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { exit(0) }
    }

    private static func configureWindows(bundleID: String) {
        guard let frame = NSScreen.main?.frame else { return }
        NSApplication.shared.presentationOptions = [.hideDock, .hideMenuBar, .disableAppleMenu, .disableHideApplication]
        var any = false
        for window in NSApplication.shared.windows where window.isVisible && window.canBecomeMain {
            if window.styleMask != [.borderless] { window.styleMask = [.borderless] }
            window.collectionBehavior = [.fullScreenNone]
            window.hasShadow = false
            window.backgroundColor = .black
            if window.frame != frame { window.setFrame(frame, display: true) }
            any = true
        }
        if any, !readyPosted {
            readyPosted = true
            notify_post(bundleID + ".ready")
        }
    }
}
#endif

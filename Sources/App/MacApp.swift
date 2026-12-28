#if os(macOS)
import AppKit
import SwiftUI
import TVUIKit

@main
@MainActor
final class MacApp: NSObject, NSApplicationDelegate {
    private let appState = AppState()

    static func main() {
        ProfileTrace.startIfRequested()
        let delegate = MacApp()
        NSApplication.shared.delegate = delegate
        withExtendedLifetime(delegate) { NSApplication.shared.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        TVAppWindow.onPhaseChange = { [appState] phase in
            appState.scenePhaseChanged(to: phase)
            guard phase == .background else { return }
            Task {
                await appState.savePlaybackPlace()
                await TopShelfPublisher.shared?.publish(from: appState)
            }
        }
        TVAppWindow.open { MainTabView(appState: appState) }
        TopShelfPublisher.shared?.follow(appState)
        Task { await appState.bootstrap() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // The open player takes the link's video itself. Anything else open would stay above the player.
        if appState.presentedVideo == nil { TVAppWindow.dismissPresentations() }
        urls.forEach(appState.open)
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState.savePlaybackPlaceBeforeQuitting()
        TopShelfPublisher.shared?.publishNow(from: appState)
    }
}
#endif

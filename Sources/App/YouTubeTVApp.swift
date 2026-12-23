import SwiftUI

@main
struct YouTubeTVApp: App {
    @State private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase

    init() {
        FrameTrace.startIfRequested()
        ProfileTrace.startIfRequested()
        let appState = AppState()
        _appState = State(initialValue: appState)
        #if os(macOS)
        MacTVWindow.install(appState: appState)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            MainTabView(appState: appState)
                .preferredColorScheme(.dark)
                .background(Theme.canvas.ignoresSafeArea())
                .task {
                    await appState.bootstrap()
                }
                // `youtubetv://` links, also the one a launch carries.
                .onOpenURL { appState.open($0) }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { appState.appBecameActive() }
                    if phase == .background {
                        appState.discardPlaybackPreparation()
                        appState.debugLog.flushBeforeSuspension()
                    }
                }
                #if os(macOS)
                // The one window takes every link; without this each would open another window.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                #endif
        }
    }
}

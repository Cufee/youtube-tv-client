import SwiftUI

#if os(tvOS)
@main
struct YouTubeTVApp: App {
    @State private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase

    init() {
        FrameTrace.startIfRequested()
        ProfileTrace.startIfRequested()
        _appState = State(initialValue: AppState())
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
                .onChange(of: scenePhase) { _, phase in appState.scenePhaseChanged(to: phase) }
        }
    }
}
#endif

extension AppState {
    func scenePhaseChanged(to phase: ScenePhase) {
        if phase == .active { appBecameActive() }
        if phase == .background {
            discardPlaybackPreparation()
            debugLog.flushBeforeSuspension()
        }
    }
}

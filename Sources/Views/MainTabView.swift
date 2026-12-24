import SwiftUI
import TVUIKit
#if os(tvOS)
import UIKit
#endif

enum MainTab: String, CaseIterable, Hashable, Identifiable {
    case home
    /// The recommendations feed, as its own section while Home opens Library or a playlist.
    case recommended
    case subscriptions
    case library
    case history
    case settings
    case search

    var id: String { rawValue }

    private var role: TVNavRole {
        switch self {
        case .home: .home
        case .recommended, .subscriptions: .browse
        case .library, .history: .personal
        case .settings: .settings
        case .search: .search
        }
    }

    /// The outline glyph; the current tab shows its filled variant.
    var systemImage: String {
        switch self {
        case .home: return "house"
        case .recommended: return "sparkles.tv"
        case .subscriptions: return "rectangle.stack"
        case .library: return "play.square.stack"
        case .history: return "clock.arrow.circlepath"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape"
        }
    }

    func title(homeDestination: HomeDestination) -> String {
        switch self {
        case .home: return homeDestination.displayTitle
        case .recommended: return "Recommended"
        case .subscriptions: return "Subscriptions"
        case .library: return "Library"
        case .history: return "History"
        case .search: return "Search"
        case .settings: return "Settings"
        }
    }

    /// The rail's sections, without the one Home already shows: the default Home is the
    /// recommendations feed, and Library as Home is the Library section.
    static func visible(for homeDestination: HomeDestination) -> [MainTab] {
        let ordered = allCases.tvNavOrdered(by: \.role)
        switch homeDestination {
        case .defaultHome: return ordered.filter { $0 != .recommended }
        case .library: return ordered.filter { $0 != .library }
        case .playlist: return ordered
        }
    }
}

/// The app's shell. Pages fill the screen; the navigation rail floats over them and looks like the
/// system sidebar: at rest a glass pill at the top-left names the current section, and while the
/// rail has focus a glass panel lists every section over the dimmed page. The page never moves.
///
/// It is a custom rail, not `TabView(.sidebarAdaptable)`: that one opens over the feed at launch and
/// loses focus on a page that is still loading, so the next Back quits the app.
struct MainTabView: View {
    @Bindable var appState: AppState
    @State private var selectedTab: MainTab = .home
    @FocusState private var focusedRailTab: MainTab?
    /// The page control that has focus, by identifier, for those bound to it, and the control
    /// Right from the rail returns to (see `PageFocusModel`).
    @FocusState private var pageFocus: String?
    @State private var focusModel = PageFocusModel()
    /// The pushed page now showing, if any, and how to pop it.
    @State private var pushedPage: (id: UUID, dismiss: DismissAction, isSettings: Bool)?
    /// A Back-opened rail closes before the next Back can leave the bare root.
    @State private var railOpenedByBack = false
    @State private var openRailCameFromBack = false
    /// Whether Back on the open rail has a control of the page to return to: the one it was opened
    /// from, when the page names it (see `PageFocusModel`), or else the root's fallback, such as
    /// Search's first control under the keyboard. Without one, as over a section selected on the
    /// rail, Back still closes the rail, onto whatever the page focuses first (see
    /// `closeRailOntoPage`).
    @State private var railReturnsToPage = false
    /// True from the Back that closes the rail onto the page's fallback control until the rail
    /// has closed or kept focus.
    @State private var returningToFallback = false
    /// The current section root's `PageFallbackFocusKey`.
    @State private var pageFallback: String?
    /// Bumped to rebuild the current section, which selecting it again does.
    @State private var reloadCount = 0
    /// The section that selecting it again is reloading, while it does.
    @State private var reloadingTab: MainTab?
    /// True at launch, and while the player a link opened (see `AppState.open`) is up and after
    /// it closes, until the page has focus (see `yieldRailToPage`): the rail takes no focus then.
    /// Only on tvOS, which gives focus to the rail whatever the page has to focus; macOS gives
    /// it to nothing.
    @State private var railYieldsFocus = Self.railYieldsAtLaunch
    @State private var didYieldAtLaunch = false
    #if os(tvOS)
    @State private var movedFocusSinceLaunch = false
    private static let railYieldsAtLaunch = true
    #else
    private static let railYieldsAtLaunch = false
    #endif
    /// Counts the rail's openings, so Back's fallback acts only on the opening it was pressed on.
    /// A section chosen on the rail counts as one: a Back pressed just before it must not then
    /// close the rail over the new section.
    @State private var railOpenings = 0
    /// Whether the rail is drawn open: while one of its rows has focus.
    @State private var railDrawnOpen = false
    /// The open rail is as wide as its longest name needs, so it grows with the text size.
    @ScaledMetric(relativeTo: .body) private var railPanelWidth = Theme.railPanelWidth
    @Namespace private var mainNamespace
    @Environment(\.resetFocus) private var resetFocus

    private var isRailExpanded: Bool {
        focusedRailTab != nil
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            NavigationStack {
                tabRoot(selectedTab)
                    // Back at a page's root returns to the rail (pushed screens still pop first),
                    // so a destination never strands the remote inside its content.
                    .onExitCommand(perform: focusModel.backLeavesFrom != nil ? nil : {
                        railOpenedByBack = true
                        focusedRailTab = selectedTab
                    })
                    .onPreferenceChange(PageFallbackFocusKey.self) { id in
                        Task { @MainActor in pageFallback = id }
                    }
            }
            .id("\(selectedTab.rawValue)-\(reloadCount)")
            .environment(\.pageFocus, $pageFocus)
            .environment(\.pageFocusModel, focusModel)
            .environment(\.pageReturnFocus, isRailExpanded ? focusModel.returnFocus : nil)
            .environment(\.railHasFocus, isRailExpanded)
            .environment(\.railEntersPageAtTop, isRailExpanded && focusModel.returnFocus == nil && !returningToFallback)
            .environment(\.channelResolver, { [appState] in await appState.channel(for: $0) })
            .environment(\.videoCardState, appState)
            .environment(\.pushedPageRegistrar, PushedPageRegistrar(
                show: { id, dismiss, isSettings in pushedPage = (id, dismiss, isSettings) },
                hide: { id in if pushedPage?.id == id { pushedPage = nil } }
            ))
            // The page is one focus target from the rail; without it Right never left the rail
            // for any page switched to after launch.
            .focusSection()
            // Entering it from the rail lands on the control focus left it from, when the page
            // still has that control; otherwise on whatever the system picks.
            .defaultFocus($pageFocus, focusModel.returnFocus, priority: .userInitiated)
            .prefersDefaultFocus(true, in: mainNamespace)

            // The system sidebar dims the page behind its panel by about 40%.
            Color.black
                .opacity(railDrawnOpen ? 0.4 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            rail
        }
        .background(Theme.canvas.ignoresSafeArea())
        .alert(item: $appState.videoActionError) { error in
            Alert(title: Text(error.rawValue), dismissButton: .default(Text("OK")))
        }
        .focusScope(mainNamespace)
        .animation(.easeOut(duration: 0.18), value: railDrawnOpen)
        .onChange(of: pageFocus) { old, new in
            if let old { focusModel.didBlur(old) }
            if let new { focusModel.didFocus(new) }
        }
        .onChange(of: isRailExpanded) { _, expanded in
            railDrawnOpen = expanded
            focusModel.railHasFocus = expanded
            returningToFallback = false
            if expanded {
                railOpenings += 1
                focusModel.railOpened()
                railReturnsToPage = focusModel.returnFocus != nil || (pushedPage == nil && pageFallback != nil)
                // Bound now, so Back can focus it at once.
                if focusModel.returnFocus == nil, pushedPage == nil, let pageFallback { focusModel.request(pageFallback) }
                openRailCameFromBack = railOpenedByBack
                railOpenedByBack = false
            } else {
                railReturnsToPage = false
            }
        }
        .onChange(of: selectedTab) { _, _ in
            pageFallback = nil
            focusModel.reset()
            pushedPage = nil
        }
        .onChange(of: appState.accountGeneration) { _, _ in
            // Discard the last viewer's cards and playlists, but keep the sign-in page open.
            guard pushedPage?.isSettings != true else { return }
            resetTabNavigation()
            #if os(tvOS)
            if !isRailExpanded { yieldRailToPage() }
            #endif
        }
        .onChange(of: appState.homeRequests) { _, _ in
            // A link from outside plays over Home's root, so Back from its player lands there.
            if selectedTab != .home {
                selectedTab = .home
            } else if pushedPage != nil {
                resetTabNavigation()
            }
        }
        .onChange(of: appState.activeVideo?.id) { old, new in
            // The player a link opened closes over a Home where nothing had focus before it,
            // and tvOS would give focus to the rail.
            #if os(tvOS)
            if let new {
                endRailYield()
                railYieldsFocus = new == appState.linkedVideoID
            } else if railYieldsFocus {
                yieldRailToPage()
            }
            #endif
        }
        #if os(tvOS)
        .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
            // Installing Home and replacing its placeholders both move focus
            // without a direction. Neither is a choice made with the remote.
            guard !movedFocusSinceLaunch,
                  let update = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
                  !update.focusHeading.isEmpty else { return }
            movedFocusSinceLaunch = true
        }
        .onAppear {
            // At launch too: tvOS starts focus on the rail, whatever the page has to focus.
            guard !didYieldAtLaunch else { return }
            didYieldAtLaunch = true
            yieldRailToPage()
        }
        #endif
        .modifier(PlayerCover(appState: appState))
    }

    #if os(tvOS)
    /// Keeps focus off the rail so that it starts in the page: with the rail out of reach, the
    /// system gives focus to the page's first control. The rail takes focus again the moment a
    /// page control has it. Nothing here waits on a clock, and no press is lost: until the page
    /// has focus, Left or Back still reaches the rail.
    private func yieldRailToPage() {
        railYieldsFocus = true
        focusModel.onNextFocus = { endRailYield() }
        NextRemotePress.onNext { press in
            guard press == .left || press == .back else { return false }
            endRailYield(focusingRail: true)
            return true
        }
    }

    /// The rail can take focus again, and takes it now when asked to and nothing in the page has it.
    private func endRailYield(focusingRail: Bool = false) {
        focusModel.onNextFocus = nil
        NextRemotePress.onNext(nil)
        railYieldsFocus = false
        if focusingRail, focusModel.focused == nil, focusedRailTab == nil { focusedRailTab = selectedTab }
    }
    #endif

    private var rail: some View {
        // The rail's focus section is a strip down the leading safe area, full height, so Left from
        // any row reaches it. It ends well short of the page's first column: a focused card grows
        // 20 pt towards it, and focus cannot move Left into a section the focused item overlaps.
        // The pill and the panel are drawn out of the strip, over the page.
        Color.clear
            .frame(width: RailRowStyle.tileWidth)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    RailPill(
                        icon: selectedTab.systemImage,
                        title: selectedTab.title(homeDestination: appState.homeDestination)
                    )
                    .padding(.top, Theme.railPillTop - Theme.railInset)
                    .opacity(railDrawnOpen ? 0 : 1)

                    railPanel
                }
                .fixedSize()
                .padding(.top, Theme.railInset)
            }
            .padding(.leading, Theme.railInset)
            .focusSection()
            .spatialFocusEnteredFromRight()
            // Left or Back from a page lands on its own rail item, not whichever item is nearest.
            .defaultFocus($focusedRailTab, selectedTab, priority: .userInitiated)
            #if os(tvOS)
            .onExitCommand { closeRail() }
            #else
            .onExitCommand(perform: pushedPage == nil && !railReturnsToPage ? nil : { closeRail() })
            #endif
            .disabled(railYieldsFocus)
            .ignoresSafeArea()
    }

    /// Back on the rail: focus returns to the page control it was opened from. Where it cannot
    /// (the control is gone, the page did not name it, or the section was selected on the rail
    /// and has not had focus yet), the page takes focus where it does when it opens. Nothing is
    /// popped: Back on the rail closes the rail.
    private func closeRail() {
        let pushed = pushedPage
        let opening = railOpenings
        let target = focusModel.returnFocus ?? (pushed == nil ? pageFallback : nil)
        #if os(tvOS)
        // `railReturnsToPage` is false for a section selected on the rail: Search then opens on
        // its keyboard, not on the fallback under it that a rail opened from Search returns to.
        guard railReturnsToPage, target != nil else {
            closeRailOntoPage()
            return
        }
        #endif
        if openRailCameFromBack, pushed == nil { focusModel.backWillLeave(from: target) }
        // A fallback that came after the rail opened is not bound yet.
        if focusModel.returnFocus == nil, let target { focusModel.request(target) }
        if let returnFocus = focusModel.returnFocus {
            pageFocus = returnFocus
            focusModel.requestReturn()
        } else if let target {
            // A page that kept its controls out of the rail's reach (see `railEntersPageAtTop`)
            // gives them back first, and the fallback takes focus in the update after.
            returningToFallback = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                guard focusedRailTab != nil, railOpenings == opening else { return }
                pageFocus = target
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard focusedRailTab != nil, railOpenings == opening else { return }
            returningToFallback = false
            #if os(tvOS)
            // The control is gone, as a loading placeholder is once its list has arrived under
            // the open rail. It is forgotten, and the page takes focus where it does when it opens.
            focusModel.forgetReturn()
            pageFocus = nil
            closeRailOntoPage()
            #else
            if let pushed, pushedPage?.id == pushed.id {
                pushed.dismiss()
            } else if pushed == nil {
                railReturnsToPage = false
                focusModel.backWillLeave(from: nil)
            }
            #endif
        }
    }

    /// Select on a row, or Right on another section's row, opens its section (Select on the
    /// section showing reloads it), closes the rail and puts focus in the page, on its first
    /// control or its loading placeholder, as Back on a rail over a new section does.
    private func openFromRail(_ tab: MainTab) {
        railReturnsToPage = false
        openRailCameFromBack = false
        railOpenings += 1
        if tab == selectedTab { reloadSelectedTab() } else { selectedTab = tab }
        #if os(tvOS)
        // Once the section's root is in place.
        Task { @MainActor in closeRailOntoPage() }
        #endif
    }

    #if os(tvOS)
    /// Back on the rail over a page with no control to return to, as after a section was selected
    /// on the rail: the rail gives up focus, and the page takes it where it does when it opens,
    /// on its first control or its loading placeholder. A page that turns out to have nothing to
    /// focus leaves focus on the rail.
    private func closeRailOntoPage() {
        let opening = railOpenings
        yieldRailToPage()
        // Focus does not leave a control for being disabled; the system is asked to place it anew.
        resetFocus(in: mainNamespace)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            // Still yielding: no control the page names took focus.
            guard railYieldsFocus, railOpenings == opening else { return }
            // One it does not name did, such as the search keyboard: the rail is back in reach
            // of Left from there, and takes no focus of its own accord.
            endRailYield(focusingRail: !SystemFocus.isOnSomething)
        }
    }
    #endif

    private func resetTabNavigation() {
        focusModel.reset()
        pushedPage = nil
        reloadCount += 1
    }

    /// Selecting the section already showing starts it over: its pushed pages close, its root is
    /// rebuilt at the top, and its content reloads. Selecting it again while it reloads does
    /// nothing more.
    private func reloadSelectedTab() {
        let tab = selectedTab
        guard reloadingTab != tab else { return }
        resetTabNavigation()
        reloadingTab = tab
        Task { @MainActor in
            switch tab {
            case .home:
                switch appState.homeDestination {
                case .defaultHome: await appState.refreshAllShelves(forceRefresh: true)
                case .library: await appState.refreshAllShelves()
                case .playlist(let id, _): await appState.loadCustomHomePlaylist(id: id)
                }
            case .recommended:
                await appState.refreshAllShelves(forceRefresh: true)
            case .subscriptions, .library:
                await appState.refreshAllShelves()
            case .history:
                // The rebuilt page asks for its list, too, and joins this load.
                await appState.refreshWatchHistory()
            case .search:
                appState.searchCatalog.search(using: appState.publicBrowseClient, visible: appState.filterVideos)
            case .settings:
                break
            }
            if reloadingTab == tab { reloadingTab = nil }
        }
    }

    /// The panel's rows are always there for focus to land on; the panel itself only shows while
    /// one of them has focus.
    private var railPanel: some View {
        VStack(alignment: .leading, spacing: Theme.railRowGap) {
            HStack(spacing: 16) {
                BrandMark()
                    .frame(height: 38)
                BrandWordmark(size: 29)
            }
            .padding(.leading, Theme.railPanelPadding + 20)
            .frame(height: Theme.railRowHeight)
            .opacity(railDrawnOpen ? 1 : 0)

            ForEach(MainTab.visible(for: appState.homeDestination)) { tab in
                Button {
                    openFromRail(tab)
                } label: {
                    // The button is a narrow tile on the panel's leading edge, inside the rail's
                    // focus strip; its row is drawn from there across the panel.
                    Color.clear
                        .frame(width: RailRowStyle.tileWidth, height: Theme.railRowHeight)
                }
                .buttonStyle(RailRowStyle(
                    icon: tab.systemImage,
                    title: tab.title(homeDestination: appState.homeDestination),
                    isSelected: selectedTab == tab,
                    isExpanded: railDrawnOpen,
                    panelWidth: railPanelWidth,
                    isFocused: focusedRailTab == tab
                ))
                .remoteFocused($focusedRailTab, equals: tab)
                // Right on a section that is not the one showing opens it, as Select does. It used
                // to go back to the page that was showing, as if nothing had been chosen.
                .onMoveCommand { direction in
                    guard direction == .right, tab != selectedTab else { return }
                    openFromRail(tab)
                }
                .accessibilityLabel(tab.title(homeDestination: appState.homeDestination))
                .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
                .accessibilityIdentifier("rail_\(tab.rawValue)")
            }
        }
        .padding(.vertical, Theme.railPanelPadding)
        .frame(width: railPanelWidth, alignment: .leading)
        .background {
            // System Liquid Glass; it turns opaque with Reduce Transparency.
            Color.clear
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 40, style: .continuous))
                .opacity(railDrawnOpen ? 1 : 0)
        }
    }

    @ViewBuilder
    private func tabRoot(_ tab: MainTab) -> some View {
        switch tab {
        case .home:
            HomeRootView(appState: appState)
                #if os(tvOS)
                .environment(\.preparesFocusedCards, movedFocusSinceLaunch ||
                             appState.activeAccount == nil || appState.homeDestination != .defaultHome)
                #endif
        case .recommended: HomeView(appState: appState)
        case .subscriptions: SubscriptionsView(appState: appState)
        case .library: LibraryView(appState: appState)
        case .history: HistoryView(appState: appState)
        case .search: SearchView(appState: appState)
        case .settings: SettingsView(appState: appState)
        }
    }
}

/// The collapsed rail: the current section's icon and name on a glass pill, as the system sidebar
/// shows when it is closed. The chevron says the sections are to the left.
private struct RailPill: View {
    let icon: String
    let title: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "chevron.left")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Theme.textSecondary)
            Image(systemName: icon)
                .symbolVariant(.fill)
                .font(.caption.weight(.semibold))
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 22)
        .frame(height: Theme.railPillHeight)
        .frame(maxWidth: 420, alignment: .leading)
        .fixedSize()
        .glassEffect(.regular, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isStaticText)
    }
}

/// A row of the open rail. Focused: an opaque white capsule, slightly larger, with a shadow.
/// Current section without focus: a quiet translucent capsule and a filled glyph. Others: label only.
private struct RailRowStyle: ButtonStyle {
    static let tileWidth: CGFloat = 19

    let icon: String
    let title: String
    let isSelected: Bool
    let isExpanded: Bool
    let panelWidth: CGFloat
    /// Whether the row is drawn focused: it is also while focus is away from it for a moment
    /// (see `MainTabView.railDrawnOpen`), which the button's own focus cannot tell.
    let isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
        let foreground = isFocused ? Color.black : (isSelected ? Color.white : Color.white.opacity(0.78))
        configuration.label
            .overlay(alignment: .leading) {
                HStack(spacing: 18) {
                    Image(systemName: icon)
                        .symbolVariant(isSelected ? .fill : .none)
                        .font(.body.weight(.medium))
                        .frame(width: 44)
                    Text(title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(foreground)
                .padding(.leading, 16)
                .frame(
                    width: panelWidth - 2 * Theme.railPanelPadding,
                    height: Theme.railRowHeight,
                    alignment: .leading
                )
                .background {
                    Capsule()
                        .fill(isFocused ? Color.white : Color.white.opacity(isSelected ? 0.16 : 0))
                        .shadow(color: .black.opacity(isFocused ? 0.4 : 0), radius: 14, y: 8)
                }
                .fixedSize()
                .padding(.leading, Theme.railPanelPadding)
                .opacity(isExpanded ? 1 : 0)
            }
            .animation(TVStyle.focusSpring, value: isFocused)
    }
}

/// The player over the shell. It reads the playing video on its own, so starting or ending
/// playback does not update the shell and, with it, the page under the player.
private struct PlayerCover: ViewModifier {
    let appState: AppState

    // Switching queue items must not dismiss and re-present the remote's focus host.
    private struct Presentation: Identifiable {
        let video: YouTubeVideo
        var id: String { "player" }
    }

    func body(content: Content) -> some View {
        let presentation = Binding(
            get: { appState.presentedVideo.map(Presentation.init) },
            set: { if $0 == nil, appState.activeVideo != nil { appState.exitPlayback() } }
        )
        content.platformFullScreenCover(item: presentation) { item in
            PlayerView(appState: appState, video: item.video)
        }
        .transaction(value: presentation.wrappedValue != nil) { transaction in
            if presentation.wrappedValue != nil { transaction.disablesAnimations = true }
        }
    }
}

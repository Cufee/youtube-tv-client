import SwiftUI
import TVUIKit
import YouTubeTVKit

// MARK: - Settings (the tvOS Settings layout: system grouped list beside what the focused row does)

/// A settings screen laid out like tvOS Settings: a system grouped list on the trailing half and,
/// beside it, an explanation of the focused row. Rows keep the system's fonts, focus, and materials.
///
/// The page's name stands at the top of the leading half, never over the list, so rows cannot scroll
/// through it. The root page passes no title: the rail's pill already says "Settings".
struct SettingsPage<Aside: View, Rows: View>: View {
    var title: String? = nil
    @ViewBuilder var aside: Aside
    @ViewBuilder var rows: Rows

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 44) {
                if let title {
                    Text(title)
                        .font(Theme.pageTitle)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                }
                aside
            }
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity, alignment: .top)
            .padding(.top, Theme.pageTop)
            .padding(.horizontal, 40)

            TVList { rows }
            // The system list's width: rows end on the trailing safe-area edge.
            .frame(width: 780)
            // The focused row grows past the list's edges, which would cut its leading end flat.
            .scrollClipDisabled()
            .contentMargins(.top, Theme.pageTop, for: .scrollContent)
            // Its rows keep the focus binding they had before `PageFocusModel`. On a pushed page
            // they take focus only through the list's own (`listReturnsFocus()`).
            .sharesPageFocus()
        }
        // Only the root page has no title of its own; every titled page is a pushed one.
        .modifier(PushedSettingsPage(isPushed: title != nil))
    }
}

private struct PushedSettingsPage: ViewModifier {
    let isPushed: Bool

    func body(content: Content) -> some View {
        if isPushed {
            content
                .reportsPushedPage(isSettings: true)
                .listReturnsFocus()
        } else {
            content
        }
    }
}

/// The side of a settings screen: a symbol or the brand mark, a headline, and a few lines of help.
struct SettingsAside<Icon: View>: View {
    let headline: String
    let detail: String
    @ViewBuilder var icon: Icon

    var body: some View {
        VStack(spacing: 28) {
            icon
            VStack(spacing: 12) {
                Text(headline)
                    .font(.tv(.headline))
                Text(detail)
                    .font(.tv(.body))
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .animation(.easeOut(duration: 0.15), value: headline)
        }
        .accessibilityElement(children: .combine)
    }
}

struct SettingsSymbol: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 120, weight: .light))
            .foregroundStyle(.secondary)
            .frame(height: 160)
            .accessibilityHidden(true)
    }
}

extension SettingsAside where Icon == SettingsSymbol {
    init(symbol: String, headline: String, detail: String) {
        self.init(headline: headline, detail: detail) {
            SettingsSymbol(name: symbol)
        }
    }
}

/// A QR code with, directly under it, where to go and the code to type there, for sign-in and
/// phone pairing.
struct SettingsCodeAside: View {
    let payload: String
    /// What to do on the other device, ending just before the address.
    let instruction: String
    /// The address as a person would type it.
    let address: String
    let code: String
    let codeIdentifier: String
    var status: String? = nil

    var body: some View {
        VStack(spacing: 24) {
            QRCodeView(payload: payload, size: 260)
            VStack(spacing: 6) {
                Text(instruction)
                    .font(.tv(.body))
                    .foregroundStyle(.secondary)
                Text(address)
                    .font(.tv(.headline))
                Text("and enter")
                    .font(.tv(.body))
                    .foregroundStyle(.secondary)
                Text(code)
                    .font(.system(size: 64, weight: .bold).monospaced())
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .accessibilityIdentifier(codeIdentifier)
            }
            .multilineTextAlignment(.center)
            if let status {
                Text(status)
                    .font(.tv(.body))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A list row that can be the chosen one: its checkmark stands right before its name, where the
/// eye already is, and rows without one keep the same indent.
struct CheckmarkRowLabel: View {
    let title: String
    var subtitle: String? = nil
    let isChosen: Bool
    var chosenLabel: String = "Selected"

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "checkmark")
                .font(.tv(.body).weight(.semibold))
                .opacity(isChosen ? 1 : 0)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.tv(.caption1))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isChosen ? chosenLabel : "")
    }
}

struct SettingsView: View {
    @Bindable var appState: AppState
    @FocusState private var focusedRow: Row?
    /// The row last focused, so its explanation stays up while focus is on the rail.
    @State private var describedRow: Row = .account

    enum Row: Hashable {
        case account, home, hideShorts, hideLive, hideMovies, sponsorBlock, sponsorBlockCategories, autoplay, stillWatching, allowHDR, levelVolume, tvCode, diagnostics
    }

    var body: some View {
        SettingsPage {
            SettingsAside(headline: headline(for: describedRow), detail: detail(for: describedRow)) {
                BrandMark()
                    .frame(height: 150)
                    .padding(.bottom, 12)
            }
        } rows: {
            Section {
                PageLink {
                    AccountSignInView(appState: appState)
                } label: {
                    LabeledContent("Account", value: appState.activeAccount?.name ?? "Not Signed In")
                }
                .tvFocused($focusedRow, equals: .account)
                .pageItem("settings_account")
                .tvListChevron()

                PageLink {
                    HomePagePickerView(appState: appState)
                } label: {
                    LabeledContent("Home Opens", value: appState.homeDestination.displayTitle)
                }
                .tvFocused($focusedRow, equals: .home)
                .pageItem("settings_home_page")
                .tvListChevron()
            }

            // Each switch carries a glyph beside its name that changes with it, so its state does
            // not rest only on the On/Off at the far end of the row. The two glyphs differ in
            // height, so the row is laid out for both and keeps its own.
            Section("Content Filters") {
                Toggle(isOn: Binding(
                    get: { appState.hideShorts },
                    set: { appState.setHideShorts($0) }
                )) {
                    Label {
                        Text("Hide Shorts")
                    } icon: {
                        SettingGlyph(on: "eye.slash.fill", off: "eye", isOn: appState.hideShorts)
                    }
                }
                .tvFocused($focusedRow, equals: .hideShorts)
                .tvListCompactToggle()
                .pageItem("settings_toggle_hide_shorts")

                Toggle(isOn: Binding(
                    get: { appState.hideLiveContent },
                    set: { appState.setHideLiveContent($0) }
                )) {
                    Label {
                        Text("Hide Live")
                    } icon: {
                        SettingGlyph(on: "eye.slash.fill", off: "eye", isOn: appState.hideLiveContent)
                    }
                }
                .tvFocused($focusedRow, equals: .hideLive)
                .tvListCompactToggle()
                .pageItem("settings_toggle_hide_live")

                Toggle(isOn: Binding(
                    get: { appState.hideMovies },
                    set: { appState.setHideMovies($0) }
                )) {
                    Label {
                        Text("Hide Movies")
                    } icon: {
                        SettingGlyph(on: "eye.slash.fill", off: "eye", isOn: appState.hideMovies)
                    }
                }
                .tvFocused($focusedRow, equals: .hideMovies)
                .tvListCompactToggle()
                .pageItem("settings_toggle_hide_movies")
            }

            Section("SponsorBlock") {
                Toggle(isOn: Binding(
                    get: { appState.sponsorBlockEnabled },
                    set: { appState.setSponsorBlockEnabled($0) }
                )) {
                    Label {
                        Text("Skip Sponsored Segments")
                    } icon: {
                        // Off is an outline and dimmer, so the two states differ in more than fill.
                        Image(systemName: appState.sponsorBlockEnabled ? "forward.end.fill" : "forward.end")
                            .opacity(appState.sponsorBlockEnabled ? 1 : 0.5)
                    }
                }
                .tvFocused($focusedRow, equals: .sponsorBlock)
                .tvListCompactToggle()
                .pageItem("settings_toggle_sponsorblock")

                PageLink {
                    SponsorBlockSettingsView(appState: appState)
                } label: {
                    LabeledContent(
                        "Categories",
                        value: "\(appState.sponsorBlockCategories.count) of \(SponsorBlockCategory.allCases.count)"
                    )
                }
                .tvFocused($focusedRow, equals: .sponsorBlockCategories)
                .pageItem("settings_sponsorblock_categories")
                .tvListChevron()
            }

            Section("Playback & Remote") {
                Toggle(isOn: Binding(
                    get: { appState.autoplayQueue },
                    set: { appState.setAutoplayQueue($0) }
                )) {
                    Label {
                        Text("Autoplay Next Video")
                    } icon: {
                        SettingGlyph(on: "play.circle.fill", off: "play.circle", isOn: appState.autoplayQueue)
                    }
                }
                .tvFocused($focusedRow, equals: .autoplay)
                .tvListCompactToggle()
                .pageItem("settings_toggle_autoplay")

                PageLink {
                    StillWatchingPicker(appState: appState)
                } label: {
                    LabeledContent("Ask “Still Watching?” after", value: appState.stillWatchingLimit.title)
                }
                .tvFocused($focusedRow, equals: .stillWatching)
                .pageItem("settings_still_watching")
                .tvListChevron()

                PageLink {
                    HDRPicker(appState: appState)
                } label: {
                    LabeledContent("HDR", value: appState.hdrPreference.rawValue)
                }
                .tvFocused($focusedRow, equals: .allowHDR)
                .pageItem("settings_hdr")
                .tvListChevron()

                Toggle(isOn: Binding(
                    get: { appState.levelsVolume },
                    set: { appState.setLevelsVolume($0) }
                )) {
                    Label {
                        Text("Level Volume")
                    } icon: {
                        SettingGlyph(on: "speaker.wave.2.fill", off: "speaker.wave.2", isOn: appState.levelsVolume)
                    }
                }
                .tvFocused($focusedRow, equals: .levelVolume)
                .tvListCompactToggle()
                .pageItem("settings_toggle_level_volume")

                PageLink {
                    TVRemotePairingView(appState: appState)
                } label: {
                    LabeledContent("Phone as Remote", value: appState.loungeState.settingsLabel)
                }
                .tvFocused($focusedRow, equals: .tvCode)
                .pageItem("settings_tv_remote")
                .tvListChevron()

                PageLink {
                    DiagnosticsView(appState: appState)
                } label: {
                    Text("Diagnostics")
                }
                .tvFocused($focusedRow, equals: .diagnostics)
                .pageItem("settings_diagnostics")
                .tvListChevron()
            }
        }
        // Right from the rail enters a fresh page at the top of the list, not at whichever row is
        // level with it, and after that at the row focus left from.
        .pageEntryFocus("settings_account")
        .onChange(of: focusedRow) { _, row in
            if let row { describedRow = row }
        }
    }

    private func headline(for row: Row) -> String {
        switch row {
        case .account: return appState.activeAccount?.name ?? "YouTube Account"
        case .home: return "Home Opens \(appState.homeDestination.displayTitle)"
        case .hideShorts: return appState.hideShorts ? "Shorts Are Hidden" : "Shorts Are Shown"
        case .hideLive: return appState.hideLiveContent ? "Live Is Hidden" : "Live Is Shown"
        case .hideMovies: return appState.hideMovies ? "Movies Are Hidden" : "Movies Are Shown"
        case .sponsorBlock: return appState.sponsorBlockEnabled ? "Sponsored Segments Are Skipped" : "Sponsored Segments Play"
        case .sponsorBlockCategories: return "SponsorBlock Categories"
        case .autoplay: return appState.autoplayQueue ? "Autoplay Is On" : "Autoplay Is Off"
        case .stillWatching: return "Still Watching?"
        case .allowHDR: return "High Dynamic Range"
        case .levelVolume: return appState.levelsVolume ? "Volume Is Level" : "Volume Is Original"
        case .tvCode: return "Phone as Remote"
        case .diagnostics: return "Diagnostics"
        }
    }

    private func detail(for row: Row) -> String {
        switch row {
        case .account:
            if let account = appState.activeAccount {
                return [account.email, "Switch accounts or sign out.", appState.watchHistoryReportLine]
                    .compactMap { $0 }.joined(separator: "\n")
            }
            return "Sign-in is optional. It adds your subscriptions, playlists, and Liked Videos.\n\(appState.watchHistoryReportLine)"
        case .home:
            return "Choose what the Home tab opens: the YouTube feed, your Library, or one of your playlists."
        case .hideShorts:
            return "Leaves Shorts out of Home, Search, channels, and Subscriptions."
        case .hideLive:
            return "Leaves out live streams, upcoming premieres, and the Live topic."
        case .hideMovies:
            return "Hides movies in Recommended. Scanline always hides paid offers and members-only videos you can’t watch."
        case .sponsorBlock:
            return "Jumps past sponsor reads during playback, using the community’s SponsorBlock list."
        case .sponsorBlockCategories:
            return "Choose which kinds of segments are skipped."
        case .autoplay:
            return appState.autoplayQueue
                ? "The next video in the queue starts after a five-second countdown."
                : "Playback stops when the video ends. You can still choose another video from the queue."
        case .stillWatching:
            return StillWatchingPicker.detail
        case .allowHDR: return HDRPicker.detail
        case .levelVolume:
            return "Plays every video at a similar volume, without changing its dynamics."
        case .tvCode:
            return "Use the YouTube app on a phone to pick videos and control playback here. Pairing does not sign you in."
        case .diagnostics:
            return "Start-up and playback timings, recent errors, and the image cache."
        }
    }
}

private struct HDRPicker: View {
    let appState: AppState
    @FocusState private var focusedMode: HDRPreference?
    static let detail = "Auto uses HDR when the display reports HDR output before playback. Otherwise it uses SDR. On allows HDR when available. Off uses only SDR."

    var body: some View {
        SettingsPage(title: "HDR") {
            SettingsAside(symbol: "sun.max", headline: "High Dynamic Range", detail: Self.detail)
        } rows: {
            Section {
                ForEach(HDRPreference.allCases, id: \.self) { mode in
                    Button { appState.setHDRPreference(mode) } label: {
                        CheckmarkRowLabel(title: mode.rawValue, isChosen: mode == appState.hdrPreference)
                    }
                    .tvFocused($focusedMode, equals: mode)
                    .pageItem("hdr_\(mode.rawValue)")
                    .tvDefaultFocus(mode == appState.hdrPreference)
                }
            }
        }
        .systemDefaultFocus($focusedMode, appState.hdrPreference)
    }
}

private struct StillWatchingPicker: View {
    let appState: AppState
    @FocusState private var focusedLimit: StillWatchingLimit?
    static let detail = "With Autoplay on, you’ll be asked whether to keep watching after this many videos play in a row without a remote press. Using the remote resets the count."

    var body: some View {
        SettingsPage(title: "Still Watching?") {
            SettingsAside(symbol: "play.circle", headline: "Ask after", detail: Self.detail)
        } rows: {
            Section {
                ForEach(StillWatchingLimit.allCases, id: \.self) { limit in
                    Button { appState.setStillWatchingLimit(limit) } label: {
                        CheckmarkRowLabel(title: limit.title, isChosen: limit == appState.stillWatchingLimit)
                    }
                    .tvFocused($focusedLimit, equals: limit)
                    .pageItem("still_watching_\(limit.rawValue)")
                    .tvDefaultFocus(limit == appState.stillWatchingLimit)
                }
            }
        }
        .systemDefaultFocus($focusedLimit, appState.stillWatchingLimit)
    }
}

private extension LoungeConnectionState {
    /// The row's value: a state, never a raw error (that goes to the pairing page and Diagnostics).
    var settingsLabel: String {
        switch self {
        case .disconnected: return "Off"
        case .connecting: return "Connecting…"
        case .connected: return "Ready"
        case .error: return "Not Connected"
        }
    }
}

// MARK: - Home Destination (pushed list of choices; the system Form Picker is broken on tvOS 27)

struct HomePagePickerView: View {
    @Bindable var appState: AppState
    @FocusState private var focusedDestination: HomeDestination?
    @State private var describedDestination: HomeDestination?

    var body: some View {
        let described = describedDestination ?? appState.homeDestination
        SettingsPage(title: "Home Opens") {
            SettingsAside(symbol: "house.fill", headline: described.displayTitle, detail: detail(for: described))
        } rows: {
            Section {
                destinationRow(.defaultHome)
                destinationRow(.library)
            }

            if case .loaded(let playlists) = appState.playlistsShelf, !playlists.isEmpty {
                Section("Your YouTube Playlists") {
                    ForEach(playlists) { playlist in
                        destinationRow(.playlist(id: playlist.id, title: playlist.title))
                    }
                }
            }
        }
        // The page opens on the choice in effect.
        .systemDefaultFocus($focusedDestination, appState.homeDestination)
        .onChange(of: focusedDestination) { _, destination in
            if let destination { describedDestination = destination }
        }
    }

    private func detail(for destination: HomeDestination) -> String {
        var what: String
        if case .playlist = destination {
            what = "The Home tab opens this playlist."
        } else {
            what = destination.subtitle + "."
        }
        switch destination {
        case .defaultHome: break
        case .library: what += "\nLibrary leaves the menu for Home, and Recommended gets its own place in it."
        case .playlist: what += "\nRecommended gets its own place in the menu."
        }
        return destination == appState.homeDestination ? what + "\nThis is what Home opens now." : what
    }

    private func destinationRow(_ dest: HomeDestination) -> some View {
        Button {
            appState.setHomeDestination(dest)
        } label: {
            CheckmarkRowLabel(title: dest.displayTitle, isChosen: appState.homeDestination == dest)
        }
        .tvFocused($focusedDestination, equals: dest)
        .pageItem("home_dest_\(dest.displayTitle)")
        .tvDefaultFocus(dest == appState.homeDestination)
    }
}

// MARK: - Sign in to YouTube (a code entered on a phone or computer) and the accounts on this Apple TV

struct AccountSignInView: View {
    @Bindable var appState: AppState
    @State private var challenge: (any YouTubeTVSignIn)?
    @State private var isRequestingCode = false
    @State private var statusMessage: String?
    @State private var pollTask: Task<Void, Never>?
    @FocusState private var focusedControl: FocusedControl?

    private enum FocusedControl: Hashable {
        case signIn, account(String)
    }

    private var isWaiting: Bool { isRequestingCode || challenge != nil }

    /// Where the page opens: on the account in use when there is one, otherwise on starting sign-in.
    private var initialFocus: FocusedControl {
        if let active = appState.activeAccount { return .account(active.id) }
        return .signIn
    }

    var body: some View {
        SettingsPage(title: appState.savedAccounts.isEmpty ? "Sign In to YouTube" : "YouTube Account") {
            if let challenge {
                SettingsCodeAside(
                    payload: challenge.verificationURL.absoluteString,
                    instruction: "Scan the code, or on a phone or computer go to",
                    address: Self.displayAddress(challenge.verificationURL.absoluteString),
                    code: challenge.userCode,
                    codeIdentifier: "device_user_code",
                    status: statusMessage
                )
            } else {
                SettingsAside(
                    symbol: "person.crop.circle",
                    headline: appState.activeAccount?.name ?? "Sign In with a Code",
                    detail: statusMessage ?? appState.activeAccount.map { account in
                        [account.email, appState.watchHistoryReportLine].compactMap { $0 }.joined(separator: "\n")
                    } ?? "Sign-in is optional. It adds your recommendations, subscriptions, playlists, and Liked Videos. YouTube gives a code to enter on your phone or computer; nothing is typed here."
                )
            }
        } rows: {
            if !appState.savedAccounts.isEmpty {
                Section("Accounts on This \(PlaybackPlatform.deviceName)") {
                    ForEach(appState.savedAccounts) { acct in
                        let isActive = appState.activeAccount?.id == acct.id
                        Button {
                            guard !isActive else { return }
                            Task { await appState.switchAccount(to: acct.id) }
                        } label: {
                            CheckmarkRowLabel(
                                title: acct.name,
                                subtitle: isActive ? ["In use", acct.email].compactMap { $0 }.joined(separator: " · ") : acct.email,
                                isChosen: isActive,
                                chosenLabel: "In use"
                            )
                        }
                        .tvFocused($focusedControl, equals: .account(acct.id))
                        .pageItem("account_\(acct.id)")
                        .tvDefaultFocus(isActive)
                    }

                    if let active = appState.activeAccount {
                        Button("Sign Out \(active.name)") {
                            Task {
                                statusMessage = await appState.signOutActiveAccount() ? nil : "Couldn’t sign out. Try again."
                            }
                        }
                        .pageItem("sign_out_active_account")
                    }
                }
            }

            Section {
                // One row: while a code is waiting for approval it becomes Cancel and keeps focus,
                // so a stray Select stops the wait instead of throwing the code away for another.
                Button(isWaiting ? "Cancel" : (appState.savedAccounts.isEmpty ? "Get a Sign-In Code" : "Add Another Account")) {
                    if isWaiting {
                        cancelDeviceFlow()
                    } else {
                        startDeviceFlow()
                    }
                }
                .tvFocused($focusedControl, equals: .signIn)
                .pageItem("tv_sign_in", identifier: isWaiting ? "cancel_tv_sign_in" : "start_tv_sign_in")
            } header: {
                Text("Sign In")
            }
        }
        .systemDefaultFocus($focusedControl, initialFocus)
        .onChange(of: appState.activeAccount?.id) { _, accountID in
            // After approval the row under focus turns back into "Add Another Account"; the account
            // now in use is the neutral place to rest.
            if let accountID, focusedControl == .signIn { focusedControl = .account(accountID) }
        }
        .onDisappear {
            pollTask?.cancel()
        }
    }

    /// "https://www.google.com/device" → "google.com/device".
    static func displayAddress(_ url: String) -> String {
        var address = url
        for prefix in ["https://", "http://", "www."] where address.hasPrefix(prefix) {
            address.removeFirst(prefix.count)
        }
        return address.hasSuffix("/") ? String(address.dropLast()) : address
    }

    private func startDeviceFlow() {
        pollTask?.cancel()
        isRequestingCode = true
        statusMessage = "Getting a code…"
        pollTask = Task {
            do {
                let c = try await appState.requestSignInCode()
                try Task.checkCancellation()
                challenge = c
                isRequestingCode = false
                statusMessage = "Waiting for you to approve…"
                let profile = try await appState.finishSignIn(challenge: c)
                guard !Task.isCancelled else { return }
                challenge = nil
                statusMessage = "Signed in as \(profile.name)."
                await appState.refreshAllShelves()
            } catch {
                guard !Task.isCancelled else { return }
                Task { await DiagnosticsTrace.shared.addNote("sign-in failed") }
                challenge = nil
                isRequestingCode = false
                statusMessage = "Sign-in didn’t finish. Check your connection and get a new code."
            }
        }
    }

    private func cancelDeviceFlow() {
        pollTask?.cancel()
        pollTask = nil
        challenge = nil
        isRequestingCode = false
        statusMessage = nil
    }
}

// MARK: - Pair a phone as a remote (YouTube Lounge; separate from account sign-in)

struct TVRemotePairingView: View {
    @Bindable var appState: AppState
    #if os(tvOS)
    @Environment(\.dismiss) private var dismiss
    #else
    @Environment(\.pushedPages) private var pages
    #endif
    @FocusState private var focusedControl: FocusedControl?

    private enum FocusedControl: Hashable { case generate, done }

    private var statusLine: String {
        switch appState.loungeState {
        case .disconnected: return "Not paired"
        case .connecting: return "Connecting…"
        case .connected(let name): return "Ready as \(name)"
        case .error(let message):
            if message == LoungeError.unlinkFailed.localizedDescription || message == LoungeError.storageUnavailable.localizedDescription
                || message == LoungeError.relinkRequired.localizedDescription {
                return message
            }
            return "Couldn’t connect. Get a new code to try again."
        }
    }

    var body: some View {
        SettingsPage(title: "Pair a Phone as a Remote") {
            if let code = appState.loungePairingCode {
                SettingsCodeAside(
                    payload: "https://www.youtube.com/pair",
                    instruction: "In the YouTube app, open Settings › Watch on TV › Link with TV code. Or scan this, or go to",
                    address: "youtube.com/pair",
                    code: code,
                    codeIdentifier: "lounge_pairing_code"
                )
            } else {
                SettingsAside(
                    symbol: "iphone.and.arrow.forward",
                    headline: "Use Your Phone as a Remote",
                    detail: "Pick videos in the YouTube app on a phone and play them here. Pairing does not sign this \(PlaybackPlatform.deviceName) in to your account."
                )
            }
        } rows: {
            Section {
                if appState.loungePairingCode != nil {
                    // With a code on screen the viewer is busy typing it on a phone: focus rests on
                    // Done, where a stray Select cannot replace the code.
                    Button("Done") {
                        #if os(tvOS)
                        dismiss()
                        #else
                        pages?.pop()
                        #endif
                    }
                    .tvFocused($focusedControl, equals: .done)
                    .pageItem("lounge_done")
                    .tvDefaultFocus()
                }

                Button(appState.loungePairingCode == nil ? "Get a Pairing Code" : "Get a New Code") {
                    Task { await appState.requestLoungePairingCode() }
                }
                .tvFocused($focusedControl, equals: .generate)
                .pageItem("lounge_generate_code")

                Button("Unpair All Phones") {
                    Task { await appState.unlinkLoungeRemotes() }
                }
                .pageItem("lounge_unlink")
            }

            Section {
                LabeledContent("Status", value: statusLine)
            }

            if !appState.loungeConnectedRemotes.isEmpty {
                Section("Paired Phones") {
                    ForEach(appState.loungeConnectedRemotes, id: \.self) { remote in
                        Text(remote)
                    }
                }
            }
        }
        .systemDefaultFocus($focusedControl, appState.loungePairingCode == nil ? .generate : .done)
        .onChange(of: appState.loungePairingCode != nil) { _, hasCode in
            if hasCode, focusedControl == .generate { focusedControl = .done }
        }
    }
}

// MARK: - SponsorBlock Category Settings

struct SponsorBlockSettingsView: View {
    @Bindable var appState: AppState
    @FocusState private var focusedCategory: SponsorBlockCategory?
    @State private var describedCategory: SponsorBlockCategory = .sponsor

    var body: some View {
        let isOn = appState.sponsorBlockCategories.contains(describedCategory)
        SettingsPage(title: "SponsorBlock Categories") {
            SettingsAside(
                headline: describedCategory.displayName,
                detail: describedCategory.explanation
                    + "\n" + (isOn ? "Skipped automatically." : "Not skipped.")
            ) {
                // The colour this category's segments have on the playback bar.
                CategoryDot(category: describedCategory, isOn: isOn, size: 110)
                    .frame(height: 160)
            }
        } rows: {
            Section {
                ForEach(SponsorBlockCategory.allCases) { category in
                    let enabled = appState.sponsorBlockCategories.contains(category)
                    Toggle(isOn: Binding(
                        get: { appState.sponsorBlockCategories.contains(category) },
                        set: { appState.setSponsorBlockCategory(category, enabled: $0) }
                    )) {
                        HStack(spacing: 16) {
                            CategoryDot(category: category, isOn: enabled, size: 30)
                            Text(category.displayName)
                                .opacity(enabled ? 1 : 0.6)
                        }
                    }
                    .tvFocused($focusedCategory, equals: category)
                    .tvListCompactToggle()
                    .pageItem("sb_cat_\(category.rawValue)")
                }
            }
        }
        .onChange(of: focusedCategory) { _, category in
            if let category { describedCategory = category }
        }
    }
}

/// A category's playback-bar colour: a filled, ticked dot while the category is skipped, a dim
/// empty ring while not, so the state shows in shape and brightness as well as fill.
private struct CategoryDot: View {
    let category: SponsorBlockCategory
    let isOn: Bool
    let size: CGFloat

    var body: some View {
        let color = Color(hex: String(category.markerHex.dropFirst())) ?? .green
        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
            .resizable()
            .scaledToFit()
            .symbolRenderingMode(.palette)
            .foregroundStyle(isOn ? AnyShapeStyle(Color.black.opacity(0.85)) : AnyShapeStyle(color.opacity(0.6)), color)
            .fontWeight(.semibold)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private extension SponsorBlockCategory {
    var explanation: String {
        switch self {
        case .sponsor: return "Paid promotions and sponsor reads."
        case .selfpromo: return "The creator’s own merchandise, memberships, and unpaid shout-outs."
        case .interaction: return "Reminders to like, subscribe, or follow."
        case .intro: return "Intro animations and intermissions with no content."
        case .outro: return "End cards and credits."
        case .preview: return "Recaps of earlier episodes and previews of what is coming."
        case .filler: return "Tangents and jokes that aren’t needed to follow the video."
        case .musicOfftopic: return "Parts of a music video that aren’t music."
        }
    }
}

// MARK: - Diagnostics & Remote Input Tester (never shown in main UI)

struct DiagnosticsView: View {
    @Bindable var appState: AppState
    @State private var recentErrors: [String] = []
    @State private var cacheMessage: String?

    var body: some View {
        SettingsPage(title: "Diagnostics") {
            SettingsAside(
                symbol: "waveform.path.ecg",
                headline: "Diagnostics",
                detail: cacheMessage
                    ?? "Start-up is timed when the app opens, and each video is timed as it starts. Play a video, then come back to see its numbers. Remote presses made during playback are listed too."
            )
        } rows: {
            Section {
                // A harmless first row for focus to rest on.
                Button("Refresh") {
                    Task { await loadErrors() }
                }
                .pageItem("diagnostics_refresh")
            }

            Section("Timings") {
                LabeledContent("App Start to First Screen", value: Self.timing(appState.coldStartMs))
                LabeledContent("Last Video: Preparing", value: Self.timing(appState.lastResolveMs))
                LabeledContent("Last Video: First Picture", value: Self.timing(appState.lastFirstFrameMs))
            }

            Section {
                if recentErrors.isEmpty {
                    Text("None recorded")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(recentErrors.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.tv(.caption1))
                            .lineLimit(4)
                    }
                }
            } header: {
                Text("Recent Errors")
            } footer: {
                if !appState.traceFilePath.isEmpty {
                    Text("Full trace: \((appState.traceFilePath as NSString).lastPathComponent) in the app’s Caches folder.")
                }
            }

            if !appState.recordedRemoteEvents.isEmpty {
                Section("Remote Presses During Playback") {
                    ForEach(appState.recordedRemoteEvents.prefix(20)) { ev in
                        LabeledContent(ev.channel, value: ev.name)
                    }
                }
            }

            Section("Cache") {
                Button("Clear Image Cache") {
                    Task {
                        await ImagePipeline.shared.clearAll()
                        cacheMessage = "Image cache cleared. Thumbnails will load again as you browse."
                    }
                }
                .pageItem("diagnostics_clear_cache")
            }
        }
        .task {
            await loadErrors()
        }
    }

    private static func timing(_ ms: Int?) -> String {
        ms.map { "\($0) ms" } ?? "Not measured yet"
    }

    /// Only app-defined event names and shelf states appear in the trace.
    private func loadErrors() async {
        let trace = await DiagnosticsTrace.shared.snapshot()
        let shelves = trace.shelves.values
            .sorted { $0.name < $1.name }
            .compactMap { shelf in shelf.error.map { "\(shelf.name): \($0)" } }
        recentErrors = Array((trace.notes.reversed() + shelves).prefix(12))
    }
}

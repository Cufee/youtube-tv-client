import Synchronization
import XCTest

extension XCTestCase {
    nonisolated var shotsDir: URL {
        let url = ProcessInfo.processInfo.environment["YT_UI_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("youtubetv-tour", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    nonisolated var fixtureURL: String {
        let port = UInt16(ProcessInfo.processInfo.environment["YT_FIXTURE_PORT"] ?? "") ?? 44199
        return "http://127.0.0.1:\(port)"
    }

    func fixtureData(_ request: URLRequest) -> Data? {
        let sem = DispatchSemaphore(value: 0)
        let result = Mutex<Data?>(nil)
        let task = URLSession.shared.dataTask(with: request) { data, _, _ in
            result.withLock { $0 = data }
            sem.signal()
        }
        task.resume()
        guard sem.wait(timeout: .now() + 3) == .success else {
            task.cancel()
            return nil
        }
        return result.withLock { $0 }
    }

    func requestCounts() -> [String: Int]? {
        guard let url = URL(string: "\(fixtureURL)/debug/requests"),
              let data = fixtureData(URLRequest(url: url)) else { return nil }
        return try? JSONDecoder().decode([String: Int].self, from: data)
    }
}

/// Real `XCUIRemote`-driven tvOS UI & visual QA suite (never uses synthetic taps).
/// Exercises the YouTube-first 4-column grid, left sidebar navigation, 1-click playback,
/// Hide Shorts / Hide Live filter toggles, SponsorBlock settings, TV code pairing, and custom Home.
@MainActor
final class YouTubeTVUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        if let url = URL(string: "\(fixtureURL)/debug/reset") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            let sem = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
            _ = sem.wait(timeout: .now() + 3)
        }
    }

    private func capture(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: shotsDir.appendingPathComponent("\(name).png"))
    }

    private func requestCount(_ path: String) -> Int {
        guard let values = requestCounts() else { return -1 }
        return values[path] ?? 0
    }

    // MARK: - Left rail navigation (every destination reachable, usable, and escapable)

    private func injectFault(_ json: String) {
        guard let url = URL(string: "\(fixtureURL)/debug/fault") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data(json.utf8)
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 3)
    }

    private func focusedElement(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).element(matching: NSPredicate(format: "hasFocus == true"))
    }

    private func press(_ button: XCUIRemote.Button) {
        XCUIRemote.shared.press(button)
        Thread.sleep(forTimeInterval: 0.7)
    }

    /// The focused control's identifier. Lists focus a cell that wraps the control.
    private func focusedID(_ app: XCUIApplication) -> String {
        let el = focusedElement(app)
        guard el.waitForExistence(timeout: 2) else { return "" }
        if !el.identifier.isEmpty { return el.identifier }
        let identified = el.descendants(matching: .any).matching(NSPredicate(format: "identifier != ''")).firstMatch
        return identified.exists ? identified.identifier : ""
    }

    /// Waits until the focused element's identifier starts with `prefix` (or, with an empty prefix,
    /// is the system search keyboard).
    private func expectFocus(
        _ app: XCUIApplication, _ prefix: String, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(4)
        var last = "<none>"
        while Date() < deadline {
            let el = focusedElement(app)
            if el.exists {
                // A system list focuses a cell that wraps the control carrying the identifier.
                var id = el.identifier
                if id.isEmpty, el.elementType == .cell, el.buttons.firstMatch.exists {
                    id = el.buttons.firstMatch.identifier
                }
                last = id.isEmpty ? "\(el.elementType.rawValue):\(el.label)" : id
                if prefix.isEmpty ? el.elementType == .keyboard : id.hasPrefix(prefix) { return }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("\(message): focus is on \(last), expected \(prefix.isEmpty ? "search keyboard" : prefix)", file: file, line: line)
    }

    private func expectFocusInPage(_ app: XCUIApplication, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let el = focusedElement(app)
        XCTAssertTrue(el.exists, "\(message): nothing is focused", file: file, line: line)
        XCTAssertFalse(el.identifier.hasPrefix("rail_"), "\(message): focus stayed on \(el.identifier)", file: file, line: line)
    }

    /// The rail's sections, top to bottom, without the one Home already shows.
    private func railOrder(_ app: XCUIApplication) -> [String] {
        ["home", "recommended", "subscriptions", "library", "history", "settings", "search"]
            .filter { app.buttons["rail_\($0)"].exists }
    }

    /// From a focused rail item, moves to `tab` and selects it. The rail closes and focus moves
    /// into the section's page.
    private func selectRailTab(_ app: XCUIApplication, from: String, to tab: String, file: StaticString = #filePath, line: UInt = #line) {
        let order = railOrder(app)
        let delta = order.firstIndex(of: tab)! - order.firstIndex(of: from)!
        for _ in 0..<abs(delta) { press(delta > 0 ? .down : .up) }
        expectFocus(app, "rail_\(tab)", "Rail must reach \(tab)", file: file, line: line)
        press(.select)
    }

    func testRailReachesEveryPageSignedOut() {
        let app = XCUIApplication()
        // The scripted sign-in approval takes this long, so the waiting screen can be checked.
        app.launchEnvironment["YT_FIXTURE_APPROVAL_DELAY"] = "10"
        app.launchArguments = ["--fixture-url", fixtureURL, "--home-default", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.buttons["home_chip_all"].waitForExistence(timeout: 12))
        Thread.sleep(forTimeInterval: 1.0)

        // Home: pick a topic. Up from any of its videos returns to that topic, and Left along the
        // first row of videos ends on the rail.
        press(.right)
        press(.right)
        press(.select)
        let topic = focusedID(app)
        press(.down)
        expectFocus(app, "grid_cat_", "Down from the selected topic reaches its videos")
        press(.right)
        press(.up)
        expectFocus(app, topic, "Up from any card lands on the selected topic")
        press(.down)
        for _ in 0..<4 where !focusedID(app).hasPrefix("rail_") { press(.left) }
        expectFocus(app, "rail_home", "Left along the first row of videos ends on the rail, on Home")

        // Subscriptions: enter, open a featured channel, Back pops it, Back returns to the rail.
        selectRailTab(app, from: "home", to: "subscriptions")
        expectFocus(app, "optional_sign_in_button", "Selecting Subscriptions enters it")
        press(.down)
        expectFocus(app, "featured_channel_", "Down moves through Subscriptions")
        press(.select)
        expectFocus(app, "grid_chan_", "Selecting a channel opens it")
        press(.menu)
        expectFocus(app, "featured_channel_", "Back pops the channel before leaving the page")
        press(.menu)
        expectFocus(app, "rail_subscriptions", "Back at the page root returns to its rail item")

        // Library: enter, open Sign In, Back pops it, Left returns to the rail.
        selectRailTab(app, from: "subscriptions", to: "library")
        expectFocus(app, "optional_sign_in_button", "Selecting Library enters it")
        press(.select)
        expectFocus(app, "start_tv_sign_in", "Library Sign In opens the TV code screen")
        // The fixture's sign-in: the code appears, and the fixture approves it ten seconds later.
        press(.select)
        XCTAssertTrue(app.staticTexts["device_user_code"].waitForExistence(timeout: 2), "Starting sign-in shows the code")
        expectFocus(app, "cancel_tv_sign_in", "While the code waits, the focused row is Cancel")
        let signOut = app.buttons["sign_out_active_account"]
        XCTAssertTrue(signOut.waitForExistence(timeout: 20), "Approval signs the fixture account in")
        expectFocus(app, "account_", "After approval focus rests on the account now in use")
        // Sign out again, so the rest of the walk is signed out.
        for _ in 0..<6 where focusedID(app) != "sign_out_active_account" { press(.down) }
        press(.select)
        XCTAssertFalse(signOut.waitForExistence(timeout: 1.5), "Signing out removes the active account")
        press(.menu)
        expectFocus(app, "optional_sign_in_button", "Back returns to the Sign In button")
        press(.left)
        expectFocus(app, "rail_library", "Left from the page returns to its rail item")

        // Search: opens on the keyboard; play a popular result, come back, Back returns to the rail.
        // (Left walks the keyboard row key by key, so Back is the one-press exit from it.)
        selectRailTab(app, from: "library", to: "search")
        expectFocus(app, "", "Selecting Search enters it at its keyboard, ready to type")
        press(.down)
        expectFocus(app, "grid_search_popular_", "Down from the keyboard reaches the popular videos")
        press(.select)
        Thread.sleep(forTimeInterval: 1.5)
        press(.menu)
        if !focusedElement(app).identifier.hasPrefix("grid_search_popular_") { press(.menu) }
        expectFocus(app, "grid_search_popular_", "Leaving the player returns to Search results")
        press(.up)
        expectFocus(app, "", "Up from results reaches the search keyboard")
        press(.menu)
        expectFocus(app, "rail_search", "Back from the keyboard returns to the rail")

        // Settings: enter, move down the list, Back returns to the rail.
        selectRailTab(app, from: "search", to: "settings")
        expectFocusInPage(app, "Selecting Settings enters it")
        press(.down)
        expectFocusInPage(app, "Down moves through Settings")
        press(.menu)
        expectFocus(app, "rail_settings", "Back from Settings returns to the rail")

        // Home again, then switch once more to prove the rail never locks after a round trip.
        selectRailTab(app, from: "settings", to: "home")
        expectFocus(app, "home_chip_", "Selecting Home enters it at its topic bar")
        press(.menu)
        expectFocus(app, "rail_home", "Back from Home's page returns to the rail")
        selectRailTab(app, from: "home", to: "subscriptions")
        expectFocus(app, "optional_sign_in_button", "Subscriptions is still reachable after a full round")
        capture("yt_11_rail_round_trip")
    }

    func testRailStaysUsableWhileSignedInPagesLoad() {
        // Long enough that both pages are still loading on the first visit. Each page now shows
        // its shelves as soon as they arrive, so none of them waits for a slower one.
        for path in ["/youtube/v3/subscriptions", "/youtube/v3/playlists", "/youtube/v3/playlistItems"] {
            injectFault(#"{"path":"\#(path)","delayMs":15000}"#)
        }
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-default", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 12))
        let launchedAt = Date()
        press(.menu)
        expectFocus(app, "rail_home", "Back from Home returns to the rail")

        // While loading, Subscriptions and Library hold focus on a placeholder: Right enters the
        // page without losing focus, and Back returns to the rail for the next destination.
        selectRailTab(app, from: "home", to: "subscriptions")
        expectFocus(app, "subscriptions_loading", "Selecting the loading page enters it, on its placeholder")
        capture("yt_12_subscriptions_loading")
        press(.menu)
        expectFocus(app, "rail_subscriptions", "Back on the loading page returns to the rail")
        selectRailTab(app, from: "subscriptions", to: "library")
        expectFocus(app, "library_playlists_loading", "Selecting the loading Library enters it, on its first placeholder")
        press(.menu)
        expectFocus(app, "rail_library", "Back on the loading page returns to the rail")
        selectRailTab(app, from: "library", to: "search")
        expectFocus(app, "", "Loaded pages stay reachable while others load")
        press(.menu)
        expectFocus(app, "rail_search", "Back returns to the rail")

        // Once loaded, the same pages are enterable.
        Thread.sleep(forTimeInterval: max(0, 18 - Date().timeIntervalSince(launchedAt)))
        selectRailTab(app, from: "search", to: "subscriptions")
        expectFocus(app, "sub_channel_", "Selecting Subscriptions after it loads enters it")
        press(.menu)
        expectFocus(app, "rail_subscriptions", "Back returns to the rail")
        selectRailTab(app, from: "subscriptions", to: "library")
        expectFocusInPage(app, "Selecting Library after it loads enters it")
        press(.menu)
        expectFocus(app, "rail_library", "Back returns to the rail")
    }

    func testRailReachesEveryPageOfflineSignedOut() {
        let app = XCUIApplication()
        // Nothing listens on port 1: every request fails, so pages show their offline/empty states.
        app.launchArguments = ["--fixture-url", "http://127.0.0.1:1", "--home-default", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.buttons["home_chip_all"].waitForExistence(timeout: 12))
        Thread.sleep(forTimeInterval: 1.5)
        // It used to open on the first topic, which leads nowhere when nothing loaded.
        expectFocus(app, "home_offline_retry", "A Home that could not load opens on Try Again")
        press(.menu)
        expectFocus(app, "rail_home", "Back from Home returns to the rail")

        selectRailTab(app, from: "home", to: "subscriptions")
        expectFocus(app, "optional_sign_in_button", "Selecting empty Subscriptions enters it")
        press(.menu)
        expectFocus(app, "rail_subscriptions", "Back returns to the rail")

        selectRailTab(app, from: "subscriptions", to: "library")
        expectFocus(app, "optional_sign_in_button", "Selecting empty Library enters it")
        press(.menu)
        expectFocus(app, "rail_library", "Back returns to the rail")

        selectRailTab(app, from: "library", to: "search")
        expectFocus(app, "", "Selecting empty Search enters it at its keyboard")
        capture("yt_13_search_empty_keyboard")
        press(.menu)
        expectFocus(app, "rail_search", "Back from the keyboard returns to the rail")
        press(.right)
        expectFocus(app, "", "Right returns to the keyboard")
        // The app cannot focus the system keyboard; Back on a rail opened from it goes to the
        // control under it.
        for _ in 0..<20 where !focusedElement(app).identifier.hasPrefix("rail_") { press(.left) }
        expectFocus(app, "rail_search", "Left from the keyboard opens the menu")
        press(.menu)
        expectFocus(app, "search_show_popular", "Back on a rail opened from the keyboard closes it, onto Show Popular Videos")
        XCTAssertEqual(app.state, .runningForeground)
        press(.left)

        selectRailTab(app, from: "search", to: "settings")
        expectFocusInPage(app, "Selecting Settings enters it")
        press(.menu)
        expectFocus(app, "rail_settings", "Back returns to the rail")

        selectRailTab(app, from: "settings", to: "home")
        expectFocus(app, "home_chip_", "Selecting offline Home enters it at its topic bar")
        press(.down)
        expectFocus(app, "home_offline_retry", "Offline Home's Try Again is reachable")
        press(.left)
        expectFocus(app, "rail_home", "Left from offline Home returns to the rail")
    }

    /// Opens Settings › Home Opens from the focused rail item `from`, chooses `destination` (its
    /// row's title), and backs out to the rail on Settings.
    private func chooseHome(_ app: XCUIApplication, from: String, _ destination: String, file: StaticString = #filePath, line: UInt = #line) {
        selectRailTab(app, from: from, to: "settings", file: file, line: line)
        expectFocus(app, "settings_account", "Selecting Settings enters it", file: file, line: line)
        press(.down)
        expectFocus(app, "settings_home_page", "Down reaches Home Opens", file: file, line: line)
        press(.select)
        let row = "home_dest_\(destination)"
        expectFocus(app, "home_dest_", "Home Opens opens on its choices", file: file, line: line)
        // A system list focuses a cell that wraps the row's button.
        func focusedRow() -> String {
            let el = focusedElement(app)
            return el.identifier.isEmpty ? el.buttons.firstMatch.identifier : el.identifier
        }
        for key in [XCUIRemote.Button.down, .up] {
            for _ in 0..<4 where focusedRow() != row { press(key) }
        }
        expectFocus(app, row, "The picker reaches \(destination)", file: file, line: line)
        press(.select)
        press(.menu)
        expectFocus(app, "settings_home_page", "Back returns to Home Opens", file: file, line: line)
        press(.menu)
        expectFocus(app, "rail_settings", "Back from Settings returns to its rail item", file: file, line: line)
    }

    /// Waits for launch focus to settle, then presses Back until the rail has it, on Home.
    private func backOutToRail(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<3 {
            var id = ""
            let deadline = Date().addingTimeInterval(4)
            while Date() < deadline {
                let el = focusedElement(app)
                if el.exists, !el.identifier.isEmpty { id = el.identifier; break }
                Thread.sleep(forTimeInterval: 0.2)
            }
            if id.hasPrefix("rail_") { break }
            press(.menu)
        }
        expectFocus(app, "rail_home", "The rail is on Home", file: file, line: line)
    }

    /// Selects Recommended on the rail, enters its feed with Right, and backs out to its rail item.
    private func visitRecommended(_ app: XCUIApplication, from: String, file: StaticString = #filePath, line: UInt = #line) {
        selectRailTab(app, from: from, to: "recommended", file: file, line: line)
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 10), "Recommended shows the recommendations feed", file: file, line: line)
        XCTAssertFalse(app.buttons["home_chip_all"].exists, "Recommended shows no public-feed topic bar", file: file, line: line)
        expectFocus(app, "grid_home_recommendations_", "Selecting Recommended enters it at its feed", file: file, line: line)
        let entered = focusedElement(app).identifier
        press(.down)
        expectFocus(app, "grid_home_recommendations_", "Down stays within the feed", file: file, line: line)
        XCTAssertNotEqual(focusedElement(app).identifier, entered, "Down moves to the next row", file: file, line: line)
        press(.menu)
        expectFocus(app, "rail_recommended", "Back from the feed returns to Recommended on the rail", file: file, line: line)
    }

    func testRecommendedJoinsAndLeavesTheMenuWithTheHomeSetting() {
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-library", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Liked Videos"].waitForExistence(timeout: 12))

        // Launched again with Library already the setting, as a viewer would.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["Liked Videos"].waitForExistence(timeout: 12), "Home still opens Library")
        expectFocusInPage(app, "A saved Library Home opens in its page, as the default Home does")
        press(.menu)
        expectFocus(app, "rail_home", "Back at Library Home's root opens the rail")
        XCTAssertTrue(app.buttons["rail_recommended"].exists, "The menu lists Recommended while Home opens Library")
        XCTAssertFalse(app.buttons["rail_library"].exists, "Home is Library, so the menu lists Library once, as Home")
        XCTAssertFalse(app.buttons["custom_home_recommended"].exists, "Library Home has no Recommended button of its own")
        capture("yt_10c_library_home_menu")

        visitRecommended(app, from: "home")

        // Home back to the default feed: it is Recommended, so the menu lists it once, as Home.
        chooseHome(app, from: "recommended", "Home")
        XCTAssertFalse(app.buttons["rail_recommended"].exists, "Default Home lists no separate Recommended")
        XCTAssertTrue(app.buttons["rail_library"].exists, "Library returns to the menu once Home no longer opens it")
        selectRailTab(app, from: "settings", to: "home")
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 10), "Default Home is the recommendations feed")
        expectFocus(app, "grid_home_recommendations_", "Selecting default Home enters it at its feed")
        press(.menu)
        expectFocus(app, "rail_home", "Back from default Home returns to the rail")

        // And to Library again: Recommended returns to the menu and Home opens Library.
        chooseHome(app, from: "home", "Library")
        XCTAssertTrue(app.buttons["rail_recommended"].waitForExistence(timeout: 4), "Recommended returns to the menu")
        XCTAssertFalse(app.buttons["rail_library"].exists, "Library leaves the menu again")
        selectRailTab(app, from: "settings", to: "home")
        XCTAssertTrue(app.staticTexts["Liked Videos"].waitForExistence(timeout: 8), "Home opens Library again")
        expectFocusInPage(app, "Selecting Home enters Library")
        press(.menu)
        expectFocus(app, "rail_home", "Back at Library Home's root opens the rail")
        visitRecommended(app, from: "home")
    }

    /// A `youtubetv://watch` link from Top Shelf launches the app into the
    /// player. Back lands in Home's page, where focus is at a plain launch, not on the rail, and
    /// Left from there still opens the rail.
    func testLinkPlaysOverHomeAndBackLandsInThePage() {
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--home-default", "--reset-progress"]
        app.open(URL(string: "youtubetv://watch?v=vid_synth_lab&t=6")!)
        let player = app.descendants(matching: .any)["player_screen"]
        XCTAssertTrue(player.waitForExistence(timeout: 15), "The link plays its video")
        Thread.sleep(forTimeInterval: 2)
        // The first Back may only hide the playback bar.
        press(.menu)
        if player.exists { press(.menu) }
        XCTAssertTrue(player.waitForNonExistence(timeout: 5), "Back closes the player")
        expectFocus(app, "home_chip_all", "Back from the link's player lands in Home's page")
        XCUIRemote.shared.press(.left)
        expectFocus(app, "rail_home", "Left then opens the rail")
    }

    func testRecommendedSectionLoadsAndFallsBackWithoutLosingFocus() {
        // Selected while its recommendations are still loading: the rail closes onto the loading
        // placeholder, and focus moves to the first card when they arrive. The delay starts
        // at launch, so it outlasts launch and the menu presses on a slow machine.
        injectFault(#"{"path":"/fixture/recommendations","delayMs":12000}"#)
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-library", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Liked Videos"].waitForExistence(timeout: 12))
        backOutToRail(app)
        selectRailTab(app, from: "home", to: "recommended")
        XCTAssertTrue(app.buttons["home_recommendations_loading"].exists || app.otherElements["home_recommendations_loading"].exists,
                      "Recommended shows its loading state")
        expectFocus(app, "home_recommendations_loading", "Selecting Recommended while it loads enters its loading state")
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 15))
        expectFocus(app, "grid_home_recommendations_vid_alpine_4k", "The first recommendation takes focus when loading finishes")
        press(.menu)
        expectFocus(app, "rail_recommended", "Back returns to Recommended on the rail")
    }

    func testEmptyHomePlaylistCanCloseTheDrawerAndExitFromThePage() {
        injectFault(#"{"path":"/youtube/v3/playlistItems","status":200,"body":{"items":[]}}"#)
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-playlist", "PL_weekend"]
        app.launch()
        XCTAssertTrue(app.staticTexts["This playlist has no playable videos."].waitForExistence(timeout: 10))
        expectFocus(app, "retry", "The empty playlist has a focus target")
        capture("empty_home_playlist")
        press(.menu)
        expectFocus(app, "rail_home", "Back opens Home on the rail")
        press(.menu)
        expectFocus(app, "retry", "Back closes the rail")
        press(.menu)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6))
    }

    /// Back right after opening the menu goes back to the page; selecting the section already
    /// showing starts it over and reloads it once, slow or failing.
    func testMenuBackReturnsToThePageAndReselectingReloadsTheSection() {
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-library", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Liked Videos"].waitForExistence(timeout: 12))
        backOutToRail(app)
        selectRailTab(app, from: "home", to: "recommended")
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 10))
        expectFocus(app, "grid_home_recommendations_", "Selecting Recommended enters its feed")
        press(.down)
        expectFocus(app, "grid_home_recommendations_", "Down reaches the feed's second row")
        let card = focusedElement(app).identifier
        XCTAssertNotEqual(card, "grid_home_recommendations_vid_alpine_4k")

        // Back on a menu opened with Left: the card again, the app still open.
        press(.left)
        expectFocus(app, "rail_recommended", "Left opens the menu on Recommended")
        press(.menu)
        expectFocus(app, card, "Back right after opening the menu returns to the card it was opened from")
        XCTAssertEqual(app.state, .runningForeground)
        press(.left)
        press(.down)
        press(.menu)
        expectFocus(app, card, "Back returns to the card after moving within the menu, too")

        // Selecting Recommended again reloads it once, starts it at the top, and closes the rail.
        let page = "/fixture/recommendations?page=0"
        var before = requestCount(page)
        press(.left)
        press(.select)
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(requestCount(page) - before, 1, "Selecting the section again reloads its feed once")
        expectFocus(app, "grid_home_recommendations_vid_alpine_4k", "The reloaded feed takes focus at its first card")

        // Slow: one loading state, and selecting it again from the rail restarts nothing. Focus
        // waits on the loading state and moves to the first card when the feed arrives.
        injectFault(#"{"path":"/fixture/recommendations","delayMs":5000}"#)
        before = requestCount(page)
        press(.left)
        press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["home_recommendations_loading"].exists, "A slow reload shows its loading state")
        expectFocus(app, "home_recommendations_loading", "A slow reload closes the rail onto its loading state")
        press(.left)
        expectFocus(app, "rail_recommended", "Left on the loading state opens the rail")
        press(.select)
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 10))
        injectFault(#"{"clear":true}"#)
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(requestCount(page) - before, 1, "Selecting twice while it reloads reloads once")
        expectFocus(app, "grid_home_recommendations_vid_alpine_4k", "The feed that arrives takes focus at its first card")

        // Failed: Try Again, in the page.
        injectFault(#"{"path":"/fixture/recommendations","status":500}"#)
        press(.left)
        press(.select)
        XCTAssertTrue(app.buttons["retry_recommendations"].waitForExistence(timeout: 8), "A failed reload offers Try Again")
        injectFault(#"{"clear":true}"#)
        expectFocusInPage(app, "A failed reload closes the rail onto the page")
        press(.left)

        // A pushed page: Back on the menu keeps it; selecting the section again closes it.
        selectRailTab(app, from: "recommended", to: "settings")
        expectFocus(app, "settings_account", "Selecting Settings enters it")
        press(.select)
        expectFocus(app, "account_acct_a", "Account opens on the account in use")
        press(.left)
        expectFocus(app, "rail_settings", "Left opens the menu over the pushed page")
        press(.menu)
        expectFocus(app, "account_acct_a", "Back returns to the pushed page's row")
        press(.left)
        press(.select)
        XCTAssertFalse(app.buttons["account_acct_a"].waitForExistence(timeout: 1), "Selecting Settings again closes the pushed page")
        expectFocus(app, "settings_account", "Settings starts over at its first row, the rail closed")

        press(.menu)
        expectFocus(app, "rail_settings", "Back at the section's root opens the menu")
        press(.menu)
        expectFocus(app, "settings_account", "Back closes the menu that Back opened onto the same row")
        XCTAssertEqual(app.state, .runningForeground)
        press(.menu)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6), "Only the bare root can exit")
    }

    /// Back on the open rail closes it onto the page and does not leave the app, whether the
    /// page has loaded or is still loading. Selecting a section, or Right on its row, closes the
    /// rail into it.
    func testBackOnTheOpenRailClosesItOntoThePageAndNeverLeavesTheApp() {
        // The delay starts at launch, so it outlasts launch and the presses on a slow machine.
        injectFault(#"{"path":"/fixture/recommendations","delayMs":14000}"#)
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-library", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Liked Videos"].waitForExistence(timeout: 12))
        backOutToRail(app)

        // A section that is still loading: selecting it, and Back on the rail, go to its placeholder.
        selectRailTab(app, from: "home", to: "recommended")
        expectFocus(app, "home_recommendations_loading", "Selecting Recommended while it loads closes the rail onto its placeholder")
        press(.left)
        expectFocus(app, "rail_recommended", "Left on the loading page opens the rail")
        press(.menu)
        expectFocus(app, "home_recommendations_loading", "Back on the rail closes it onto the loading page")
        XCTAssertEqual(app.state, .runningForeground, "Back on the rail over a loading page does not leave the app")
        press(.left)
        expectFocus(app, "rail_recommended", "Left on the loading page opens the rail")

        // The list arrives under the open rail, and the placeholder Back was to return to is
        // gone: Back closes the rail onto the list. It used to leave focus on the rail.
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 20))
        press(.menu)
        expectFocus(app, "grid_home_recommendations_vid_alpine_4k", "Back closes the rail onto the list that replaced the placeholder")
        XCTAssertEqual(app.state, .runningForeground)
        press(.left)
        expectFocus(app, "rail_recommended", "Left opens the rail")

        // A section that has loaded, selected on the rail.
        selectRailTab(app, from: "recommended", to: "settings")
        expectFocus(app, "settings_account", "Selecting Settings closes the rail onto its first row")
        press(.left)
        expectFocus(app, "rail_settings", "Left opens the rail")
        press(.menu)
        expectFocus(app, "settings_account", "Back on the rail closes it onto the page's first row")
        XCTAssertEqual(app.state, .runningForeground, "Back on the rail over a loaded page does not leave the app")

        // Right on a row that is not the section showing opens it and closes the rail into it.
        press(.left)
        expectFocus(app, "rail_settings", "Left opens the rail")
        press(.down)
        expectFocus(app, "rail_search", "Down from Settings reaches Search")
        press(.right)
        expectFocus(app, "", "Right opens Search at its keyboard")
        XCTAssertFalse(app.buttons["settings_account"].exists, "Search replaced Settings")
        XCTAssertFalse(app.buttons["rail_search"].hasFocus)
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testLibrarySkipsHistoryShortcutButHistoryTabStillOpens() {
        injectFault(#"{"path":"/youtube/v3/playlists","status":200,"body":{"items":[{"id":"FEhistory","snippet":{"title":"History"}},{"id":"PL_music","snippet":{"title":"History of Music"}},{"id":"VLHL","snippet":{"title":"Watch History"}}]}}"#)
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-default", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 12))
        backOutToRail(app)
        selectRailTab(app, from: "home", to: "library")
        expectFocus(app, "playlist_PL_music", "Library starts at the first real playlist")
        capture("library_no_history")
        XCTAssertFalse(app.buttons["playlist_FEhistory"].exists)
        XCTAssertFalse(app.buttons["playlist_VLHL"].exists)
        press(.left)
        expectFocus(app, "rail_library", "Left from the first playlist opens the rail")
        selectRailTab(app, from: "library", to: "history")
        expectFocus(app, "grid_history_vid_tokyo_night", "History opens on the account's first video")
        capture("history_only")
    }

    func testSelectingSearchImmediatelyEntersTheKeyboard() {
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--home-default", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.buttons["home_chip_all"].waitForExistence(timeout: 12))
        backOutToRail(app)
        for _ in 0..<(railOrder(app).count - 2) { press(.down) }
        expectFocus(app, "rail_settings", "Settings precedes Search")
        capture("rail_settings_search")
        XCUIRemote.shared.press(.down)
        XCUIRemote.shared.press(.select)
        expectFocus(app, "", "One Select on Search opens the keyboard")
        XCTAssertTrue(app.buttons["grid_search_popular_vid_alpine_4k"].waitForExistence(timeout: 5))
        capture("search_first_select")
    }

    func testBackOnTheRailOverALoadingHistoryStaysInTheApp() {
        // Library starts loading history for Continue Watching at launch.
        injectFault(#"{"path":"/fixture/history","delayMs":12000}"#)
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-library", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Liked Videos"].waitForExistence(timeout: 12))
        backOutToRail(app)
        selectRailTab(app, from: "home", to: "history")
        expectFocus(app, "history_loading", "Selecting History while it loads closes the rail onto its placeholder")
        press(.left)
        expectFocus(app, "rail_history", "Left on the loading page opens the rail")
        press(.menu)
        expectFocus(app, "history_loading", "Back on the rail closes it onto the loading page")
        XCTAssertEqual(app.state, .runningForeground, "Back on the rail over a loading page does not leave the app")
        press(.left)
        expectFocus(app, "rail_history", "Left on the loading page opens the rail")
        press(.menu)
        expectFocus(app, "history_loading", "Back closes the rail onto the loading page again")
        XCTAssertTrue(app.buttons["grid_history_vid_tokyo_night"].waitForExistence(timeout: 15))
        expectFocus(app, "grid_history_vid_tokyo_night", "The first card takes focus when the list arrives")
    }

    func testHistoryReloadAndItsNextPartDoNotOverwriteOrBlockEachOther() {
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-library", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Liked Videos"].waitForExistence(timeout: 12))
        backOutToRail(app)
        selectRailTab(app, from: "home", to: "history")
        let first = app.buttons["grid_history_vid_tokyo_night"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let nextPart = "/fixture/history?page=1"

        // A reload that finds the history empty, while the next part of the list it replaces is
        // still on its way: the empty history stays.
        injectFault(#"{"path":"/fixture/history?page=1","delayMs":8000}"#)
        injectFault(#"{"path":"/fixture/history?page=0","delayMs":4000,"status":200,"body":{"items":[],"nextPage":null}}"#)
        press(.left)
        press(.select)
        press(.down)
        expectFocus(app, "grid_history_", "Down reaches the listed history's last row, which asks for more")
        XCTAssertTrue(app.buttons["history_retry"].waitForExistence(timeout: 8), "The reload shows the empty history")
        XCTAssertEqual(requestCount(nextPart), 1, "The replaced list's next part was asked for")
        Thread.sleep(forTimeInterval: 8)
        XCTAssertFalse(first.exists, "The replaced list's next part does not bring its cards back")
        XCTAssertTrue(app.buttons["history_retry"].exists)

        // The other way round: focus rests on the last row of a list a reload then replaces,
        // with that list's next part still on its way. The new list asks for its own next part,
        // though nothing moved focus and its continuation is the same as the old one's.
        injectFault(#"{"clear":true}"#)
        press(.left)
        expectFocus(app, "rail_history", "Left opens the rail")
        press(.select)
        XCTAssertTrue(first.waitForExistence(timeout: 8), "Selecting History again loads it")
        injectFault(#"{"path":"/fixture/history?page=1","delayMs":9000}"#)
        injectFault(#"{"path":"/fixture/history?page=0","delayMs":4000}"#)
        let before = requestCount(nextPart)
        press(.left)
        press(.select)
        press(.down)
        expectFocus(app, "grid_history_", "Down reaches the last row of the list being reloaded")
        let asked = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in self.requestCount(nextPart) - before == 2 }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [asked], timeout: 10), .completed,
                       "The reloaded list asks for its own next part with focus resting on its last row")
        XCTAssertTrue(app.buttons["grid_history_vid_rec_11"].waitForExistence(timeout: 12), "The next part arrives")
    }

    /// The fixture account's first eight history videos, as the fixture serves them.
    private func historyItems() -> [[String: Any]] {
        guard let url = URL(string: "\(fixtureURL)/fixture/history?page=0") else { return [] }
        var req = URLRequest(url: url)
        req.setValue("acct_a", forHTTPHeaderField: "X-Fixture-Account")
        guard let data = fixtureData(req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return json["items"] as? [[String: Any]] ?? []
    }

    /// Makes one part of the history list these videos and lead on to part `next`.
    private func serveHistory(page: Int, _ items: [[String: Any]], next: Int?) {
        let fault: [String: Any] = [
            "path": "/fixture/history?page=\(page)", "status": 200,
            "body": ["items": items, "nextPage": next ?? NSNull()] as [String: Any],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: fault) else { return }
        injectFault(String(decoding: data, as: UTF8.self))
    }

    /// The part after the five cards lists a video already shown, the one after that nothing,
    /// and the third fails. The two that were followed counted as loaded though the attempt
    /// brought no card, so the next attempt took the second for a part come round again, ended
    /// the list at five and never asked for the third again.
    func testHistoryAsksAgainForAPartThatFailedBehindOnesWithNothingNew() {
        let items = historyItems()
        XCTAssertEqual(items.count, 8)
        serveHistory(page: 0, Array(items.prefix(5)), next: 1)
        serveHistory(page: 1, [items[0]], next: 2)
        serveHistory(page: 2, [], next: 3)
        injectFault(#"{"path":"/fixture/history?page=3","status":500}"#)

        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-library", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Liked Videos"].waitForExistence(timeout: 12))
        backOutToRail(app)
        selectRailTab(app, from: "home", to: "history")
        let first = app.buttons["grid_history_vid_tokyo_night"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let failing = "/fixture/history?page=3"
        func asked(_ times: Int, _ message: String, line: UInt = #line) {
            let reached = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in self.requestCount(failing) == times }, object: nil)
            XCTAssertEqual(XCTWaiter().wait(for: [reached], timeout: 8), .completed, message, line: line)
        }

        expectFocus(app, "grid_history_vid_tokyo_night", "Selecting History enters the list at its first card")
        press(.down)
        expectFocus(app, "grid_history_vid_rec_07", "Down reaches the fifth card, the last row")
        asked(1, "The last row asks for more, through to the part that fails")
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'grid_history_'"))
        XCTAssertEqual(cards.count, 5)

        serveHistory(page: 3, Array(items.suffix(3)), next: nil)
        press(.up)
        press(.down)
        asked(2, "Focus back on the last row asks for the failed part again")
        XCTAssertTrue(app.buttons["grid_history_vid_swift_tvos"].waitForExistence(timeout: 8), "Its cards arrive")
        XCTAssertEqual(cards.count, 8)
        capture("history_failed_part_asked_again")
    }

    func testSignedInHomeSavesPreparationForTheFirstFocusMove() {
        checkHomePreparation(
            home: ["--home-default"],
            first: "grid_home_recommendations_vid_alpine_4k", next: "grid_home_recommendations_vid_synth_lab"
        )
    }

    func testPlaylistHomeSavesPreparationForTheFirstFocusMove() {
        checkHomePreparation(
            home: ["--home-playlist", "PL_weekend"],
            first: "grid_home_pl_PL_weekend_vid_alpine_4k", next: "grid_home_pl_PL_weekend_vid_tokyo_night"
        )
    }

    private func checkHomePreparation(home: [String], first: String, next: String) {
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a",
                               "--reset-progress", "-autoplay_queue", "NO", "-sponsorblock_enabled", "NO"] + home
        app.launch()

        let resolves = "/v1/resolve/*"
        XCTAssertTrue(app.buttons[first].waitForExistence(timeout: 12))
        expectFocus(app, first, "Home focuses the first video automatically")
        Thread.sleep(forTimeInterval: 1) // Beyond the 500 ms dwell.
        XCTAssertEqual(requestCount(resolves), 0, "Launch focus must leave preparation available")

        press(.right)
        expectFocus(app, next, "Right reaches the next video")
        let prepared = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in self.requestCount(resolves) == 1 }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [prepared], timeout: 3), .completed)

        press(.playPause)
        XCTAssertTrue(app.descendants(matching: .any)["player_screen"].waitForExistence(timeout: 6))
        XCTAssertEqual(requestCount(resolves), 1, "Play reuses the selected card's stream")
    }

    func testRecommendedHomeLoadsAutomaticallyWithoutDuplicatesOrMovingFocus() {
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-default", "--reset-progress"]
        app.launch()

        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["Recommended"].exists)
        XCTAssertFalse(app.staticTexts["Latest from Subscriptions"].exists)
        XCTAssertFalse(app.staticTexts["Popular Right Now"].exists)
        XCTAssertFalse(app.buttons["home_recommendations_load_more"].exists)

        injectFault(#"{"path":"/fixture/recommendations","delayMs":4000}"#)
        expectFocus(app, "grid_home_recommendations_vid_alpine_4k", "Home starts on the first recommendation")
        press(.right)
        press(.right)
        press(.right)
        press(.down)
        expectFocus(app, "grid_home_recommendations_", "The final recommendation row is reachable")
        press(.right)
        press(.right)
        let focusedWhileLoading = focusedElement(app).identifier
        Thread.sleep(forTimeInterval: 4.5)

        XCTAssertEqual(focusedElement(app).identifier, focusedWhileLoading, "Appending recommendations keeps focus on its card")
        XCTAssertEqual(requestCount("/fixture/recommendations"), 2, "Repeated near-end focus starts only one continuation request")
        // The first two rows fill the screen, so the rows that arrived are under its lower edge.
        press(.down)
        XCTAssertNotEqual(focusedElement(app).identifier, focusedWhileLoading, "Down reaches the rows that arrived")
        XCTAssertGreaterThan(
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'grid_home_recommendations_'")).count,
            8,
            "The next recommendation page is in the grid"
        )
        XCTAssertEqual(
            app.buttons.matching(NSPredicate(format: "identifier == 'grid_home_recommendations_vid_rec_01'")).count,
            1,
            "The video overlapped by two fixture pages appears once"
        )
        capture("yt_14_recommended_loaded_more")
    }

    func testEmptyRecommendationsAllowBrowsingDuringAutomaticRetry() {
        injectFault(#"{"path":"/fixture/recommendations?page=0","status":200,"body":{"items":[],"nextPage":1}}"#)
        injectFault(#"{"path":"/fixture/recommendations?page=1","status":503}"#)
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-default", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.buttons["home_chip_all"].waitForExistence(timeout: 8), "Browse before automatic retries run out")
        expectFocus(app, "home_chip_all", "The topic bar replaces the empty loading grid")
        press(.right)
        expectFocus(app, "home_chip_news", "Topics remain usable during retry")

        injectFault(#"{"path":"/fixture/recommendations?page=2","status":503,"delayMs":2500}"#)
        let before = requestCount("/fixture/recommendations")
        injectFault(#"{"path":"/fixture/recommendations?page=1","status":200,"body":{"items":[],"nextPage":2}}"#)
        let refilling = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in self.requestCount("/fixture/recommendations") >= before + 2 }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [refilling], timeout: 12), .completed)
        expectFocus(app, "home_chip_news", "Another empty page keeps the viewer on News while the next page loads")
        capture("yt_15_browsing_during_retry")

        injectFault(#"{"clear":true}"#)
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_rec_08"].waitForExistence(timeout: 12))
        expectFocus(app, "grid_home_recommendations_vid_rec_08", "The first recommendation takes focus when the retry succeeds")
        XCTAssertEqual(requestCount("/fixture/recommendations?page=0"), 1)
    }

    func testNoRecommendationsUsesTheBrowseFallbackAndFailureCanRetry() {
        var app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_b", "--home-default", "--reset-progress"]
        app.launch()
        XCTAssertTrue(app.buttons["home_chip_all"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["Latest from Subscriptions"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["Recommended"].exists)
        capture("yt_15_no_recommendations_fallback")
        app.terminate()

        injectFault(#"{"path":"/fixture/recommendations","status":500,"delayMs":4000}"#)
        app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-default", "--reset-progress"]
        app.launch()
        expectFocus(app, "home_recommendations_loading", "Loading recommendations hold Home focus before a delayed failure")
        XCTAssertFalse(app.buttons["home_chip_all"].exists, "The public-feed topic bar stays hidden while the request is pending")
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertFalse(app.buttons["home_chip_all"].exists, "The fallback does not appear before the recommendation request fails")
        let retry = app.buttons["retry_recommendations"]
        XCTAssertTrue(retry.waitForExistence(timeout: 12), "A failed recommendation request keeps Try Again")
        XCTAssertTrue(app.buttons["home_chip_all"].exists, "Failure keeps the public browse fallback")
        injectFault(#"{"clear":true}"#)
        for _ in 0..<3 where !retry.hasFocus { press(.down) }
        XCTAssertTrue(retry.hasFocus)
        press(.select)
        XCTAssertTrue(app.buttons["grid_home_recommendations_vid_alpine_4k"].waitForExistence(timeout: 12))
        expectFocus(app, "grid_home_recommendations_vid_alpine_4k", "The first recommendation takes focus when loading finishes")
        XCTAssertFalse(app.buttons["home_chip_all"].exists, "Loaded recommendations are Home's only feed")
    }
}

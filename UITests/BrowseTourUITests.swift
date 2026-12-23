import XCTest

/// Walks the browsing screens with real `XCUIRemote` presses against the fixture server, checks
/// where focus lands along the way, and saves a screenshot of each screen to `YT_UI_SHOTS` so the
/// screens can be reviewed side by side.
@MainActor
final class BrowseTourUITests: XCTestCase {
    private let cinemaID = "UC_cinema_fixture_000001"

    override func setUp() {
        super.setUp()
        post("/debug/reset", "{}")
    }

    nonisolated private func post(_ path: String, _ json: String) {
        var req = URLRequest(url: URL(string: fixtureURL + path)!)
        req.httpMethod = "POST"
        req.httpBody = Data(json.utf8)
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 3)
    }

    private func launch(signedIn: Bool, fixture: String? = nil, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // The scripted sign-in approval takes this long, so the waiting screen can be checked and
        // captured before it ends.
        app.launchEnvironment["YT_FIXTURE_APPROVAL_DELAY"] = "10"
        app.launchArguments = ["--fixture-url", fixture ?? fixtureURL]
            + (signedIn ? ["--auto-account", "acct_a"] : [])
            + ["--home-default", "--reset-progress"] + extra
        app.launch()
        if signedIn {
            let recommendation = app.buttons["grid_home_recommendations_vid_alpine_4k"]
            let fallback = app.buttons["home_chip_all"]
            let deadline = Date().addingTimeInterval(12)
            while Date() < deadline, !recommendation.exists, !fallback.exists {
                Thread.sleep(forTimeInterval: 0.2)
            }
            XCTAssertTrue(recommendation.exists || fallback.exists)
        } else {
            XCTAssertTrue(app.buttons["home_chip_all"].waitForExistence(timeout: 12))
        }
        Thread.sleep(forTimeInterval: 1.5)
        return app
    }

    private func capture(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: shotsDir.appendingPathComponent("\(name).png"))
    }

    private func press(_ button: XCUIRemote.Button, wait: TimeInterval = 0.7) {
        XCUIRemote.shared.press(button)
        Thread.sleep(forTimeInterval: wait)
    }

    private func focusedElement(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).element(matching: NSPredicate(format: "hasFocus == true"))
    }

    /// The focused control's identifier. Lists and menus focus a cell that wraps the control.
    private func focusedID(_ app: XCUIApplication) -> String {
        let el = focusedElement(app)
        guard el.waitForExistence(timeout: 2) else { return "" }
        if !el.identifier.isEmpty { return el.identifier }
        let identified = el.descendants(matching: .any).matching(NSPredicate(format: "identifier != ''")).firstMatch
        return identified.exists ? identified.identifier : ""
    }

    private func expectFocus(
        _ app: XCUIApplication, _ prefix: String, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(4)
        var last = ""
        repeat {
            last = focusedID(app)
            if last.hasPrefix(prefix) { return }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        XCTFail("\(message): focus is on \(last.isEmpty ? "<none>" : last), expected \(prefix)", file: file, line: line)
    }

    /// Presses `button` until focus is on the control identified by `id`.
    private func moveFocus(
        _ app: XCUIApplication, to id: String, pressing button: XCUIRemote.Button,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for _ in 0..<10 where focusedID(app) != id { press(button, wait: 0.5) }
        XCTAssertEqual(focusedID(app), id, file: file, line: line)
    }

    private func focusIsOn(_ app: XCUIApplication, label: String) -> Bool {
        let el = focusedElement(app)
        return el.label == label
            || el.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).count > 0
    }

    /// True while the system search keyboard (one of its keys) has focus.
    private func searchKeyboardHasFocus(_ app: XCUIApplication) -> Bool {
        let deadline = Date().addingTimeInterval(4)
        repeat {
            let el = focusedElement(app)
            if el.exists, el.elementType == .keyboard || el.elementType == .key
                || app.keyboards.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).count > 0 {
                return true
            }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        return false
    }

    private let railOrder = ["home", "subscriptions", "library", "history", "settings", "search"]

    /// Backs out to the rail from anywhere in a page, then selects `tab`, which closes the rail
    /// and puts focus in the section's page.
    private func openTab(_ app: XCUIApplication, _ tab: String, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<6 where !focusedID(app).hasPrefix("rail_") { press(.menu) }
        let current = String(focusedID(app).dropFirst("rail_".count))
        guard let from = railOrder.firstIndex(of: current), let to = railOrder.firstIndex(of: tab) else {
            XCTFail("Rail not focused before opening \(tab): focus is on \(focusedID(app))", file: file, line: line)
            return
        }
        for _ in 0..<abs(to - from) { press(to > from ? .down : .up, wait: 0.4) }
        press(.select, wait: 1.2)
    }

    /// Out to the rail and Right again, which enters the keyboard at its first key; "a" is then
    /// two keys along.
    private func enterSearchKeyboardAtItsFirstKey(_ app: XCUIApplication) {
        for _ in 0..<20 where !focusedID(app).hasPrefix("rail_") { press(.left, wait: 0.3) }
        press(.right)
        XCTAssertTrue(searchKeyboardHasFocus(app), "Right enters Search at its keyboard")
    }

    /// Holds Select on the focused card and moves to `item` in its menu.
    private func openCardMenu(_ app: XCUIApplication, item: String) {
        XCUIRemote.shared.press(.select, forDuration: 1.3)
        Thread.sleep(forTimeInterval: 1.0)
        for _ in 0..<4 where !focusIsOn(app, label: item) { press(.down, wait: 0.5) }
        XCTAssertTrue(focusIsOn(app, label: item), "Long-press menu offers \(item)")
    }

    /// Moving sideways along a shelf longer than the screen scrolls the shelf and never the page.
    /// The page used to scroll up and out of sight the first card past either edge of the screen.
    func testMovingAlongRelatedVideosKeepsThePageInPlace() {
        let app = launch(signedIn: true)
        // With chapters above them, the related videos are scrolled to the top of the page.
        walkAlongRelatedVideos(app)
        press(.menu, wait: 1.5)
        expectFocus(app, "grid_home_recommendations_vid_alpine_4k", "Back returns to the card on Home")
        // Without chapters, as on a livestream's page, they show where the page opens.
        moveFocus(app, to: "grid_home_recommendations_vid_tokyo_night", pressing: .right)
        walkAlongRelatedVideos(app)
    }

    /// Opens the focused card's video page and walks its related videos right and back.
    private func walkAlongRelatedVideos(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        openCardMenu(app, item: "Details")
        press(.select, wait: 2.0)
        expectFocus(app, "detail_play", "The video page opens on Play", file: file, line: line)
        for _ in 0..<4 where !focusedID(app).hasPrefix("card_related_") { press(.down) }
        expectFocus(app, "card_related_", "Down reaches the related videos", file: file, line: line)
        let first = focusedID(app)
        let rowTop = focusedElement(app).frame.minY
        let screen = app.windows.firstMatch.frame

        var seen = [first]
        for step in 1...6 {
            press(.right, wait: 0.8)
            let frame = focusedElement(app).frame
            seen.append(focusedID(app))
            XCTAssertEqual(frame.minY, rowTop, accuracy: 2, "Right \(step) keeps the row where it is on the page", file: file, line: line)
            XCTAssertTrue(frame.minX >= 0 && frame.maxX <= screen.maxX, "Right \(step) brings the focused card on screen", file: file, line: line)
        }
        XCTAssertGreaterThan(Set(seen).count, 5, "The shelf holds more cards than fit on screen", file: file, line: line)

        for _ in 1...6 { press(.left, wait: 0.8) }
        expectFocus(app, first, "Left returns to the first related video", file: file, line: line)
        XCTAssertEqual(focusedElement(app).frame.minY, rowTop, accuracy: 2, "The row is still where it was", file: file, line: line)
    }

    func testDetailsChannelRetriesAfterServiceRecovers() {
        // A recommendation can name the channel without supplying an ID.
        post("/debug/fault", #"{"path":"/fixture/recommendations","status":200,"body":{"items":[{"id":"vid_alpine_4k","snippet":{"title":"Alpine","channelTitle":"Alpine Frame International Mountain Photography and Documentary Films"}}]}}"#)
        post("/debug/fault", #"{"path":"/youtubei/v1/player","status":503}"#)
        post("/debug/fault", #"{"path":"/youtubei/v1/next","status":503}"#)
        let app = launch(signedIn: true)
        openCardMenu(app, item: "Details")
        press(.select)
        expectFocus(app, "detail_play", "Details opens on Play")
        press(.right)
        expectFocus(app, "detail_channel", "The channel is available even without its ID")
        press(.select)
        let retry = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Try Again' AND label CONTAINS 'Alpine Frame'")).firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(retry.frame.minX, app.buttons["detail_play"].frame.maxX, "The focused channel pill must not cover Play")
        capture("channel_retry")
        post("/debug/fault", #"{"clear":true}"#)
        press(.select)
        expectFocus(app, "grid_chan_", "Try Again opens the channel after a 503")
        press(.menu)
        expectFocus(app, "detail_channel", "Back returns to the channel action")
    }

    func testDetailsCanOpenAnUnnamedChannelWhenBothLookupsFail() {
        post("/debug/fault", #"{"path":"/fixture/recommendations","status":200,"body":{"items":[{"id":"vid_alpine_4k","snippet":{"title":"Alpine","channelId":"\#(cinemaID)"}}]}}"#)
        post("/debug/fault", #"{"path":"/youtubei/v1/player","status":503}"#)
        post("/debug/fault", #"{"path":"/youtubei/v1/next","status":503}"#)
        let app = launch(signedIn: true)
        openCardMenu(app, item: "Details")
        press(.select)
        expectFocus(app, "detail_play", "Play stays available without details")
        press(.right)
        expectFocus(app, "detail_channel", "An ID alone is enough for channel navigation")
        capture("channel_unnamed")
        press(.select)
        expectFocus(app, "grid_chan_\(cinemaID)_", "The card's ID opens the right uploads")
    }

    func testLongPressMarksWatchedAndDismissesOnlyConfirmedRecommendations() {
        let app = launch(signedIn: true)
        let first = "grid_home_recommendations_vid_alpine_4k"
        let second = "grid_home_recommendations_vid_synth_lab"
        let feedback = "POST /fixture/not-interested"
        expectFocus(app, first, "Home opens on the first recommendation")
        capture("card_before_watched")
        openCardMenu(app, item: "Mark watched")
        capture("card_actions")
        press(.select)
        expectFocus(app, first, "Marking watched keeps the card in place")
        XCTAssertTrue(app.buttons[first].label.contains("Watched"))
        capture("card_watched")
        XCTAssertEqual(requestCounts()?[feedback] ?? 0, 0)
        XCTAssertEqual(requestCounts()?["/api/stats/playback"] ?? 0, 0)
        XCTAssertEqual(requestCounts()?["/api/stats/watchtime"] ?? 0, 0)

        post("/debug/fault", #"{"path":"/fixture/not-interested","status":503}"#)
        openCardMenu(app, item: "Not interested")
        XCTAssertEqual(requestCounts()?[feedback] ?? 0, 0, "Opening the menu sends nothing")
        press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons[first].exists)
        press(.select)
        expectFocus(app, first, "A failed request keeps the video available")

        post("/debug/fault", #"{"clear":true}"#)
        openCardMenu(app, item: "Not interested")
        press(.select)
        XCTAssertTrue(app.buttons[first].waitForNonExistence(timeout: 4))
        expectFocus(app, second, "The next recommendation takes the dismissed card’s place")
        XCTAssertEqual(requestCounts()?[feedback], 2)
        openTab(app, "history")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier ENDSWITH %@", "vid_alpine_4k"))
            .firstMatch.waitForExistence(timeout: 5))
        capture("history_watched")
    }

    func testSignedInBrowsing() {
        let app = launch(signedIn: true)
        let firstRecommendation = "grid_home_recommendations_vid_alpine_4k"
        let initialRecommendationY = app.buttons[firstRecommendation].frame.minY
        capture("01_home")

        expectFocus(app, firstRecommendation, "Recommended Home opens on its first card")
        capture("02_home_card_focused")
        // Right from the rail returns to the control focus left from, here on a page that has not
        // scrolled.
        press(.left)
        expectFocus(app, "rail_home", "Left from the first card opens the rail")
        press(.right)
        expectFocus(app, firstRecommendation, "Right from the rail returns to the card on a fresh page")
        press(.right, wait: 0.5)
        press(.right, wait: 0.5)
        let thirdCard = focusedID(app)
        XCTAssertTrue(thirdCard.hasPrefix("grid_home_recommendations_") && thirdCard != firstRecommendation)
        press(.menu)
        expectFocus(app, "rail_home", "Back at the page's root opens the rail")
        press(.right)
        expectFocus(app, thirdCard, "Right returns to the third card after Back")
        moveFocus(app, to: firstRecommendation, pressing: .left)

        // The first two rows fit on the screen whole; the third brings its own row to the top.
        press(.down)
        press(.down)
        expectFocus(app, "grid_home_recommendations_", "Down reaches the next recommendation rows")
        let lowerCard = focusedID(app)
        capture("03_home_grid_scrolled")
        let firstCard = app.buttons[firstRecommendation]
        XCTAssertTrue(!firstCard.exists || firstCard.frame.minY < initialRecommendationY, "The page has scrolled")
        press(.left)
        expectFocus(app, "rail_home", "Left from the recommendation grid opens the rail")
        press(.right)
        expectFocus(app, lowerCard, "Right from the rail returns to the recommendation card")
        moveFocus(app, to: firstRecommendation, pressing: .up)
        capture("03b_home_back_on_first_row")

        openCardMenu(app, item: "Details")
        capture("04_card_menu")
        press(.select, wait: 2.5)
        expectFocus(app, "detail_play", "The video page opens on Play")
        capture("05_video_detail")
        moveFocus(app, to: "detail_like", pressing: .right)
        // Up returns to the action Down left from, not to Play under the first chapter.
        press(.down)
        expectFocus(app, "detail_chapter_0", "Down from Like enters the chapters at the first one")
        press(.up)
        expectFocus(app, "detail_like", "Up from the chapters returns to Like")
        moveFocus(app, to: "detail_play", pressing: .left)
        press(.down)
        expectFocus(app, "detail_chapter_0", "Down from Play enters the chapters at the first one")
        capture("06_video_detail_chapters")
        press(.right, wait: 0.5)
        press(.right, wait: 0.5)
        let chapter = focusedID(app)
        XCTAssertNotEqual(chapter, "detail_chapter_0")
        press(.down)
        expectFocus(app, "card_related_", "Down from chapters reaches related videos")
        capture("07_video_detail_related")
        press(.up)
        expectFocus(app, chapter, "Up from related videos returns to the chapter it left")
        press(.down)
        press(.right, wait: 0.5)
        let related = focusedID(app)
        XCTAssertTrue(related.hasPrefix("card_related_"))
        // The page keeps its related videos while another page covers it.
        openCardMenu(app, item: "Details")
        press(.select, wait: 2.5)
        expectFocus(app, "detail_play", "A related video's page opens on Play")
        press(.menu, wait: 1.5)
        expectFocus(app, related, "Back from a related video's page returns to its card")
        // The same by way of the rail: Back there returns to the page, and Back again to the card.
        openCardMenu(app, item: "Details")
        press(.select, wait: 2.5)
        expectFocus(app, "detail_play", "The related video's page opens on Play again")
        press(.left)
        expectFocus(app, "rail_home", "Left from Play opens the rail")
        press(.menu, wait: 1.5)
        expectFocus(app, "detail_play", "Back on the rail returns to the related video's page")
        press(.menu, wait: 1.5)
        expectFocus(app, related, "Back then returns to the related card")
        press(.menu, wait: 1.5)

        openCardMenu(app, item: "Open Channel")
        press(.select, wait: 2.5)
        expectFocus(app, "grid_chan_", "The channel page opens on its first upload")
        let channelHeader = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "subscribers")).firstMatch
        XCTAssertTrue(channelHeader.exists && channelHeader.frame.minY > 0, "The channel page opens showing its header, not scrolled past it")
        capture("08_channel")
        press(.menu, wait: 1.5)

        let frameBeforeRail = firstCard.frame
        press(.left)
        expectFocus(app, "rail_home", "Left from the first card opens the rail on the current section")
        XCTAssertEqual(firstCard.frame, frameBeforeRail, "Opening the rail does not move the page")
        capture("10_rail_expanded")
        press(.down, wait: 0.5)
        expectFocus(app, "rail_subscriptions", "Down moves through the open rail")
        capture("11_rail_other_row_focused")
        press(.up, wait: 0.5)
        press(.right)
        expectFocus(app, firstRecommendation, "Right from the rail returns to the card it was left from")
        capture("11b_rail_closed")
    }

    func testSettingsPages() {
        let app = launch(signedIn: true)

        openTab(app, "settings")
        expectFocus(app, "settings_account", "Selecting Settings enters it at its first row")
        capture("23_settings")
        press(.select, wait: 1.5)
        expectFocus(app, "account_acct_a", "Signed in, the account screen opens on the account in use")
        capture("24_settings_account")
        press(.menu, wait: 1.2)
        expectFocus(app, "settings_account", "Back returns to the Account row")

        moveFocus(app, to: "settings_toggle_hide_live", pressing: .down)
        capture("26_settings_toggle_focused")
        press(.left)
        expectFocus(app, "rail_settings", "Left from a settings row opens the rail")
        press(.right)
        expectFocus(app, "settings_toggle_hide_live", "Right from the rail returns to the row it was left from")
        // The row is remembered whatever happens in the rail in between.
        press(.left)
        press(.up, wait: 0.5)
        press(.down, wait: 0.5)
        press(.right)
        expectFocus(app, "settings_toggle_hide_live", "Right returns to the row after moving within the rail")

        moveFocus(app, to: "settings_sponsorblock_categories", pressing: .down)
        press(.select, wait: 1.5)
        capture("27_settings_sponsorblock")
        press(.menu, wait: 1.2)
        expectFocus(app, "settings_sponsorblock_categories", "Back returns to the row that was opened, not the first row")

        moveFocus(app, to: "settings_hdr", pressing: .down)
        capture("28_settings_hdr")
        press(.select, wait: 1.5)
        capture("29_settings_hdr_options")
        press(.menu, wait: 1.2)
        expectFocus(app, "settings_hdr", "Back returns to the HDR setting")

        moveFocus(app, to: "settings_diagnostics", pressing: .down)
        capture("30_settings_bottom")
        press(.select, wait: 1.5)
        expectFocus(app, "diagnostics_refresh", "Diagnostics opens on a harmless row, not on clearing the cache")
        capture("32_settings_diagnostics")
        press(.menu, wait: 1.2)
        expectFocus(app, "settings_diagnostics", "Back returns to the Diagnostics row")
        press(.menu)
        expectFocus(app, "rail_settings", "Back from the list returns to the rail")

        // Back on the rail over a pushed settings page returns to the row it left; the page stays.
        press(.right)
        press(.select, wait: 1.5)
        expectFocus(app, "diagnostics_refresh", "Right and Select open Diagnostics again")
        press(.left)
        expectFocus(app, "rail_settings", "Left from a pushed settings page opens the rail")
        press(.menu, wait: 1.5)
        expectFocus(app, "diagnostics_refresh", "Back on the rail returns to the Diagnostics row it left")
        XCTAssertEqual(app.state, .runningForeground, "Back on the rail over a pushed page does not leave the app")
        press(.menu, wait: 1.2)
        expectFocus(app, "settings_diagnostics", "Back then pops Diagnostics")
    }

    func testChannelWithNothingToFocusKeepsFocusAndBack() {
        let cinema = "/youtubei/v1/browse/\(cinemaID)"
        let app = launch(signedIn: false)
        press(.down)
        let card = "grid_home_feed_vid_alpine_4k"
        expectFocus(app, card, "Down from the topic bar reaches the first video")

        // The channel answers with no uploads. Its page has Try Again to hold focus; before, focus
        // fell to the rail and Back there left the app.
        post("/debug/fault", #"{"path":"\#(cinema)","status":200}"#)
        openCardMenu(app, item: "Open Channel")
        press(.select, wait: 2.5)
        XCTAssertTrue(app.staticTexts["No Videos"].waitForExistence(timeout: 5), "The channel has no uploads")
        expectFocus(app, "channel_retry", "An empty channel page keeps focus, on Try Again")
        // The reply does not name the channel, so the page keeps the name from the card.
        XCTAssertTrue(app.staticTexts["Alpine Frame"].exists, "The page keeps the channel's name")
        XCTAssertFalse(app.staticTexts["Channel"].exists, "The page is not titled Channel")
        capture("54_channel_empty")
        press(.menu, wait: 1.5)
        expectFocus(app, card, "Back returns to the card the channel was opened from")
        XCTAssertEqual(app.state, .runningForeground, "Back from an empty channel does not leave the app")

        // Only the continuation has a playable video. Retry must keep its place if that request failed.
        post("/debug/fault", #"{"path":"\#(cinema)","status":200,"body":{"continuationCommand":{"token":"older"}}}"#)
        post("/debug/fault", #"{"path":"/youtubei/v1/browse/","status":503}"#)
        openCardMenu(app, item: "Open Channel")
        press(.select, wait: 1.5)
        expectFocus(app, "channel_retry", "The empty first page keeps Retry reachable")
        post("/debug/fault", #"{"path":"\#(cinema)","status":503}"#)
        post("/debug/fault", #"{"path":"/youtubei/v1/browse/","status":200,"body":{"contents":[{"videoRenderer":{"videoId":"vid_alpine_4k","title":{"simpleText":"Alpine"}}}]}}"#)
        press(.select)
        expectFocus(app, "grid_chan_\(cinemaID)_vid_alpine_4k", "Retry follows the retained continuation")
        press(.menu, wait: 1.5)
        post("/debug/fault", #"{"clear":true}"#)

        // The channel takes three seconds to answer. The placeholder holds focus meanwhile, and
        // the first upload takes it when it comes.
        post("/debug/fault", #"{"path":"\#(cinema)","delayMs":3000}"#)
        openCardMenu(app, item: "Open Channel")
        press(.select, wait: 1.0)
        expectFocus(app, "channel_loading", "A loading channel page keeps focus")
        capture("55_channel_loading")
        expectFocus(app, "grid_chan_\(cinemaID)_", "The first upload takes focus when it loads")
        post("/debug/fault", #"{"clear":true}"#)

        // The rail is outside the page's stack. Back on it over a pushed page goes back to the
        // page, and never leaves the app.
        press(.left)
        expectFocus(app, "rail_home", "Left from the first upload opens the rail")
        press(.menu, wait: 1.0)
        expectFocus(app, "grid_chan_\(cinemaID)_", "Back on the rail returns to the pushed page")
        XCTAssertEqual(app.state, .runningForeground, "Back on the rail over a pushed page does not leave the app")
        press(.menu, wait: 1.5)
        expectFocus(app, card, "Back pops the channel and returns to its card")

        // Back while it is still loading.
        post("/debug/fault", #"{"path":"\#(cinema)","delayMs":4000}"#)
        openCardMenu(app, item: "Open Channel")
        press(.select, wait: 1.0)
        press(.menu, wait: 1.5)
        expectFocus(app, card, "Back from a loading channel returns to its card")
        XCTAssertEqual(app.state, .runningForeground)

        // The uploads arrive under a rail opened from the placeholder: Back closes the rail onto
        // them. It used to pop the channel and leave the rail open.
        openCardMenu(app, item: "Open Channel")
        press(.select, wait: 1.0)
        expectFocus(app, "channel_loading", "The loading channel page keeps focus")
        press(.left)
        expectFocus(app, "rail_home", "Left from the placeholder opens the rail")
        let upload = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "grid_chan_\(cinemaID)_")).firstMatch
        XCTAssertTrue(upload.waitForExistence(timeout: 10), "The uploads arrive under the rail")
        press(.menu, wait: 1.5)
        expectFocus(app, "grid_chan_\(cinemaID)_", "Back closes the rail onto the uploads that replaced the placeholder")
        press(.menu, wait: 1.5)
        expectFocus(app, card, "Back then pops the channel")
        post("/debug/fault", #"{"clear":true}"#)

        press(.select, wait: 0)
        XCTAssertTrue(app.descendants(matching: .any)["player_screen"].waitForExistence(timeout: 8), "Select on the card still starts playback")
    }

    func testSearchAndFailedStates() {
        post("/debug/fault", #"{"path":"/youtubei/v1/browse/\#(cinemaID)","status":500}"#)
        let app = launch(signedIn: false)

        // A channel whose page fails to load offers Try Again, already focused.
        press(.down)
        openCardMenu(app, item: "Open Channel")
        press(.select, wait: 2.5)
        expectFocus(app, "channel_retry", "A failed channel page focuses Try Again")
        capture("50_channel_failed")
        post("/debug/fault", #"{"clear":true}"#)
        press(.select, wait: 2.5)
        expectFocus(app, "grid_chan_", "Try Again loads the channel")
        press(.menu, wait: 1.5)

        // Search: results for "a", then none for "aq".
        openTab(app, "search")
        XCTAssertTrue(searchKeyboardHasFocus(app), "Selecting Search enters it at its keyboard")
        enterSearchKeyboardAtItsFirstKey(app)
        // From the rail the keyboard is entered at its first key; "a" is two keys along.
        press(.right, wait: 0.3)
        press(.right, wait: 0.3)
        press(.select, wait: 2.5)
        XCTAssertTrue(app.buttons["search_channel_\(cinemaID)"].waitForExistence(timeout: 5))
        capture("52_search_results")
        // Left from the keyboard opens the menu; Back closes it onto Clear Search, the query kept.
        for _ in 0..<3 { press(.left, wait: 0.4) }
        expectFocus(app, "rail_search", "Left from the keyboard's first key opens the menu")
        press(.menu, wait: 1.5)
        expectFocus(app, "search_clear", "Back closes the menu onto Clear Search under the keyboard")
        XCTAssertEqual(app.searchFields.firstMatch.value as? String, "a", "The query is kept")
        XCTAssertTrue(app.buttons["search_channel_\(cinemaID)"].exists, "The results are kept")
        press(.select, wait: 1.5)
        expectFocus(app, "grid_search_popular_", "Clear Search empties the query and focus moves to the first popular video")
    }

    /// Search results page as focus reaches their last row, and Down then moves onto the first new
    /// video. A Load More button under them kept focus at the bottom, so Up reached the last one.
    func testSearchResultsLoadTheirNextPageAsFocusReachesTheEnd() {
        let app = launch(signedIn: false)
        openTab(app, "search")
        enterSearchKeyboardAtItsFirstKey(app)
        press(.right, wait: 0.3)
        press(.right, wait: 0.3)
        press(.select, wait: 2.5)
        XCTAssertTrue(app.buttons["search_channel_\(cinemaID)"].waitForExistence(timeout: 5), "Searching \"a\" shows results")
        for _ in 0..<8 where !focusedID(app).hasPrefix("grid_search_") { press(.down, wait: 0.6) }
        expectFocus(app, "grid_search_", "Down from the keyboard reaches the videos")

        // The fixture serves 8 results a page, in rows of 4: Down through the first page's two
        // rows has to reach a third row of newly loaded videos, never a button.
        var visited: [String] = [focusedID(app)]
        for _ in 0..<4 {
            press(.down, wait: 1.5)
            let id = focusedID(app)
            if id != visited.last { visited.append(id) }
        }
        print("LOADMORE visited=\(visited)")
        XCTAssertFalse(app.buttons["search_load_more"].exists, "No Load More button under the results")
        XCTAssertTrue(visited.allSatisfy { $0.hasPrefix("grid_search_") && !$0.hasPrefix("grid_search_popular_") },
                      "Down stays on result videos: \(visited)")
        XCTAssertGreaterThanOrEqual(visited.count, 4, "Down reaches rows of newly loaded videos: \(visited)")
        capture("53_search_next_page")
    }

    func testHomeFeedWhenATopicFails() {
        // News fails. Every video of it is in another topic too, so the feed shows what loaded.
        post("/debug/fault", #"{"path":"/youtubei/v1/browse/UCYfdidRxbB8Qhf0Nx7ioOYw","status":500}"#)
        var app = launch(signedIn: false)
        let feedCards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'grid_home_feed_'"))
        XCTAssertTrue(feedCards.firstMatch.waitForExistence(timeout: 8), "The topics that loaded fill the feed")
        XCTAssertFalse(app.buttons["retry_home_feed"].exists, "A feed with videos shows no failure")
        XCTAssertFalse(app.buttons["home_offline_retry"].exists)

        // Music fails, and it had the only video that is not already on a shelf: the feed keeps
        // its heading and its place, and offers Try Again.
        post("/debug/fault", #"{"clear":true}"#)
        post("/debug/fault", #"{"path":"/fixture/recommendations","status":200,"body":{"items":[]}}"#)
        post("/debug/fault", #"{"path":"/youtubei/v1/browse/UC-9-kyTW8ZkZNDHQJ6FgpwQ","status":500}"#)
        app = launch(signedIn: true)
        let retry = app.buttons["retry_home_feed"]
        XCTAssertTrue(retry.waitForExistence(timeout: 8), "A feed with nothing to show offers Try Again")
        XCTAssertTrue(app.staticTexts["Popular Right Now"].exists, "The feed keeps its heading")
        XCTAssertFalse(app.staticTexts["Fault injected"].exists)
        press(.down)
        expectFocus(app, "card_subscriptions_", "Down from the topic bar reaches the shelf")
        press(.down)
        expectFocus(app, "retry_home_feed", "Down from the shelf reaches Try Again")
        capture("63_home_feed_failed")
        press(.left)
        expectFocus(app, "rail_home", "Left from Try Again opens the rail")
        press(.right)
        expectFocus(app, "retry_home_feed", "Right returns to Try Again")
        // The reload takes three seconds. Focus stays on the button, which says what it is doing,
        // and then moves to the first video the reload brought.
        post("/debug/fault", #"{"path":"/youtubei/v1/browse/UC-9-kyTW8ZkZNDHQJ6FgpwQ","delayMs":3000}"#)
        press(.select, wait: 1.0)
        expectFocus(app, "retry_home_feed", "While the feed reloads focus stays in the feed")
        XCTAssertEqual(retry.label, "Loading…")
        XCTAssertTrue(app.staticTexts["Popular Right Now"].exists, "The feed keeps its heading while it reloads")
        capture("64_home_feed_reloading")
        XCTAssertTrue(app.buttons["grid_home_feed_vid_guest_only"].waitForExistence(timeout: 8), "Try Again loads the feed")
        expectFocus(app, "grid_home_feed_vid_guest_only", "Focus moves to the first loaded video")
        XCTAssertFalse(retry.exists, "The failure is gone once the feed loads")
        capture("65_home_feed_recovered")
        post("/debug/fault", #"{"clear":true}"#)
    }

    /// The first video watched puts Continue Watching above the feed as the player closes. The
    /// page used to come back with that shelf half under the topic bar and the feed pushed down,
    /// and from a lower row it slid again half a second later. The played card's row stays where
    /// it was, with focus on the card; the first row makes room above it for the feed's heading.
    func testContinueWatchingArrivesAboveTheFeedWithoutMovingIt() {
        for row in 0...1 {
            // The row before left a video to continue, which the second launch must not start with.
            post("/debug/reset", "{}")
            let app = launch(signedIn: false)
            for _ in 0...row { press(.down) }
            let id = focusedID(app)
            XCTAssertTrue(id.hasPrefix("grid_home_feed_"), "Down from the topic bar reaches the feed's row \(row + 1)")
            let card = app.buttons[id]
            let top = card.frame.minY
            press(.select, wait: 0)
            XCTAssertTrue(app.descendants(matching: .any)["player_screen"].waitForExistence(timeout: 8), "Select plays the video")
            Thread.sleep(forTimeInterval: 9)
            press(.menu, wait: 0)
            let heading = app.staticTexts["Popular Right Now"]
            XCTAssertTrue(heading.waitForExistence(timeout: 4), "With Continue Watching above it the feed has its heading")
            // Looked at as soon as the shelf has arrived, and again once the page has settled: a
            // row that jumps and comes back has moved too.
            for moment in ["as Continue Watching arrives", "once the page has settled"] {
                if row == 0 {
                    XCTAssertEqual(heading.frame.minY, top, accuracy: 2, "The feed, heading first, is where its first row was, \(moment)")
                    // The feed's first row is as far under its heading as the shelf's cards are under theirs.
                    let shelfHeading = app.staticTexts["Continue Watching"]
                    let shelfCard = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'card_continue_watching_'")).firstMatch
                    XCTAssertTrue(shelfHeading.exists && shelfCard.exists, "Continue Watching is above the feed")
                    XCTAssertEqual(card.frame.minY - heading.frame.minY, shelfCard.frame.minY - shelfHeading.frame.minY, accuracy: 2,
                                   "The played card is right under the feed's heading, \(moment)")
                } else {
                    XCTAssertEqual(card.frame.minY, top, accuracy: 2, "A card in a lower row is where it was, \(moment)")
                }
                Thread.sleep(forTimeInterval: 2.5)
            }
            expectFocus(app, id, "Back returns to the card that was played")
            if row == 0 { capture("66_home_continue_watching_arrived") }
        }
    }

    func testLibraryFailedAndEmptyStates() {
        // The Playlists shelf fails: it keeps its place and offers Try Again.
        post("/debug/fault", #"{"path":"/youtube/v3/playlists","status":500}"#)
        let app = launch(signedIn: true)
        openTab(app, "library")
        let retryPlaylists = app.buttons["retry_library_playlists"]
        XCTAssertTrue(retryPlaylists.waitForExistence(timeout: 8), "A failed Playlists shelf stays, with Try Again")
        XCTAssertFalse(app.staticTexts["Fault injected"].exists)
        moveFocus(app, to: "retry_library_playlists", pressing: .up)
        capture("70_library_playlists_failed")
        post("/debug/fault", #"{"clear":true}"#)
        press(.select, wait: 2.5)
        XCTAssertTrue(app.buttons["playlist_PL_weekend"].waitForExistence(timeout: 8), "Try Again brings the playlists back")
        // While the shelves reload nothing in the page can hold focus, so it waits on the rail.
        openTab(app, "library")
        expectFocus(app, "playlist_PL_weekend", "Selecting Library enters it at the first playlist")

        // The playlist's videos fail: a sentence and Try Again (focused), never the raw response.
        post("/debug/fault", #"{"path":"/youtube/v3/playlistItems","status":500}"#)
        press(.select, wait: 2.5)
        expectFocus(app, "playlist_retry", "A failed playlist focuses Try Again, not Set as Home")
        let rawError = NSPredicate(format: "label CONTAINS[c] 'injected' OR label CONTAINS '{'")
        XCTAssertEqual(app.staticTexts.matching(rawError).count, 0, "The raw error is not shown")
        XCTAssertFalse(app.staticTexts["playlist_count"].exists, "A playlist that failed claims no videos")
        XCTAssertFalse(app.buttons["playlist_play_all"].isEnabled)
        capture("71_playlist_failed")
        post("/debug/fault", #"{"clear":true}"#)
        press(.select, wait: 2.5)
        XCTAssertTrue(app.buttons["grid_pl_PL_weekend_vid_alpine_4k"].waitForExistence(timeout: 5), "Try Again loads the playlist")
        XCTAssertEqual(app.staticTexts["playlist_count"].label, "3 videos")
        capture("72_playlist_recovered")
        press(.menu, wait: 1.5)

        // The playlist is empty: one statement of that, no count, nothing to play.
        post("/debug/fault", #"{"path":"/youtube/v3/playlistItems","status":200,"body":{"items":[]}}"#)
        expectFocus(app, "playlist_PL_weekend", "Back returns to the playlist's card")
        press(.select, wait: 2.5)
        XCTAssertTrue(app.staticTexts["This playlist is empty."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["playlist_count"].exists, "An empty playlist shows no count")
        XCTAssertFalse(app.buttons["playlist_play_all"].isEnabled, "An empty playlist has nothing to play")
        expectFocus(app, "playlist_set_home", "Focus rests on the action that still works")
        capture("73_playlist_empty")
        post("/debug/fault", #"{"clear":true}"#)
    }
}

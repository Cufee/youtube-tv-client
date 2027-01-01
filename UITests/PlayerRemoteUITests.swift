import XCTest

/// Player remote behavior driven by real `XCUIRemote` presses against the local fixture server:
/// the SponsorBlock Undo prompt, play and pause, seeking, chapters, and the player's panels.
/// Measured timings are printed as `PLAYER_TIMING` lines.
@MainActor
final class PlayerRemoteUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        post("/debug/reset", body: [:])
    }

    nonisolated private func post(_ path: String, body: [String: Any]) {
        guard let url = URL(string: fixtureURL + path) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 3)
    }

    private func capture(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: shotsDir.appendingPathComponent("\(name).png"))
    }

    private func press(_ button: XCUIRemote.Button, settle: TimeInterval = 0) {
        XCUIRemote.shared.press(button)
        if settle > 0 { Thread.sleep(forTimeInterval: settle) }
    }

    /// Launches signed-out Home and starts the first video with one Select press.
    private func launchAndPlayFirstVideo(autoplay: Bool = false, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--home-default", "--reset-progress"] + extra
        if autoplay { app.launchArguments += ["-autoplay_queue", "YES"] }
        app.launch()
        let allChip = app.buttons["home_chip_all"]
        XCTAssertTrue(allChip.waitForExistence(timeout: 15), "Home must load")
        Thread.sleep(forTimeInterval: 0.8)
        press(.down, settle: 0.5)
        press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["player_screen"].waitForExistence(timeout: 6), "Select must open the player")
        return app
    }

    /// Waits for the bar to hide by itself, which it does while the video plays. Back would hide
    /// it sooner, but leaves the video if the bar has already gone.
    private func letBarHide(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitFor(timeout: 8) { !hudVisible(app) }, "The bar hides by itself while playing", file: file, line: line)
        XCTAssertTrue(inPlayer(app), "Still in the video", file: file, line: line)
    }

    private func inPlayer(_ app: XCUIApplication) -> Bool { app.descendants(matching: .any)["player_screen"].exists }
    private func hudVisible(_ app: XCUIApplication) -> Bool { timeline(app).exists }

    private func timeline(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["player.timeline"]
    }

    private func isPaused(_ app: XCUIApplication) -> Bool {
        ((try? timeline(app).snapshot().value) as? String)?.contains("Paused") == true
    }

    @discardableResult
    private func waitFor(timeout: TimeInterval, poll: TimeInterval = 0.05, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: poll)
        } while Date() < deadline
        return condition()
    }

    /// The first timecode on the scrubber is elapsed time, or the pending target during a scrub.
    private func shownPosition(_ app: XCUIApplication, showingBar: Bool = false) -> Double? {
        let label = timeline(app)
        for _ in 0..<(showingBar ? 3 : 1) {
            if label.waitForExistence(timeout: 2), let text = (try? label.snapshot())?.value as? String,
               let range = text.range(of: #"\d+:\d{2}"#, options: .regularExpression) {
                let parts = text[range].split(separator: ":").compactMap { Double($0) }
                if parts.count == 2 { return parts[0] * 60 + parts[1] }
            }
            if showingBar, !hudVisible(app) { press(.up, settle: 0.3) }
        }
        return nil
    }

    private func report(_ name: String, _ seconds: Double?) {
        let value = seconds.map { String(format: "%.2f", $0) } ?? "never(>10s)"
        print("PLAYER_TIMING \(name)=\(value)")
    }

    /// Overlapping community submissions for one sponsor read, as SponsorBlock often returns.
    private func serveSponsorSegments() {
        post("/debug/sponsorblock", body: ["segments": [
            ["UUID": "fx-sponsor", "category": "sponsor", "actionType": "skip", "segment": [4.0, 12.0]],
            ["UUID": "fx-sponsor-dup", "category": "selfpromo", "actionType": "skip", "segment": [4.3, 11.5]],
            ["UUID": "fx-sponsor-2", "category": "sponsor", "actionType": "skip", "segment": [13.0, 18.0]],
        ]])
    }

    func testSelectUndoesSponsorSkip() {
        serveSponsorSegments()
        let app = launchAndPlayFirstVideo()

        let undo = app.staticTexts["Undo Skip: Sponsor"]
        XCTAssertTrue(undo.waitForExistence(timeout: 15), "Playback must reach the sponsor segment and show Undo")
        XCTAssertFalse(undo.hasFocus, "The prompt leaves Select with the player")
        capture("player_sb_01_undo_prompt")

        press(.select)
        XCTAssertTrue(waitFor(timeout: 2) { !undo.exists }, "Select must undo the skip and dismiss the prompt")
        let undoneAt = Date()
        // No new skip (which would show the prompt again) and no exit for the next 3 s.
        while Date().timeIntervalSince(undoneAt) < 3 {
            XCTAssertTrue(inPlayer(app), "Undoing must keep the video open")
            XCTAssertFalse(undo.exists, "The undone segment must not be skipped again")
            Thread.sleep(forTimeInterval: 0.2)
        }

        press(.up)
        XCTAssertTrue(waitFor(timeout: 2) { hudVisible(app) }, "Up must show the playback bar")
        let position = shownPosition(app)
        print("PLAYER_TIMING undoPositionAfter3s=\(position.map { String($0) } ?? "nil")")
        XCTAssertNotNil(position)
        XCTAssertLessThan(position ?? 99, 11.5, "Playback must continue inside the undone segment, not after it")
        capture("player_sb_02_after_undo")
    }

    func testBackLeavesPlayerDuringSponsorUndo() {
        serveSponsorSegments()
        let app = launchAndPlayFirstVideo()
        XCTAssertTrue(app.staticTexts["Undo Skip: Sponsor"].waitForExistence(timeout: 15))
        XCTAssertFalse(hudVisible(app))
        press(.menu)
        XCTAssertTrue(waitFor(timeout: 3) { !inPlayer(app) && app.buttons["home_chip_all"].exists })
        capture("player_sb_back_home")
    }

    func testBackClosesQueueDuringSponsorUndo() {
        post("/debug/sponsorblock", body: ["segments": [
            ["UUID": "queue", "category": "sponsor", "actionType": "skip", "segment": [4.0, 12.0]]
        ]])
        let app = launchAndPlayFirstVideo()
        XCTAssertTrue(app.staticTexts["Undo Skip: Sponsor"].waitForExistence(timeout: 15))
        press(.down)
        let queue = app.otherElements["player_panel"]
        XCTAssertTrue(queue.waitForExistence(timeout: 2))
        XCTAssertEqual(queue.label, "Queue")
        capture("player_sb_queue")
        press(.menu)
        XCTAssertTrue(waitFor(timeout: 2) { !queue.exists && inPlayer(app) })
        XCTAssertFalse(app.staticTexts["Undo Skip: Sponsor"].exists)
        XCTAssertGreaterThanOrEqual(shownPosition(app, showingBar: true) ?? -1, 12)
        capture("player_sb_back_from_queue")
    }

    func testBackLeavesPlayerAfterSponsorUndoExpires() {
        post("/debug/sponsorblock", body: ["segments": [
            ["UUID": "expires", "category": "sponsor", "actionType": "skip", "segment": [4.0, 8.0]]
        ]])
        let app = launchAndPlayFirstVideo()
        let undo = app.staticTexts["Undo Skip: Sponsor"]
        XCTAssertTrue(undo.waitForExistence(timeout: 15))
        XCTAssertTrue(waitFor(timeout: 8) { !undo.exists && !hudVisible(app) })
        XCTAssertTrue(inPlayer(app))
        press(.menu)
        XCTAssertTrue(waitFor(timeout: 4) { !inPlayer(app) && app.state == .runningForeground })
    }

    func testPausedTimelinePreviewsCancelsAndResumes() {
        let app = launchChapteredVideo()
        let timeline = timeline(app)
        let panel = app.otherElements["player_panel"]

        press(.select)
        XCTAssertTrue(waitFor(timeout: 2) { isPaused(app) }, "Select pauses the video and shows the bar")
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(timeline.hasFocus)
        capture("player_select_01_paused")

        press(.select)
        XCTAssertTrue(waitFor(timeout: 3) { !isPaused(app) }, "Select again plays the video")
        XCTAssertFalse(panel.exists, "Select on the paused video opens no panel")
        XCTAssertTrue(waitFor(timeout: 6) { !hudVisible(app) }, "The bar hides once the video plays again")

        press(.select)
        XCTAssertTrue(waitFor(timeout: 2) { isPaused(app) })
        guard let origin = shownPosition(app) else { return XCTFail("Missing paused time") }
        press(.right, settle: 0.8)
        XCTAssertEqual(shownPosition(app), origin + 10)
        XCTAssertTrue((timeline.value as? String)?.hasPrefix("Preview ") == true)
        press(.menu, settle: 0.4)
        XCTAssertEqual(shownPosition(app), origin)
        XCTAssertTrue(isPaused(app) && timeline.hasFocus)
        focusHUDButton(app, "Chapters")
        capture("player_select_02_bar_focused")
        press(.select)
        XCTAssertTrue(panel.waitForExistence(timeout: 2), "Select on a focused bar button opens its panel")
        press(.menu, settle: 0.6)
        press(.down, settle: 0.4)
        XCTAssertTrue(timeline.hasFocus)
        press(.right, settle: 0.4)
        press(.right, settle: 0.4)
        XCTAssertEqual(shownPosition(app), origin + 20)
        press(.select)
        XCTAssertTrue(waitFor(timeout: 5) { !timeline.exists })
        press(.up, settle: 0.5)
        XCTAssertTrue(waitFor(timeout: 2) { (shownPosition(app) ?? 0) > origin + 20 })
        press(.playPause, settle: 0.5)
        XCTAssertTrue(isPaused(app), "Play/Pause pauses after the first seek")
        XCTAssertTrue(timeline.hasFocus, "Expected timeline focus, got \(focused(app))")
        capture("player_after_commit_pause")
        guard let paused = shownPosition(app) else { return XCTFail("Missing position after Select") }
        press(.left, settle: 0.5)
        XCTAssertEqual(shownPosition(app), paused - 10)
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 5) { !timeline.exists })
        press(.up, settle: 0.5)
        XCTAssertEqual(shownPosition(app) ?? -1, paused - 9, accuracy: 3)
        XCTAssertFalse(isPaused(app))
    }

    // MARK: - Seeking and chapters (fixture's 10-minute chaptered video with storyboard sheets)

    /// The fixture's chapters, by start time.
    private let demoChapters: [(start: Double, title: String)] = [
        (0, "Cold Open"), (75, "Gear Check"), (190, "The Long Climb"), (330, "Storm Rolls In"), (455, "Summit"), (560, "Credits"),
    ]

    /// Plays the chaptered video. A slow stream starts at about 20× its 13 KB/s bitrate; once
    /// playing it drops to about 3× and every new request also waits 1.5 s, so a far seek has to
    /// wait for new data. Left at 20×, the player could load past a 4.5 s scan’s target before
    /// it began, and the seek landed at once with no wait to cover.
    private func launchChapteredVideo(slowStream: Bool = false) -> XCUIApplication {
        post("/debug/playback", body: ["profile": "chapters"])
        if slowStream {
            post("/debug/fault", body: ["path": "/media/chapters.mp4", "rateKBps": 250])
        }
        let app = launchAndPlayFirstVideo()
        // Wait for the picture: Up shows the bar only once playback has started.
        let started = waitFor(timeout: 30, poll: 1.0) {
            press(.up)
            return hudVisible(app) && (shownPosition(app) ?? 0) >= 1
        }
        XCTAssertTrue(started, "The chaptered video must start playing")
        letBarHide(app)
        if slowStream {
            post("/debug/fault", body: ["path": "/media/chapters.mp4", "rateKBps": 40, "delayMs": 1500])
        }
        return app
    }

    func testHeldRightScansDelayedStreamAndReleaseRestoresNormalPlayback() {
        let app = launchChapteredVideo(slowStream: true)
        press(.up)
        guard let start = shownPosition(app) else { return XCTFail("Missing position before scan") }
        press(.menu, settle: 0.4)
        // The host advances a preview while held and commits one seek on release.
        XCUIRemote.shared.press(.right, forDuration: 4.5)
        let releasedAt = Date()
        press(.up)
        XCTAssertTrue(waitFor(timeout: 40, poll: 0.4) {
            guard let position = shownPosition(app, showingBar: true) else { return false }
            return position - start > 40 + Date().timeIntervalSince(releasedAt)
                && !app.descendants(matching: .any)["player.buffering"].exists
        }, "Holding Right must advance far beyond a tap, even on a delayed stream")
        report("scanLandingAfterRelease", Date().timeIntervalSince(releasedAt))
        guard let landed = shownPosition(app, showingBar: true) else { return XCTFail("Missing scan position") }
        let measuredAt = Date()
        capture("player_seek_01_landing_delayed")
        XCTAssertTrue(waitFor(timeout: 10) { (shownPosition(app, showingBar: true) ?? 0) >= landed + 2 }, "Playback continues")
        guard let position = shownPosition(app, showingBar: true) else { return XCTFail("Missing playback position") }
        XCTAssertEqual(position - landed, Date().timeIntervalSince(measuredAt), accuracy: 2, "Release stops the scan")
        // The shared HUD names the video, not its chapter. Freeze the clock before opening
        // Chapters because the scan can land right next to a chapter boundary.
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 3) { isPaused(app) })
        guard let paused = shownPosition(app), let chapter = demoChapters.last(where: { $0.start <= paused }) else {
            return XCTFail("Missing chapter at the scanned-to time")
        }
        let panel = openPanel(app, from: "Chapters")
        let current = panel.buttons["chapter_\(Int(chapter.start))"]
        XCTAssertTrue(current.hasFocus && current.isSelected)
        XCTAssertTrue(current.label.contains(chapter.title))
        capture("player_seek_02_after_landing")
    }

    /// One walk through the chaptered video. The HUD opens Chapters and Back closes it and
    /// nothing more; Select on a chapter plays from its start; taps skip ten seconds and a held
    /// Left scans back; leaving the app pauses the video, and coming back shows it paused.
    func testChaptersSkipsScanBackAndLeavingTheAppPauses() {
        let app = launchChapteredVideo()
        press(.down, settle: 0.6)
        let queue = app.otherElements["player_panel"]
        XCTAssertEqual(queue.label, "Queue", "Down prefers Queue even with chapters")
        XCTAssertTrue(queue.buttons.firstMatch.hasFocus)
        press(.up, settle: 0.6)
        XCTAssertFalse(queue.exists)
        press(.up)
        let panel = openPanel(app, from: "Chapters")
        XCTAssertTrue(panel.buttons["chapter_0"].waitForExistence(timeout: 2))
        press(.menu, settle: 1.0)
        XCTAssertFalse(app.buttons["chapter_0"].exists, "Back closes the chapters")
        XCTAssertTrue(app.buttons["Chapters"].hasFocus, "Back returns to the HUD opener")
        XCTAssertTrue(inPlayer(app), "Back from chapters stays in the video")

        press(.select)
        let current = app.buttons["chapter_0"]
        XCTAssertTrue(current.waitForExistence(timeout: 2))
        XCTAssertTrue(waitFor(timeout: 2) { current.hasFocus }, "The playing chapter must take focus")
        XCTAssertTrue(current.isSelected, "The playing chapter is marked selected")
        XCTAssertFalse(app.buttons["chapter_75"].isSelected)
        Thread.sleep(forTimeInterval: 1.0)
        capture("player_chapters_01_panel")

        press(.right, settle: 0.4)
        press(.right, settle: 0.4)
        XCTAssertTrue(app.buttons["chapter_190"].hasFocus, "Right must move through the chapters")
        press(.select)
        XCTAssertTrue(waitFor(timeout: 2) { !app.buttons["chapter_190"].exists }, "Select must close the panel")
        Thread.sleep(forTimeInterval: 2.0)
        press(.up)
        XCTAssertTrue(waitFor(timeout: 2) { hudVisible(app) })
        let position = shownPosition(app) ?? 0
        let measuredAt = Date()
        print("PLAYER_TIMING chapterJumpPosition=\(position)")
        XCTAssertEqual(position, 192, accuracy: 3, "Select must play from the chapter's start")
        let selectedChapter = openPanel(app, from: "Chapters").buttons["chapter_190"]
        XCTAssertTrue(selectedChapter.isSelected && selectedChapter.hasFocus, "Chapters reopens on the new chapter")
        XCTAssertTrue(selectedChapter.label.contains("The Long Climb"))
        capture("player_chapters_02_after_jump")
        press(.menu, settle: 0.5)
        XCTAssertTrue(app.buttons["Chapters"].hasFocus)

        // With the bar gone, taps skip.
        letBarHide(app)

        press(.right, settle: 0.15)
        press(.right, settle: 2.0)
        press(.up)
        XCTAssertTrue(waitFor(timeout: 2) { hudVisible(app) })
        let afterTaps = shownPosition(app, showingBar: true) ?? 0
        // Playback continues while the remote opens Chapters and waits for the bar to hide.
        let elapsed = Date().timeIntervalSince(measuredAt)
        print("PLAYER_TIMING tapsFrom=\(position) to=\(afterTaps) elapsed=\(elapsed)")
        XCTAssertEqual(afterTaps - position - elapsed, 20, accuracy: 2, "Two taps must skip 20 s without scanning")
        letBarHide(app)

        XCUIRemote.shared.press(.left, forDuration: 2.0)
        press(.up)
        XCTAssertTrue(waitFor(timeout: 2) { hudVisible(app) })
        guard let afterScan = shownPosition(app, showingBar: true) else { return XCTFail("The bar shows the place after the scan") }
        capture("player_seek_03_scan_back")
        print("PLAYER_TIMING scanBackPosition=\(afterScan)")
        XCTAssertLessThan(afterScan, afterTaps - 8, "A held Left must scan backwards")

        letBarHide(app)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 3)
        app.activate()
        XCTAssertTrue(waitFor(timeout: 5) { hudVisible(app) }, "Coming back shows the bar over the paused video")
        XCTAssertTrue(isPaused(app), "Coming back says the video is paused")
        guard let paused = shownPosition(app) else { return XCTFail("Missing paused position on return") }
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(shownPosition(app), paused, "The video stays paused")
        press(.playPause, settle: 3.0)
        press(.up)
        XCTAssertTrue(waitFor(timeout: 2) { hudVisible(app) })
        XCTAssertGreaterThan(shownPosition(app) ?? 0, paused + 1, "One press of Play plays it again")
    }

    /// Shared option rows expose their user-facing title separately from the opaque option ID.
    private func focused(_ app: XCUIApplication) -> String {
        let element = app.descendants(matching: .any).element(matching: NSPredicate(format: "hasFocus == true"))
        guard element.waitForExistence(timeout: 2) else { return "" }
        if element.identifier.hasPrefix("player.option.") { return element.label }
        return element.identifier.isEmpty ? element.label : element.identifier
    }

    /// Transport buttons sit above the scrubber. Move towards the requested button, not past
    /// the row's ends (the custom buttons vary with the video).
    private func focusHUDButton(_ app: XCUIApplication, _ button: String) {
        let target = app.buttons[button]
        let current = app.buttons.matching(NSPredicate(format: "hasFocus == true")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 3), "\(button) must be on the bar")
        for _ in 0..<5 where !target.hasFocus {
            if timeline(app).hasFocus {
                press(.up, settle: 0.4)
            } else if current.waitForExistence(timeout: 2) {
                if target.hasFocus { break }
                press(current.frame.midX < target.frame.midX ? .right : .left, settle: 0.4)
            } else {
                capture("player_missing_focus")
                return XCTFail("No focused button on the playback bar")
            }
        }
        if !target.hasFocus { capture("player_unreachable_\(button)") }
        XCTAssertTrue(target.hasFocus, "Focus must reach \(button)")
    }

    private func openPanel(_ app: XCUIApplication, from button: String) -> XCUIElement {
        focusHUDButton(app, button)
        press(.select, settle: 1.2)
        return app.otherElements["player_panel"]
    }

    /// Back and Up close a card row onto the button that opened it.
    private func checkBackReturns(_ app: XCUIApplication, to button: String) {
        var panel = openPanel(app, from: button)
        XCTAssertTrue(panel.exists)
        press(.menu, settle: 1.0)
        XCTAssertFalse(panel.exists, "Back closes the panel that \(button) opened")
        XCTAssertTrue(waitFor(timeout: 2) { app.buttons[button].hasFocus }, "Back from an option must return to \(button)")

        panel = openPanel(app, from: button)
        press(.up)
        XCTAssertTrue(waitFor(timeout: 3) { !panel.exists && app.buttons[button].hasFocus })
    }

    /// The start, in seconds, that a fixture cue names at its end ("… at 0:04").
    private func cueStart(_ text: String) -> Double? {
        guard let stamp = text.split(separator: " ").last else { return nil }
        let parts = stamp.split(separator: ":").compactMap { Double($0) }
        return parts.count == 2 ? parts[0] * 60 + parts[1] : nil
    }

    func testOpenChannelBesideSettingsAndBackToTheVideoCard() {
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-default", "--reset-progress"]
        app.launch()
        let card = app.buttons["grid_home_recommendations_vid_alpine_4k"]
        XCTAssertTrue(waitFor(timeout: 15) { card.hasFocus })
        let upload = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'grid_chan_UC_cinema_fixture_000001_'")).firstMatch

        // Open it from Home, then again from the channel's own upload. One Back should still reach Home.
        for _ in 0..<2 {
            press(.select)
            XCTAssertTrue(waitFor(timeout: 15) { inPlayer(app) && !app.descendants(matching: .any)["player.loading"].exists })
            press(.up)
            focusHUDButton(app, optionsButton)
            press(.left)
            let channel = app.buttons["player.hud.leadingAction"]
            XCTAssertTrue(waitFor(timeout: 3) { channel.hasFocus })
            XCTAssertEqual(channel.label, "Open Channel")
            capture("player_open_channel")
            press(.select)
            XCTAssertTrue(waitFor(timeout: 10) { !inPlayer(app) && upload.exists && upload.hasFocus })
        }
        press(.menu)
        XCTAssertTrue(waitFor(timeout: 5) { card.hasFocus })
    }

    func testBackAndUpReturnToCustomPanelButtons() {
        let app = launchChapteredVideo()
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 5) { hudVisible(app) }, "Pausing shows the bar, which stays while paused")
        for button in ["Queue", "Chapters"] { checkBackReturns(app, to: button) }
    }

    // The rail behind the player has the same accessibility label, Settings.
    private let optionsButton = "gearshape"

    // An audio track can have the same name as a subtitle track.
    private func openSubtitles(_ app: XCUIApplication, tracks: [String], current: String) {
        focusHUDButton(app, optionsButton)
        press(.select, settle: 0.6)
        XCTAssertFalse(app.staticTexts["Audio"].exists, "A single soundtrack offers no choice")
        XCTAssertTrue(app.staticTexts["Subtitles"].exists)
        XCTAssertFalse(app.buttons["player.option.rate-1.0"].exists)
        let column = app.scrollViews.containing(.button, identifier: "player.option.sub-off").firstMatch
        XCTAssertTrue(column.waitForExistence(timeout: 2))
        let rows = column.buttons.allElementsBoundByIndex
        XCTAssertEqual(rows.map { String($0.label.prefix { $0 != "," }) }, ["Off"] + tracks)
        XCTAssertTrue(waitFor(timeout: 2) { focused(app).hasPrefix(current) }, "Subtitles opens on \(current)")
    }

    private func closeOptions(_ app: XCUIApplication, returningTo button: String) {
        press(.menu, settle: 0.5)
        XCTAssertFalse(app.staticTexts["Subtitles"].exists)
        XCTAssertTrue(waitFor(timeout: 2) { app.buttons[button].hasFocus }, "Back returns to \(button)")
    }

    func testInlineHDRKeepsQualityAndResumePoint() throws {
        // Count file opens. Promoting a prepared picture can also read the same file at
        // a nonzero offset to start audio, without changing the selected video.
        func checkLoads(sdr: Int, low: Int, hlg: Int, line: UInt = #line) throws {
            let counts = try XCTUnwrap(requestCounts(), line: line)
            XCTAssertEqual(counts["/media/sdr-tag.mp4#open", default: 0], sdr, line: line)
            XCTAssertEqual(counts["/media/low-tag.mp4#open", default: 0], low, line: line)
            XCTAssertEqual(counts["/media/hlg-tag.mp4#open", default: 0], hlg, line: line)
        }
        post("/debug/playback", body: ["profile": "hdr"])
        // UserDefaults parses a plist Boolean here. The string "NO" isn't a saved Bool.
        let app = launchAndPlayFirstVideo(extra: ["-allow_hdr", "<false/>"])
        XCTAssertTrue(waitFor(timeout: 15, poll: 1) {
            press(.up)
            return (shownPosition(app) ?? 0) >= 7
        })
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 5) { isPaused(app) })
        let left = shownPosition(app) ?? 0
        focusHUDButton(app, optionsButton)
        press(.select, settle: 1)
        let auto = app.buttons["player.option.quality-auto"]
        let hdr = app.buttons["player.option.quality-hdr"]
        XCTAssertTrue(auto.isSelected)
        if !auto.hasFocus { press(.right, settle: 0.5) }
        press(.down, settle: 0.5)
        XCTAssertEqual(hdr.label, "HDR: Off")
        XCTAssertTrue(hdr.hasFocus, "Before Off → Auto on an SDR output")
        try checkLoads(sdr: 1, low: 0, hlg: 0)
        capture("hdr_off")
        press(.select, settle: 1)
        XCTAssertEqual(hdr.label, "HDR: Auto (SDR)")
        XCTAssertTrue(hdr.hasFocus, "Off → Auto changes only the label, without reloading SDR")
        try checkLoads(sdr: 1, low: 0, hlg: 0)
        capture("hdr_auto")
        press(.down, settle: 0.5)
        press(.down, settle: 0.5)
        press(.select, settle: 2)
        XCTAssertTrue(app.buttons["player.option.quality-360p"].isSelected)
        try checkLoads(sdr: 1, low: 1, hlg: 0)
        press(.up, settle: 0.5)
        press(.select, settle: 2)
        XCTAssertTrue(app.buttons["player.option.quality-720p"].isSelected)
        try checkLoads(sdr: 2, low: 1, hlg: 0)
        press(.up, settle: 0.5)
        for (from, mode, quality) in [("Auto (SDR)", "On", "720p HDR"), ("On", "Off", "720p"), ("Off", "Auto (SDR)", "720p")] {
            XCTAssertEqual(hdr.label, "HDR: \(from)")
            XCTAssertTrue(hdr.hasFocus, "Before \(from) → \(mode)")
            press(.select, settle: 2)
            XCTAssertEqual(hdr.label, "HDR: \(mode)")
            let fixed = app.buttons["player.option.quality-720p"]
            XCTAssertTrue(fixed.isSelected)
            XCTAssertEqual(fixed.label, quality)
            XCTAssertTrue(hdr.hasFocus, "After \(from) → \(mode) at fixed \(quality)")
            try checkLoads(sdr: mode == "On" ? 2 : 3, low: 1, hlg: 1)
            capture("hdr_fixed_\(mode)")
        }
        press(.up, settle: 0.5)
        press(.select, settle: 1)
        XCTAssertTrue(auto.isSelected)
        try checkLoads(sdr: 3, low: 1, hlg: 1)
        let subtitles = app.buttons["player.option.sub-off"]
        press(.down, settle: 0.5)
        XCTAssertTrue(hdr.hasFocus)
        press(.left, settle: 0.5)
        XCTAssertTrue(subtitles.hasFocus, "Left can leave HDR for Subtitles")
        press(.right, settle: 0.5)
        if auto.hasFocus { press(.down, settle: 0.5) }
        XCTAssertTrue(hdr.hasFocus, "Back closes Settings with HDR focused")
        closeOptions(app, returningTo: optionsButton)
        press(.select, settle: 1)
        XCTAssertTrue(subtitles.hasFocus, "Reopening starts on Subtitles, not the last quality row")
        closeOptions(app, returningTo: optionsButton)
        XCTAssertTrue(isPaused(app))
        press(.menu, settle: 1)
        if inPlayer(app) { press(.menu, settle: 1) }
        XCTAssertFalse(inPlayer(app))
        press(.select, settle: 2)
        XCTAssertTrue(inPlayer(app))
        press(.playPause, settle: 0.7)
        let resumed = shownPosition(app) ?? 0
        try checkLoads(sdr: 4, low: 1, hlg: 1)
        XCTAssertGreaterThanOrEqual(resumed, left - 1)
        XCTAssertLessThan(resumed, left + 5)
    }

    func testManualHLSQualityOpensOnlyTheRequestedVideoAndKeepsFocus() throws {
        post("/debug/playback", body: ["profile": "hls-quality"])
        let app = launchAndPlayFirstVideo()
        XCTAssertTrue(waitFor(timeout: 10, poll: 0.5) {
            press(.up)
            return hudVisible(app) && (shownPosition(app) ?? 0) >= 1
        })
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 5) { isPaused(app) })
        let pausedAt = try XCTUnwrap(shownPosition(app))
        focusHUDButton(app, optionsButton)
        press(.select, settle: 0.6)
        let auto = app.buttons["player.option.quality-auto"]
        XCTAssertTrue(auto.waitForExistence(timeout: 3))
        for _ in 0..<2 where !auto.hasFocus { press(.right, settle: 0.4) }
        XCTAssertTrue(auto.hasFocus)
        press(.down, settle: 0.4)
        for (height, other, direction) in [(720, 1080, XCUIRemote.Button.down), (1080, 720, .up)] {
            press(direction, settle: 0.4)
            let row = app.buttons["player.option.quality-\(height)p"]
            XCTAssertTrue(row.hasFocus)
            let expected = "/media/hls/quality_\(height).m3u8"
            let excluded = "/media/hls/quality_\(other).m3u8"
            let before = try XCTUnwrap(requestCounts())
            press(.select, settle: 0.6)
            XCTAssertTrue(waitFor(timeout: 4) {
                row.isSelected && row.hasFocus && (requestCounts()?[expected] ?? 0) > before[expected, default: 0]
            })
            let after = try XCTUnwrap(requestCounts())
            XCTAssertEqual(after[excluded, default: 0], before[excluded, default: 0])
            XCTAssertFalse(auto.isSelected)
            capture("quality_hls_\(height)")
        }
        press(.up, settle: 0.4)
        press(.select, settle: 0.6)
        XCTAssertTrue(waitFor(timeout: 3) { auto.isSelected && auto.hasFocus })
        closeOptions(app, returningTo: optionsButton)
        XCTAssertTrue(isPaused(app))
        XCTAssertEqual(shownPosition(app) ?? -1, pausedAt, accuracy: 1)
    }

    func testSharedQualityColumnSelectsFixedAndAutoInPlace() {
        let app = launchAndPlayFirstVideo()
        XCTAssertTrue(waitFor(timeout: 10, poll: 0.5) {
            press(.up)
            return hudVisible(app) && (shownPosition(app) ?? 0) >= 1
        })
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 5) { isPaused(app) })
        XCTAssertFalse(app.buttons["Quality"].exists)
        guard let pausedAt = shownPosition(app) else { return XCTFail("Missing paused time") }
        focusHUDButton(app, optionsButton)
        XCTAssertEqual(app.buttons[optionsButton].label, "Settings")
        capture("player_settings_button")
        press(.select)
        let auto = app.buttons["player.option.quality-auto"]
        let fixed = app.buttons["player.option.quality-720p"]
        XCTAssertTrue(auto.waitForExistence(timeout: 3))
        XCTAssertTrue(auto.isSelected)
        XCTAssertFalse(app.buttons["player.option.quality-hdr"].exists)
        XCTAssertFalse(app.staticTexts["Audio"].exists)
        XCTAssertTrue(app.staticTexts["Subtitles"].exists)
        XCTAssertFalse(app.buttons["player.option.rate-1.0"].exists)
        XCTAssertTrue(app.staticTexts["Quality"].exists)
        XCTAssertTrue(app.buttons["player.option.quality-1080p"].exists)
        press(.down, settle: 0.4)
        press(.select, settle: 0.6)
        let caption = app.staticTexts["player_caption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 3))
        XCTAssertLessThan(caption.frame.maxY, app.staticTexts["Quality"].frame.minY - 36)
        capture("quality_with_caption")
        press(.up, settle: 0.4)
        press(.right, settle: 0.4)
        capture("quality_auto")
        XCTAssertTrue(auto.hasFocus)
        // The default file is 1080p. Choosing 720p forces a reload with the panel open.
        press(.down, settle: 0.4)
        press(.down, settle: 0.4)
        XCTAssertTrue(fixed.hasFocus)
        press(.select, settle: 1)
        XCTAssertTrue(waitFor(timeout: 2) { fixed.isSelected && fixed.hasFocus && !auto.isSelected })
        capture("quality_fixed")
        press(.up, settle: 0.4)
        press(.up, settle: 0.4)
        press(.select, settle: 1)
        XCTAssertTrue(waitFor(timeout: 2) { auto.isSelected && auto.hasFocus && !fixed.isSelected })
        closeOptions(app, returningTo: optionsButton)
        // Open both controls on the same video, so a missing Quality column proves the menus differ.
        let speed = "Playback Speed 1×"
        focusHUDButton(app, speed)
        XCTAssertEqual(app.buttons[speed].label, speed)
        capture("player_speed_button")
        press(.select, settle: 0.6)
        XCTAssertTrue(app.staticTexts["Playback Speed"].exists)
        XCTAssertTrue(app.buttons["player.option.rate-1.0"].hasFocus)
        XCTAssertTrue(app.buttons["2×"].isHittable, "The final rate fits in the speed panel")
        for heading in ["Audio", "Subtitles", "Quality"] {
            XCTAssertFalse(app.staticTexts[heading].exists)
        }
        XCTAssertFalse(auto.exists)
        capture("player_speed_only")
        closeOptions(app, returningTo: speed)
        XCTAssertTrue(isPaused(app))
        XCTAssertEqual(shownPosition(app) ?? -1, pausedAt, accuracy: 1)
    }

    func testPlaybackSpeedOpensOnCurrentRateAndChangesInPlace() {
        let app = launchChapteredVideo()
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 5) { isPaused(app) })
        focusHUDButton(app, "Playback Speed 1×")
        press(.select, settle: 0.6)
        XCTAssertTrue(focused(app).hasPrefix("Normal"))
        press(.down, settle: 0.4)
        XCTAssertTrue(app.buttons["1.25×"].hasFocus)
        press(.select, settle: 0.4)
        XCTAssertTrue(focused(app).hasPrefix("1.25×"))
        closeOptions(app, returningTo: "Playback Speed 1.25×")
        press(.select, settle: 0.6)
        XCTAssertTrue(focused(app).hasPrefix("1.25×"), "The selected rate takes focus on reopening")
        press(.up, settle: 0.4)
        XCTAssertTrue(app.buttons["Normal"].hasFocus)
        press(.select, settle: 0.4)
        closeOptions(app, returningTo: "Playback Speed 1×")
    }

    func testSharedSubtitlesColumnChangesTracksInPlace() {
        let app = launchChapteredVideo()
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 5) { isPaused(app) })
        let tracks = ["English", "Español", "English (auto-generated)"]
        let caption = app.staticTexts["player_caption"]
        XCTAssertFalse(caption.exists, "Subtitles are off until one is chosen")

        openSubtitles(app, tracks: tracks, current: "Off")
        XCTAssertFalse(app.staticTexts["Quality"].exists, "The chaptered fixture is a single file")
        capture("player_subtitles_01_panel")

        press(.down, settle: 0.4)
        press(.down, settle: 0.4)
        XCTAssertTrue(app.buttons["Español"].hasFocus)
        press(.select, settle: 1.0)
        XCTAssertTrue(waitFor(timeout: 3) { caption.exists && caption.label.hasPrefix("Subtítulo de prueba") },
                      "The chosen track's cue shows at once, on the paused video")
        XCTAssertTrue(focused(app).hasPrefix("Español"), "Choosing a track keeps the panel open and focus on that track")
        closeOptions(app, returningTo: optionsButton)
        let paused = shownPosition(app) ?? -1
        XCTAssertEqual(cueStart(caption.label) ?? -1, (paused / 2).rounded(.down) * 2, accuracy: 2, "The cue is the one for the moment on screen")
        XCTAssertLessThan(caption.frame.maxY, app.buttons[optionsButton].frame.minY, "Subtitles sit above the bar")
        capture("player_subtitles_02_espanol")

        let first = caption.label
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 5) { caption.exists && caption.label != first }, "Cues follow the video as it plays")
        XCTAssertTrue(caption.label.hasPrefix("Subtítulo de prueba"))
        press(.playPause)
        XCTAssertTrue(waitFor(timeout: 5) { isPaused(app) }, "Play/Pause pauses again")

        openSubtitles(app, tracks: tracks, current: "Español")
        XCTAssertTrue(caption.exists, "The subtitle stays up while the panel is open")
        XCTAssertLessThan(caption.frame.maxY, app.staticTexts["Subtitles"].frame.minY - 36, "Subtitles sit above the panel's top padding")
        capture("player_subtitles_03_panel_over_subtitle")
        press(.down, settle: 0.4)
        XCTAssertTrue(app.buttons["English (auto-generated)"].hasFocus)
        press(.select, settle: 1.0)
        XCTAssertTrue(waitFor(timeout: 3) { caption.exists && caption.label.hasPrefix("fixture auto caption") }, "The auto-generated track replaces the Spanish one")

        for _ in 0..<3 { press(.up, settle: 0.4) }
        XCTAssertTrue(app.buttons["Off"].hasFocus)
        press(.select, settle: 1.0)
        XCTAssertTrue(waitFor(timeout: 2) { !caption.exists }, "Off takes the subtitles away")
        closeOptions(app, returningTo: optionsButton)
    }

    /// A stream's own subtitles, which YouTube's adaptive streams carry, sit above the playback
    /// bar and above an open panel, as a caption file's do. The player used to leave them to the
    /// video layer, which drew them at the bottom of the picture, under both. The fixture's HLS
    /// stream has an English track with two-second cues that name their start. The stream gives
    /// its subtitles as it plays, and the bar and its panels stay up while it is paused, so the
    /// test plays to get one and pauses to look.
    func testStreamSubtitlesSitAboveTheBarAndAnOpenPanel() {
        post("/debug/playback", body: ["profile": "hls"])
        let app = launchAndPlayFirstVideo()
        let started = waitFor(timeout: 30, poll: 1.0) {
            press(.up)
            return hudVisible(app) && (shownPosition(app) ?? 0) >= 1
        }
        XCTAssertTrue(started, "The stream must start playing")
        let caption = app.staticTexts["player_caption"]
        XCTAssertFalse(caption.exists, "Subtitles are off until one is chosen")
        func pause() {
            press(.playPause)
            XCTAssertTrue(waitFor(timeout: 5) { isPaused(app) }, "Play/Pause pauses")
        }
        func play() {
            press(.playPause)
            XCTAssertTrue(waitFor(timeout: 5) { !isPaused(app) }, "Play/Pause plays")
        }
        func choose(_ option: String) {
            openSubtitles(app, tracks: ["English"], current: option == "Off" ? "English" : "Off")
            press(option == "Off" ? .up : .down, settle: 0.4)
            XCTAssertEqual(focused(app), option)
            press(.select, settle: 1.0)
            closeOptions(app, returningTo: optionsButton)
        }

        pause()
        choose("English")
        play()
        XCTAssertTrue(waitFor(timeout: 6) { caption.exists && caption.label.hasPrefix("Stream subtitle") },
                      "The stream's subtitle shows as text the player draws")
        pause()
        XCTAssertTrue(caption.exists, "The subtitle stays up on the paused video")
        // Each cue names its start and lasts two seconds. The fixture's stream used to leave out
        // what ties its cues to its clock, and each showed 1.4 s early. The time shown is in
        // whole seconds, so a cue on time can read up to one second ahead of it.
        let cueStart = caption.label.split(separator: " ").last.map { $0.split(separator: ":").compactMap { Double($0) } } ?? []
        if cueStart.count == 2, let position = shownPosition(app) {
            XCTAssertLessThan(cueStart[0] * 60 + cueStart[1], position + 1, "The subtitle is the one for the time shown: \(caption.label) at \(position)")
        } else {
            XCTFail("The subtitle names its start: \(caption.label)")
        }
        XCTAssertLessThan(caption.frame.maxY, app.buttons[optionsButton].frame.minY, "Subtitles sit above the transport row")
        capture("player_stream_subtitles_01_above_bar")

        var panel = openPanel(app, from: "Queue")
        XCTAssertTrue(caption.exists, "The subtitle stays up while the Queue is open")
        XCTAssertLessThan(caption.frame.maxY, panel.frame.minY, "Subtitles sit above the Queue, not behind it")
        capture("player_stream_subtitles_02_above_queue")
        press(.menu, settle: 1.0)

        choose("Off")
        XCTAssertTrue(waitFor(timeout: 3) { !caption.exists }, "Off takes the subtitles away")
        play()
        Thread.sleep(forTimeInterval: 3)
        XCTAssertFalse(caption.exists, "Off shows none as the stream plays on")

        // The next video takes six seconds to arrive: the subtitle of the one left does not stay
        // up over the wait for it.
        pause()
        choose("English")
        play()
        XCTAssertTrue(waitFor(timeout: 6) { caption.exists }, "The subtitles are back on")
        pause()
        XCTAssertTrue(caption.exists)
        post("/debug/fault", body: ["path": "/v1/resolve/vid_synth_lab", "delayMs": 6000])
        panel = openPanel(app, from: "Queue")
        let next = panel.buttons.matching(NSPredicate(format: "label CONTAINS 'Inside Analog Tape Delays'")).firstMatch
        press(.right)
        XCTAssertTrue(waitFor(timeout: 2) { next.hasFocus }, "Right reaches the next video")
        press(.select)
        let wait = app.descendants(matching: .any)["player.loading"]
        XCTAssertTrue(wait.waitForExistence(timeout: 4), "The next video's wait shows")
        capture("player_stream_subtitles_03_next_video_wait")
        // For as long as the wait is up, however long that is: a subtitle counts only when the
        // wait was still there after it was seen, so the next video's own does not.
        var samples = 0
        var leaked = false
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            let shown = caption.exists
            guard wait.exists else { break }
            samples += 1
            if shown { leaked = true; break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertGreaterThan(samples, 0, "The wait was looked at while it was up")
        XCTAssertFalse(leaked, "The last video's subtitle does not stay up over the wait for the next")
        post("/debug/fault", body: ["clear": true])
    }

    /// Forced subtitles are the lines a film needs whatever the viewer chose, such as speech in
    /// another language. With subtitles off the player dropped them, where every other player
    /// shows them. They are not a track to choose.
    func testForcedSubtitlesShowWithSubtitlesOff() {
        post("/debug/playback", body: ["profile": "hls-forced"])
        let app = launchAndPlayFirstVideo()
        let caption = app.staticTexts["player_caption"]
        XCTAssertTrue(waitFor(timeout: 30, poll: 0.5) { caption.exists && caption.label.hasPrefix("Stream subtitle") },
                      "The stream's forced subtitles show without being chosen")
        capture("player_forced_subtitles_01_off")
        press(.up)
        XCTAssertTrue(waitFor(timeout: 4) { hudVisible(app) }, "Up shows the bar")
        openSubtitles(app, tracks: [], current: "Off")
        XCTAssertTrue(caption.exists, "Forced subtitles keep showing even with only Off in the column")
    }

    /// The reports the fixture's stats server took, in the order they arrived.
    nonisolated private func watchReports() -> [(kind: String, account: String?, credited: Bool, query: [String: String])] {
        guard let url = URL(string: fixtureURL + "/debug/stats") else { return [] }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var reports: [[String: Any]] = []
        URLSession.shared.dataTask(with: url) { data, _, _ in
            if let data, let stats = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                reports = stats["watchPings"] as? [[String: Any]] ?? []
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 3)
        return reports.map {
            ($0["kind"] as? String ?? "", $0["account"] as? String, $0["credited"] as? Bool ?? false, $0["query"] as? [String: String] ?? [:])
        }
    }

    /// From a page's card, opens the rail and selects a section.
    private func openSection(_ app: XCUIApplication, _ section: String, file: StaticString = #filePath, line: UInt = #line) {
        press(.left, settle: 0.8)
        for _ in 0..<8 where focused(app) != "rail_\(section)" {
            press(focused(app).hasPrefix("rail_") ? .down : .left, settle: 0.5)
        }
        XCTAssertEqual(focused(app), "rail_\(section)", "The rail reaches \(section)", file: file, line: line)
        press(.select, settle: 1.0)
    }

    /// A video the account plays is reported to its YouTube watch history: the start, then the
    /// stretches watched up to the pause and the exit. It is then first in History with its
    /// progress, Settings says it was reported, and after the places saved on this Apple TV are
    /// gone, as on another device, the video still shows its progress and resumes where it was
    /// left, from the place YouTube has. A signed-out viewer's watching is reported to nobody.
    func testAWatchedVideoReachesTheAccountsHistoryAndResumesFromIt() {
        var app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-default", "--reset-progress"]
        app.launch()
        let homeCard = app.buttons["grid_home_recommendations_vid_alpine_4k"]
        XCTAssertTrue(homeCard.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 1.0)
        press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["player_screen"].waitForExistence(timeout: 6), "Select plays the video")
        capture("watch_report_01_playing")

        // Pause once a few seconds have played, then leave.
        XCTAssertTrue(waitFor(timeout: 20, poll: 0.5) { !app.descendants(matching: .any)["player.loading"].exists }, "The video starts")
        Thread.sleep(forTimeInterval: 7)
        press(.select, settle: 1.0)
        let pausedAt = shownPosition(app) ?? 0
        XCTAssertGreaterThanOrEqual(pausedAt, 4, "Select pauses with the bar up, some seconds in")
        capture("watch_report_02_paused")
        press(.menu, settle: 1.0)
        if inPlayer(app) { press(.menu, settle: 1.0) }
        XCTAssertTrue(waitFor(timeout: 4) { homeCard.hasFocus }, "Back returns to the card")

        var reports: [(kind: String, account: String?, credited: Bool, query: [String: String])] = []
        XCTAssertTrue(waitFor(timeout: 6, poll: 0.5) {
            reports = watchReports()
            return (reports.last.flatMap { Double($0.query["et"] ?? "") } ?? 0) >= pausedAt - 1
        }, "The place the viewer left at is reported: \(reports.map { "\($0.kind) \($0.query["et"] ?? "")" })")
        XCTAssertEqual(reports.first?.kind, "playback", "The first report starts the history entry")
        XCTAssertTrue(reports.dropFirst().allSatisfy { $0.kind == "watchtime" }, "Then come the stretches watched")
        XCTAssertGreaterThanOrEqual(reports.count, 3, "The start, the first frames and the pause are reported")
        XCTAssertTrue(reports.allSatisfy { $0.credited && $0.account == "acct_a" && $0.query["docid"] == "vid_alpine_4k" },
                      "Every report carries what YouTube credits the watch to the account by")
        XCTAssertEqual(Set(reports.compactMap { $0.query["cpn"] }).count, 1, "One playing, one name for it")
        let left = reports.last.flatMap { Double($0.query["et"] ?? "") } ?? 0

        // History lists it first, with its progress.
        // Selecting a section on the rail enters it.
        openSection(app, "history")
        Thread.sleep(forTimeInterval: 1.0)
        let historyCard = app.buttons["grid_history_vid_alpine_4k"]
        XCTAssertTrue(waitFor(timeout: 6) { historyCard.hasFocus }, "The video just watched is first in History: \(focused(app))")
        XCTAssertTrue(historyCard.label.contains("Watched") || historyCard.label.contains("left"),
                      "Its card says how far it was watched: \(historyCard.label)")
        capture("watch_report_03_history_first")

        // Settings says so, under the account.
        // Selecting a section on the rail enters it.
        openSection(app, "settings")
        Thread.sleep(forTimeInterval: 1.0)
        let reported = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Watch history: reported")).firstMatch
        XCTAssertTrue(reported.waitForExistence(timeout: 4), "Settings says the watch was reported")
        capture("watch_report_04_settings_reported")
        app.terminate()

        // As on another device: nothing saved here, so the place is the one YouTube has.
        app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-default", "--reset-progress"]
        app.launch()
        XCTAssertTrue(homeCard.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(homeCard.label.contains("Watched") || homeCard.label.contains("left"),
                      "The card shows the progress YouTube has for the account: \(homeCard.label)")
        capture("watch_report_05_progress_from_youtube")
        press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["player_screen"].waitForExistence(timeout: 6))
        XCTAssertTrue(waitFor(timeout: 20, poll: 0.5) { !app.descendants(matching: .any)["player.loading"].exists })
        press(.select, settle: 1.0)
        let resumedAt = shownPosition(app) ?? 0
        XCTAssertGreaterThanOrEqual(resumedAt, left - 1, "The video resumes where it was left, not at its start")
        XCTAssertLessThan(resumedAt, left + 6)
        capture("watch_report_06_resumed_from_youtube")
        app.terminate()

        // Signed out, playing reports nothing.
        let before = watchReports().count
        app = launchAndPlayFirstVideo()
        XCTAssertTrue(waitFor(timeout: 20, poll: 0.5) { !app.descendants(matching: .any)["player.loading"].exists })
        Thread.sleep(forTimeInterval: 4)
        press(.select, settle: 1.0)
        press(.menu, settle: 1.0)
        if inPlayer(app) { press(.menu, settle: 1.0) }
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(watchReports().count, before, "A signed-out viewer's watching is reported to nobody")
    }

    /// The wait before the first frame says what is happening and how to leave, and Back cancels
    /// it onto the card. A failed start names the failure for VoiceOver along with Retry, which
    /// has focus.
    func testPlaybackWaitThenFailureFocusesRetry() {
        // The stream takes six seconds to arrive, so the wait stays up.
        post("/debug/fault", body: ["path": "/v1/resolve/vid_alpine_4k", "delayMs": 6000])
        let app = XCUIApplication()
        app.launchArguments = ["--fixture-url", fixtureURL, "--auto-account", "acct_a", "--home-default", "--reset-progress"]
        app.launch()
        let card = app.buttons["grid_home_recommendations_vid_alpine_4k"]
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 1.0)
        press(.select)
        let wait = app.descendants(matching: .any)["player.loading"]
        XCTAssertTrue(wait.waitForExistence(timeout: 4), "The player is waiting for its first frame")
        XCTAssertTrue(app.staticTexts["Starting video…"].waitForExistence(timeout: 3), "A slow start shows the status")
        XCTAssertTrue(app.staticTexts["Back to cancel"].exists, "The wait explains how to leave")
        capture("player_wait")
        press(.menu)
        XCTAssertTrue(waitFor(timeout: 4) { card.hasFocus }, "Back cancels the wait and returns to the card")

        post("/debug/fault", body: ["clear": true])
        post("/debug/fault", body: ["path": "/v1/resolve/vid_alpine_4k", "status": 503])
        press(.select)
        XCTAssertTrue(app.staticTexts["Couldn’t Play This Video"].waitForExistence(timeout: 8), "VoiceOver names the failure")
        XCTAssertTrue(app.buttons["Close"].exists)
        XCTAssertTrue(waitFor(timeout: 2) { app.buttons["Try Again"].hasFocus }, "Retry keeps focus")
        capture("player_error")
        post("/debug/fault", body: ["path": "/v1/resolve/vid_alpine_4k", "status": 403, "body": ["code": "login_required"]])
        press(.select)
        let message = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'requires sign-in'")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Try Again"].hasFocus)
        capture("player_sign_in_required")
        post("/debug/fault", body: ["clear": true])
        press(.select)
        XCTAssertTrue(waitFor(timeout: 15, poll: 1) {
            if !hudVisible(app) { press(.up, settle: 0.4) }
            return (shownPosition(app) ?? 0) > 0
        }, "Try Again starts the selected video once playback is available")
    }

    func testQueueStopsAfterOneVideoByDefault() {
        let app = launchAndPlayFirstVideo()
        XCTAssertTrue(waitFor(timeout: 35, poll: 0.5) { !inPlayer(app) }, "A natural end closes the player without advancing")
        XCTAssertTrue(app.buttons["grid_home_feed_vid_alpine_4k"].waitForExistence(timeout: 4))
    }

    /// Open Queue from the HUD on a video without chapters. The fixture's plain video lasts
    /// 20 seconds, so the walk is kept short.
    ///
    /// Then the video chosen there ends and offers the next one. Back on that card leaves the
    /// player for the page and the card the viewer started from; it used to leave the last frame
    /// up with nothing else on screen.
    func testQueueFocusesItsCardsAndBackOnUpNextLeavesThePlayer() {
        let app = launchAndPlayFirstVideo(autoplay: true)
        XCTAssertTrue(waitFor(timeout: 20, poll: 0.3) {
            press(.up, settle: 0.4)
            return hudVisible(app)
        }, "Up shows the HUD once playback starts")
        let panel = openPanel(app, from: "Queue")
        XCTAssertEqual(panel.label, "Queue")
        XCTAssertFalse(hudVisible(app), "The Queue replaces the HUD")
        XCTAssertFalse(panel.buttons["Done"].exists)
        let cards = panel.buttons
        XCTAssertGreaterThanOrEqual(cards.count, 2)
        let first = cards.element(boundBy: 0), second = cards.element(boundBy: 1)
        XCTAssertTrue(waitFor(timeout: 2) { first.hasFocus }, "The first card takes focus: not Done, and not nothing")
        XCTAssertTrue(first.label.contains("Dolomites Sunrise"))
        XCTAssertTrue(first.isSelected)
        XCTAssertTrue(second.label.contains("Inside Analog Tape Delays"))
        capture("player_queue_01_opened_from_hud")

        press(.right, settle: 0.5)
        XCTAssertTrue(second.hasFocus, "Right moves to the next card")
        press(.left, settle: 0.5)
        XCTAssertTrue(first.hasFocus, "Left moves back")
        press(.up, settle: 0.5)
        XCTAssertTrue(waitFor(timeout: 2) { !panel.exists && app.buttons["Queue"].hasFocus })
        press(.menu, settle: 0.5)
        press(.down, settle: 0.5)
        XCTAssertTrue(waitFor(timeout: 2) { first.hasFocus }, "Down opens Queue on the playing video")
        press(.right, settle: 0.4)
        press(.select)
        XCTAssertTrue(waitFor(timeout: 3) { !panel.exists }, "Select closes the Queue")
        // The wait before the picture names the video too, so the bar is asked for as well.
        let playing = waitFor(timeout: 15, poll: 1.0) {
            if !hudVisible(app) { press(.up, settle: 0.4) }
            return hudVisible(app) && app.staticTexts["Inside Analog Tape Delays & Modular Echoes"].exists
        }
        XCTAssertTrue(playing, "Select plays the focused card's video, which the bar then names")

        XCTAssertTrue(app.staticTexts["UP NEXT"].waitForExistence(timeout: 40), "The video ends and offers the next one")
        capture("player_up_next_01_card")
        press(.menu)
        XCTAssertTrue(waitFor(timeout: 4) { !inPlayer(app) }, "Back on the Up Next card leaves the player")
        XCTAssertTrue(
            waitFor(timeout: 4) { app.buttons["grid_home_feed_vid_alpine_4k"].hasFocus },
            "Focus returns to the card the viewer started from"
        )
        capture("player_up_next_02_back_on_the_page")
    }
}

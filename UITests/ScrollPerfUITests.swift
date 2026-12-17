import XCTest

/// A remote scrolling benchmark: Home's long feed against the
/// fixture server's `--catalog`, stepped through and then held, down and back up. The app's
/// `--frame-trace` times each pass as its own segment; the passes are four seconds apart.
@MainActor
final class ScrollPerfUITests: XCTestCase {
    /// Whether the fixture server has a long Home feed to scroll: a `--catalog` or a `--replay`.
    /// The standard fixture's Home has six videos, too few for the passes below.
    nonisolated private func servesLongFeed() -> Bool {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var health: [String: Any]?
        URLSession.shared.dataTask(with: URL(string: fixtureURL + "/healthz")!) { data, _, _ in
            health = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 3)
        return (health?["catalog"] as? Int ?? 0) > 0 || health?["replay"] as? Bool == true
    }

    private func focusedID(_ app: XCUIApplication) -> String {
        let el = app.descendants(matching: .any).element(matching: NSPredicate(format: "hasFocus == true"))
        guard el.waitForExistence(timeout: 2) else { return "" }
        return el.identifier
    }

    private func step(_ button: XCUIRemote.Button, times: Int) {
        for _ in 0..<times {
            XCUIRemote.shared.press(button)
        }
    }

    func testHomeRemoteScroll() throws {
        guard servesLongFeed() else {
            throw XCTSkip("Needs a long Home feed. Start the fixture server with --catalog 300")
        }
        let app = XCUIApplication()
        let recommended = ProcessInfo.processInfo.environment["YT_SCROLL_RECOMMENDED"] == "1"
        // Measure the public feed unless explicitly benchmarking Account A's recommendations.
        app.launchArguments = ["--fixture-url", fixtureURL,
                               "--home-default", "--reset-progress", "--frame-trace"]
            + (recommended ? ["--auto-account", "acct_a"] : [])
            + (ProcessInfo.processInfo.environment["YT_PROFILE"] == "1" ? ["--profile"] : [])
        app.launch()
        let prefix = recommended ? "grid_home_recommendations_" : "grid_home_feed_"
        let entry = recommended ? "grid_home_recommendations_vid_alpine_4k" : "home_chip_all"
        XCTAssertTrue(app.buttons[entry].waitForExistence(timeout: 15))
        // The feed has loaded and the first screen's artwork has arrived.
        let firstCard = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
        XCTAssertTrue(firstCard.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 4)

        // 1. Down through the feed one press at a time, artwork arriving as rows appear.
        step(.down, times: 24)
        XCTAssertTrue(focusedID(app).hasPrefix(prefix), "Focus left the feed going down")
        let deep = focusedID(app)
        Thread.sleep(forTimeInterval: 4)

        // 2. Back up the same rows, artwork already loaded.
        step(.up, times: 20)
        XCTAssertTrue(focusedID(app).hasPrefix(prefix), "Focus left the feed going up")
        XCTAssertNotEqual(focusedID(app), deep)
        Thread.sleep(forTimeInterval: 4)

        // 3. Hold Down: the remote repeats and speeds up, past rows not seen yet.
        XCUIRemote.shared.press(.down, forDuration: 5)
        XCTAssertTrue(focusedID(app).hasPrefix(prefix), "Focus left the feed holding down")
        Thread.sleep(forTimeInterval: 4)

        // 4. Hold Up back towards the top.
        XCUIRemote.shared.press(.up, forDuration: 5)
        Thread.sleep(forTimeInterval: 4)
    }
}

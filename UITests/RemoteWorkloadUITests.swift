import QuartzCore
import XCTest

/// Replays a remote-input sequence and records the duration and outcome of each step.
///
/// `YT_SEQ` is a JSON file such as `{"steps":[{"op":"launch"},{"op":"press","b":"down"}]}`.
/// `YT_SEQ_OUT` selects the JSONL output file. `YT_NET_CONTROL` optionally overrides the
/// fixture's loopback URL for `POST /debug/network` and other fixture controls.
@MainActor
final class RemoteWorkloadUITests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private var app = XCUIApplication()
    private var saved: [String: String] = [:]
    private var out: FileHandle?
    /// When each accessibility snapshot ran during the current step, as wall-clock [start, end].
    /// A snapshot costs the app main-thread time, so frames during one are the harness's, not the app's.
    private var probes: [[Double]] = []

    func testReplaySequence() throws {
        guard let seqPath = env["YT_SEQ"] else { throw XCTSkip("Set YT_SEQ to a remote-input JSON file") }
        let doc = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: seqPath))) as? [String: Any]
        let steps = try XCTUnwrap(doc?["steps"] as? [[String: Any]])
        let outPath = env["YT_SEQ_OUT"] ?? NSTemporaryDirectory() + "workload-out.jsonl"
        FileManager.default.createFile(atPath: outPath, contents: nil)
        out = FileHandle(forWritingAtPath: outPath)
        defer { try? out?.close() }

        for (i, step) in steps.enumerated() {
            let op = step["op"] as? String ?? ""
            let start = Date()
            let mediaStart = CACurrentMediaTime()
            var result: [String: Any] = [:]
            probes = []
            run(op, step, into: &result)
            if !probes.isEmpty { result["probes"] = probes }
            result["i"] = i
            result["op"] = op
            if let label = step["label"] { result["label"] = label }
            result["t"] = start.timeIntervalSince1970
            result["mt"] = mediaStart
            result["dur"] = Date().timeIntervalSince(start)
            write(result)
            if op != "terminate", op != "home", (step["probe"] as? Bool ?? Self.checksAppState.contains(op)) {
                // A step that waited on the app also checks it is still up; a crash ends the run.
                if app.state != .runningForeground {
                    write(["i": i, "op": "crash", "t": Date().timeIntervalSince1970, "state": app.state.rawValue])
                    return
                }
            }
        }
    }

    private static let checksAppState: Set<String> = ["launch", "relaunch", "wait"]

    private func write(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        out?.write(data + Data("\n".utf8))
    }

    private func button(_ name: String?) -> XCUIRemote.Button {
        switch name {
        case "up": .up
        case "down": .down
        case "left": .left
        case "right": .right
        case "select": .select
        case "menu": .menu
        case "playPause": .playPause
        default: .home
        }
    }

    private func run(_ op: String, _ step: [String: Any], into r: inout [String: Any]) {
        switch op {
        case "launch", "relaunch":
            if op == "launch" { app = XCUIApplication() }
            app.launchArguments = ["--fixture-url", fixtureURL, "--home-default", "--profile"]
                + (step["args"] as? [String] ?? [])
                + (env["YT_EXTRA_ARGS"] ?? "").split(separator: " ").map(String.init)
            if op == "relaunch" { app.terminate() }
            app.launch()
        case "press":
            // XCUIRemote returns once the app has handled the press and gone idle, so the time
            // each press takes is recorded too.
            let n = step["n"] as? Int ?? 1
            let gap = step["gap"] as? Double ?? 0
            var durations: [Double] = []
            for _ in 0..<n {
                let t = CACurrentMediaTime()
                XCUIRemote.shared.press(button(step["b"] as? String))
                durations.append(CACurrentMediaTime() - t)
                if gap > 0 { Thread.sleep(forTimeInterval: gap) }
            }
            r["pressMs"] = durations.map { Int($0 * 1000) }
        case "hold":
            XCUIRemote.shared.press(button(step["b"] as? String), forDuration: step["s"] as? Double ?? 1)
        case "sleep":
            Thread.sleep(forTimeInterval: step["s"] as? Double ?? 1)
        case "wait":
            wait(step, into: &r)
        case "save":
            // Remembers the focused control under `key`, for a later `wait` with `focusEq`.
            let id = focusedID()
            saved[step["key"] as? String ?? ""] = id
            r["focus"] = id
        case "type":
            // Typing needs the keyboard focused; otherwise XCTest stops the whole test.
            let field = app.searchFields.firstMatch
            if probe({ field.exists }), focusedID().hasPrefix("UIKeyboard") {
                field.typeText(step["text"] as? String ?? "")
                r["ok"] = true
            } else {
                r["ok"] = false
            }
        case "tab":
            // Backs out to the rail and selects a page, checking focus between presses so the
            // rest of the sequence starts from the same place whatever happened before.
            let name = step["name"] as? String ?? "home"
            var presses = 0
            for _ in 0..<6 where !focusedID().hasPrefix("rail_") {
                XCUIRemote.shared.press(.menu)
                presses += 1
                Thread.sleep(forTimeInterval: 0.3)
            }
            let order = ["home", "subscriptions", "library", "history", "settings", "search"]
            let current = String(focusedID().dropFirst("rail_".count))
            if let from = order.firstIndex(of: current), let to = order.firstIndex(of: name) {
                for _ in 0..<abs(to - from) {
                    XCUIRemote.shared.press(to > from ? .down : .up)
                    presses += 1
                }
                XCUIRemote.shared.press(.select)
                r["ok"] = true
            } else {
                r["ok"] = false
                r["focus"] = current
            }
            r["presses"] = presses + 1
        case "until":
            // Presses `b` until a control is gone / shown or focus reaches a prefix, at most `max` times.
            let max = step["max"] as? Int ?? 4
            var presses = 0
            var regone = 0
            func done() -> Bool {
                if let id = step["gone"] as? String {
                    // A control can drop out of one snapshot while it is still on screen (the
                    // player did, with focus still on it), so it counts as gone only if a second
                    // snapshot 0.5 s later agrees.
                    guard !probe({ element(id).exists }) else { return false }
                    Thread.sleep(forTimeInterval: 0.5)
                    if probe({ element(id).exists }) {
                        regone += 1
                        return false
                    }
                    return true
                }
                if let id = step["exists"] as? String { return probe { element(id).exists } }
                return focusedID().hasPrefix(step["focus"] as? String ?? "")
            }
            var ok = done()
            while presses < max, !ok {
                XCUIRemote.shared.press(button(step["b"] as? String))
                presses += 1
                Thread.sleep(forTimeInterval: step["gap"] as? Double ?? 0.5)
                ok = done()
            }
            r["ok"] = ok
            r["presses"] = presses
            // How often the second snapshot found the control back.
            if regone > 0 { r["reappeared"] = regone }
        case "post":
            // A fixture control request, such as `/debug/fault`.
            r["ok"] = post(step["path"] as? String ?? "", step["body"] as? [String: Any] ?? [:])
        case "net":
            r["ok"] = post("/debug/network", ["profile": step["profile"] as? String ?? "none"])
        case "home":
            XCUIDevice.shared.press(.home)
        case "activate":
            app.activate()
        case "terminate":
            app.terminate()
        case "shot":
            let dir = env["YT_SEQ_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? shotsDir
            let name = (step["name"] as? String ?? "shot") + ".png"
            guard !name.contains("/") else { r["ok"] = false; return }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try XCUIScreen.main.screenshot().pngRepresentation.write(to: dir.appendingPathComponent(name), options: .atomic)
                r["file"] = name
            } catch {
                r["ok"] = false
            }
        default:
            r["ok"] = false
            r["error"] = "unknown op"
        }
    }

    /// Waits until a condition holds, and records whether it did and when.
    /// `focus`: the focused control's identifier starts with this. `focusEq`: it equals the one
    /// saved under this key. `exists` / `gone`: a control with this identifier is shown / is not.
    private func wait(_ step: [String: Any], into r: inout [String: Any]) {
        let timeout = step["timeout"] as? Double ?? 8
        let deadline = Date().addingTimeInterval(timeout)
        if let id = step["exists"] as? String {
            let el = element(id)
            r["ok"] = probe { el.waitForExistence(timeout: timeout) }
            return
        }
        if let id = step["gone"] as? String {
            let el = element(id)
            r["ok"] = probe { el.waitForNonExistence(timeout: timeout) }
            return
        }
        let anyOf = (step["anyOf"] as? [String]) ?? []
        if !anyOf.isEmpty {
            repeat {
                if let hit = probe({ anyOf.first(where: { element($0).exists }) }) {
                    r["ok"] = true
                    r["hit"] = hit
                    return
                }
                Thread.sleep(forTimeInterval: 0.1)
            } while Date() < deadline
            r["ok"] = false
            return
        }
        let expected: (String) -> Bool
        if let key = step["focusEq"] as? String {
            let want = saved[key] ?? "<unsaved>"
            r["want"] = want
            expected = { $0 == want }
        } else {
            let prefix = step["focus"] as? String ?? ""
            expected = { $0.hasPrefix(prefix) && !$0.isEmpty }
        }
        var last = ""
        repeat {
            last = focusedID()
            if expected(last) {
                r["ok"] = true
                r["focus"] = last
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        r["ok"] = false
        r["focus"] = last
    }

    /// A control by identifier; a trailing `*` matches identifiers that start with the rest.
    private func element(_ id: String) -> XCUIElement {
        if id.hasSuffix("*") {
            let prefix = String(id.dropLast())
            return app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
        }
        return app.descendants(matching: .any)[id]
    }

    /// The focused control's identifier. Lists and menus focus a cell that wraps the control.
    private func focusedID() -> String {
        probe { focusedIDNow() }
    }

    /// Runs an accessibility query and records when it ran.
    private func probe<T>(_ body: () -> T) -> T {
        let start = Date().timeIntervalSince1970
        defer { probes.append([start, Date().timeIntervalSince1970]) }
        return body()
    }

    private func focusedIDNow() -> String {
        let el = app.descendants(matching: .any).element(matching: NSPredicate(format: "hasFocus == true"))
        guard el.waitForExistence(timeout: 1) else { return "" }
        if !el.identifier.isEmpty { return el.identifier }
        let identified = el.descendants(matching: .any).matching(NSPredicate(format: "identifier != ''")).firstMatch
        return identified.exists ? identified.identifier : (el.elementType == .key ? "keyboard" : "")
    }

    private func post(_ path: String, _ body: [String: Any]) -> Bool {
        let base = env["YT_NET_CONTROL"] ?? fixtureURL
        guard path.hasPrefix("/debug/"), let url = URL(string: base + path),
              url.scheme == "http", url.host == "127.0.0.1", url.user == nil, url.password == nil else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            ok = (resp as? HTTPURLResponse)?.statusCode == 200
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 3)
        return ok
    }
}

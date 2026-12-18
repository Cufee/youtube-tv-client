import Foundation
@testable import YouTubeTV

/// Test-only clean-room YouTube Lounge `REMOTE_CONTROL` client used exclusively in tests
/// to exercise pairing, live `getNowPlaying`, observing `nowPlaying`/`onStateChange`,
/// disconnecting/reconnecting, and sending `seekTo`/`play`/`pause`/`setPlaylist`.
/// Works identically against the local Lounge fixture server and live `https://www.youtube.com/api/lounge`.
actor TestLoungeRemoteClient {
    struct PairedScreen: Equatable, Sendable {
        let screenID: String
        let name: String
        let loungeToken: String
    }

    private let baseURL: URL
    private let remoteName: String
    private let session: URLSession

    private var screen: PairedScreen?
    private var sid: String?
    private var gsessionID: String?
    private var lastAID: Int = 0
    private var ridCounter: Int = Int.random(in: 20_000...79_999)
    private var ofsCounter: Int = 0
    private var streamTask: Task<Void, Never>?
    private var events: [LoungeChunkEvent] = []

    init(
        baseURL: URL,
        remoteName: String = "Test Remote",
        session: URLSession = URLSession(configuration: .ephemeral)
    ) {
        self.baseURL = baseURL
        self.remoteName = remoteName
        self.session = session
    }

    func pair(pairingCode: String) async throws -> PairedScreen {
        let digits = pairingCode.filter(\.isNumber)
        let url = endpoint("pairing/get_screen")
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = LoungeWire.formEncode([("pairing_code", digits)])

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let screenObj = json["screen"] as? [String: Any],
              let screenID = screenObj["screenId"] as? String,
              let token = screenObj["loungeToken"] as? String else {
            throw LoungeError.invalidResponse(status)
        }
        let paired = PairedScreen(
            screenID: screenID,
            name: (screenObj["name"] as? String) ?? "Apple TV",
            loungeToken: token
        )
        self.screen = paired
        return paired
    }

    func refreshToken() async throws -> PairedScreen {
        guard let existing = screen else { throw LoungeError.unknownSession }
        let url = endpoint("pairing/get_lounge_token_batch")
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = LoungeWire.formEncode([("screen_ids", existing.screenID)])

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let screens = json["screens"] as? [[String: Any]],
              let first = screens.first,
              let token = first["loungeToken"] as? String else {
            throw LoungeError.invalidResponse(status)
        }
        let refreshed = PairedScreen(
            screenID: existing.screenID,
            name: (first["name"] as? String) ?? existing.name,
            loungeToken: token
        )
        self.screen = refreshed
        return refreshed
    }

    func connect() async throws {
        guard let screen else { throw LoungeError.unknownSession }
        disconnect()

        ridCounter += 1
        let url = bindURL(token: screen.loungeToken, rid: String(ridCounter))
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("count=0".utf8)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw LoungeError.invalidResponse(status)
        }

        let text = String(data: data, encoding: .utf8) ?? ""
        let parsed = LoungeWire.parseChunks(from: text)
        guard let hs = LoungeWire.extractHandshake(from: parsed) else {
            throw LoungeError.missingHandshakeSession
        }

        self.sid = hs.sid
        self.gsessionID = hs.gsessionID
        self.lastAID = hs.maxAID
        self.ofsCounter = 0
        for ev in hs.events where ev.commandName != "c" && ev.commandName != "S" {
            events.append(ev)
        }

        let currentSID = hs.sid
        let currentGSID = hs.gsessionID
        let currentToken = screen.loungeToken
        streamTask = Task { [weak self] in
            await self?.runStream(token: currentToken, sid: currentSID, gsessionID: currentGSID)
        }
    }

    func disconnect() {
        streamTask?.cancel()
        streamTask = nil
        sid = nil
        gsessionID = nil
    }

    func sendCommand(_ name: String, parameters: [String: String] = [:]) async throws {
        guard let screen, let sid, let gsessionID else { throw LoungeError.unknownSession }
        ridCounter += 1
        let ofs = ofsCounter
        ofsCounter += 1

        let url = bindURL(token: screen.loungeToken, sid: sid, gsessionID: gsessionID, aid: lastAID, rid: String(ridCounter))
        var fields: [(String, String)] = [
            ("count", "1"),
            ("ofs", String(ofs)),
            ("req0__sc", name),
        ]
        for (k, v) in parameters.sorted(by: { $0.key < $1.key }) {
            fields.append(("req0_\(k)", v))
        }

        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = LoungeWire.formEncode(fields)

        let (_, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw LoungeError.invalidResponse(status)
        }
    }

    func sendGetNowPlaying() async throws {
        try await sendCommand("getNowPlaying")
    }

    func sendSeekTo(seconds: Double) async throws {
        try await sendCommand("seekTo", parameters: ["newTime": LoungeWire.formatSeconds(seconds)])
    }

    func sendSetPlaylist(videoID: String, currentTime: Double = 0) async throws {
        try await sendCommand("setPlaylist", parameters: [
            "videoId": videoID,
            "currentTime": LoungeWire.formatSeconds(currentTime),
        ])
    }

    func sendPlay() async throws { try await sendCommand("play") }
    func sendPause() async throws { try await sendCommand("pause") }

    func eventCount() -> Int { events.count }
    func allEvents() -> [LoungeChunkEvent] { events }

    func waitForEvent(
        afterIndex startIndex: Int = 0,
        timeoutSeconds: Double = 10.0,
        matching predicate: @Sendable (LoungeChunkEvent) -> Bool
    ) async -> LoungeChunkEvent? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if startIndex < events.count {
                for ev in events[startIndex...] where predicate(ev) {
                    return ev
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private func appendEvents(_ newEvents: [LoungeChunkEvent]) {
        for ev in newEvents {
            if ev.aid > lastAID { lastAID = ev.aid }
            if ev.commandName != "noop" && ev.commandName != "c" && ev.commandName != "S" {
                events.append(ev)
            }
        }
    }

    private func runStream(token: String, sid: String, gsessionID: String) async {
        while !Task.isCancelled {
            let aid = self.lastAID
            let url = bindURL(token: token, sid: sid, gsessionID: gsessionID, aid: aid, isLongPoll: true)
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 60

            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 0

            let stream = AsyncThrowingStream<Data, Error> { continuation in
                let delegate = RemoteStreamDelegate(
                    onChunk: { continuation.yield($0) },
                    onComplete: { err in
                        if let err {
                            continuation.finish(throwing: err)
                        } else {
                            continuation.finish()
                        }
                    }
                )
                let s = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = s.dataTask(with: req)
                continuation.onTermination = { _ in
                    task.cancel()
                    s.invalidateAndCancel()
                }
                task.resume()
            }

            var dataBuf = Data()
            var textBuf = ""
            do {
                for try await chunk in stream {
                    if Task.isCancelled { return }
                    dataBuf.append(chunk)
                    guard let decoded = String(data: dataBuf, encoding: .utf8) else { continue }
                    textBuf.append(decoded)
                    dataBuf.removeAll(keepingCapacity: true)
                    let parsed = LoungeWire.consumeStreamingChunks(from: &textBuf)
                    if !parsed.isEmpty {
                        appendEvents(parsed)
                    }
                }
            } catch {
                if Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func bindURL(
        token: String,
        sid: String? = nil,
        gsessionID: String? = nil,
        aid: Int? = nil,
        rid: String? = nil,
        isLongPoll: Bool = false
    ) -> URL {
        var comps = URLComponents(url: endpoint("bc/bind"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "device", value: "REMOTE_CONTROL"),
            // Identify as the paired screen ID. YouTube merges bindings
            // that share an `id`, so the TV must bind with its own device ID to be seen by this remote.
            URLQueryItem(name: "id", value: screen?.screenID ?? ""),
            URLQueryItem(name: "app", value: "youtube-desktop"),
            URLQueryItem(name: "mdx-version", value: "3"),
            URLQueryItem(name: "name", value: remoteName),
            URLQueryItem(name: "loungeIdToken", value: token),
            URLQueryItem(name: "CVER", value: "1"),
            URLQueryItem(name: "ui", value: "1"),
            URLQueryItem(name: "pairing_type", value: "manual"),
            URLQueryItem(name: "VER", value: "8"),
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "t", value: "1"),
            URLQueryItem(name: "zx", value: LoungeWire.makeZX()),
        ]
        if let rid {
            items.append(URLQueryItem(name: "RID", value: rid))
        } else if isLongPoll {
            items.append(URLQueryItem(name: "RID", value: "rpc"))
        }
        if isLongPoll { items.append(URLQueryItem(name: "CI", value: "0")) }
        if let sid { items.append(URLQueryItem(name: "SID", value: sid)) }
        if let gsessionID { items.append(URLQueryItem(name: "gsessionid", value: gsessionID)) }
        if let aid { items.append(URLQueryItem(name: "AID", value: String(aid))) }
        comps.queryItems = items
        return comps.url!
    }

    private func endpoint(_ suffix: String) -> URL {
        let base = baseURL.absoluteString.hasSuffix("/") ? baseURL.absoluteString : baseURL.absoluteString + "/"
        return URL(string: base + suffix)!
    }
}

private final class RemoteStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let onChunk: (Data) -> Void
    private let onComplete: (Error?) -> Void

    init(onChunk: @escaping (Data) -> Void, onComplete: @escaping (Error?) -> Void) {
        self.onChunk = onChunk
        self.onComplete = onComplete
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !data.isEmpty { onChunk(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onComplete(error)
    }
}

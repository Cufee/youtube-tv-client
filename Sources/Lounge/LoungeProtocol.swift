import Foundation

// MARK: - YouTube Lounge BindChannel (VER=8) Wire Protocol
// Remote pairing ("Link with TV code") is separate from account sign-in.

public enum LoungePlaybackState: String, Equatable, Sendable {
    case unstarted = "-1"
    case ended = "0"
    case playing = "1"
    case paused = "2"
    case buffering = "3"
    case cued = "5"
}

public struct LoungePlaybackSnapshot: Equatable, Sendable {
    public let videoID: String?
    public let currentTime: Double
    public let duration: Double
    public let loadedTime: Double
    public let state: LoungePlaybackState
    public let listID: String?
    public let currentIndex: Int?
    public let ctt: String?
    public let cpn: String

    public init(
        videoID: String?,
        currentTime: Double = 0,
        duration: Double = 0,
        loadedTime: Double = 0,
        state: LoungePlaybackState = .unstarted,
        listID: String? = nil,
        currentIndex: Int? = nil,
        ctt: String? = nil,
        cpn: String = "ytos0000"
    ) {
        self.videoID = videoID
        self.currentTime = max(0, currentTime)
        self.duration = max(0, duration)
        self.loadedTime = max(0, loadedTime)
        self.state = state
        self.listID = listID
        self.currentIndex = currentIndex
        self.ctt = ctt
        self.cpn = cpn
    }

    public static let idle = LoungePlaybackSnapshot(videoID: nil, state: .unstarted)

    public var isIdle: Bool {
        guard let videoID else { return true }
        return videoID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public enum LoungeCommand: Equatable, Sendable {
    case setPlaylist(videoID: String, currentTime: Double, listID: String?)
    case addVideo(videoID: String)
    case play
    case pause
    case seekTo(seconds: Double)
    case stopVideo
    case next
    case previous
    case setPlaybackSpeed(Double)
    case getNowPlaying
    case remoteConnected(name: String)
    case remoteDisconnected(name: String)
    case loungeStatus(remoteNames: [String])
    case noop
    case unknown(name: String)
}

public struct LoungeChunkEvent: Equatable, Sendable {
    public let aid: Int
    public let commandName: String
    public let payload: [String: String]

    public init(aid: Int, commandName: String, payload: [String: String] = [:]) {
        self.aid = aid
        self.commandName = commandName
        self.payload = payload
    }
}

public struct LoungeScreenIdentity: Codable, Equatable, Sendable {
    public let screenID: String
    // Absent on screens registered before YouTube required a matching secret.
    let screenIDSecret: String?
    public let deviceID: String
    public let screenName: String
    public let tokenExpiresAt: Date

    public init(screenID: String, screenIDSecret: String?, deviceID: String, screenName: String, tokenExpiresAt: Date) {
        self.screenID = screenID
        self.screenIDSecret = screenIDSecret
        self.deviceID = deviceID
        self.screenName = screenName
        self.tokenExpiresAt = tokenExpiresAt
    }

    var canReconnect: Bool { screenIDSecret?.isEmpty == false }
}

public struct LoungeBindHandshake: Equatable, Sendable {
    public let sid: String
    public let gsessionID: String
    public let maxAID: Int
    public let events: [LoungeChunkEvent]

    public init(sid: String, gsessionID: String, maxAID: Int, events: [LoungeChunkEvent]) {
        self.sid = sid
        self.gsessionID = gsessionID
        self.maxAID = maxAID
        self.events = events
    }
}

public enum LoungeWire {
    public static let baseURL = URL(string: "https://www.youtube.com/api/lounge")!
    public static let appName = "lb-v4"

    /// Formats a 12-digit Lounge pairing code as `XXX XXX XXX XXX` for 10-foot TV legibility.
    public static func formatPairingCode(_ raw: String) -> String {
        let digits = raw.filter(\.isNumber)
        guard digits.count == 12 else { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        var groups: [String] = []
        var idx = digits.startIndex
        for _ in 0..<4 {
            let next = digits.index(idx, offsetBy: 3)
            groups.append(String(digits[idx..<next]))
            idx = next
        }
        return groups.joined(separator: " ")
    }

    /// Generates a short random CPN (Client Playback Nonce) for outbound state events.
    public static func makeCPN() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return String((0..<16).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }

    /// Generates a 12-character random cache-buster (`zx`) query value.
    public static func makeZX() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<12).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }

    /// Incrementally parses length-prefixed Closure BrowserChannel chunks from a streaming buffer.
    /// Handles multi-line JSON chunks (as sent by YouTube's live `/api/lounge/bc/bind`), leaving
    /// any incomplete trailing chunk intact in `buffer` until more bytes arrive.
    public static func consumeStreamingChunks(from buffer: inout String) -> [LoungeChunkEvent] {
        var events: [LoungeChunkEvent] = []

        while true {
            // Strip leading blank lines / whitespace before the length header
            while let first = buffer.first, first == "\n" || first == "\r" || first == " " || first == "\t" {
                buffer.removeFirst()
            }
            guard !buffer.isEmpty else { break }

            // Case A: Raw JSON array frame without length prefix (used in unit fixtures)
            if buffer.first == "[" {
                if let newlineIdx = buffer.firstIndex(of: "\n") {
                    let line = String(buffer[..<newlineIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let parsed = parseArrayFrame(line)
                    if !parsed.isEmpty {
                        events.append(contentsOf: parsed)
                        buffer.removeSubrange(buffer.startIndex...newlineIdx)
                        continue
                    }
                }
                let whole = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                let parsed = parseArrayFrame(whole)
                if !parsed.isEmpty {
                    events.append(contentsOf: parsed)
                    buffer.removeAll()
                }
                break
            }

            // Case B: Length-prefixed BrowserChannel chunk: `<length>\n<payload of length chars>`
            guard let newlineIdx = buffer.firstIndex(of: "\n") else {
                break // Incomplete length line
            }
            let header = String(buffer[..<newlineIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let expectedLen = Int(header), expectedLen >= 0 else {
                // Unrecognized line; discard through newline so parser cannot stall
                buffer.removeSubrange(buffer.startIndex...newlineIdx)
                continue
            }

            let payloadStart = buffer.index(after: newlineIdx)
            let remaining = buffer[payloadStart...]

            // BrowserChannel lengths count characters of the chunk body.
            // Only consume `expectedLen` if the slice is a valid JSON array; otherwise fall
            // through to single-line recovery (for fixtures with approximate length headers).
            if remaining.count >= expectedLen {
                let payloadEnd = remaining.index(remaining.startIndex, offsetBy: expectedLen)
                let chunkStr = String(remaining[..<payloadEnd])
                if let parsed = parseValidArrayFrame(chunkStr) {
                    events.append(contentsOf: parsed)
                    buffer.removeSubrange(buffer.startIndex..<payloadEnd)
                    continue
                }
            }

            // Fallback: if a single-line JSON array is present with a mismatched length header
            if let lineEnd = remaining.firstIndex(of: "\n") {
                let singleLine = String(remaining[..<lineEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = parseValidArrayFrame(singleLine) {
                    events.append(contentsOf: parsed)
                    buffer.removeSubrange(buffer.startIndex...lineEnd)
                    continue
                }
            } else {
                let trimmed = String(remaining).trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = parseValidArrayFrame(trimmed) {
                    events.append(contentsOf: parsed)
                    buffer.removeAll()
                }
            }

            // Wait for more streaming data
            break
        }

        return events
    }

    /// Parses all length-prefixed Closure BrowserChannel chunks from a complete text payload.
    public static func parseChunks(from text: String) -> [LoungeChunkEvent] {
        var copy = text
        return consumeStreamingChunks(from: &copy)
    }

    private static func parseArrayFrame(_ jsonText: String) -> [LoungeChunkEvent] {
        parseValidArrayFrame(jsonText) ?? []
    }

    private static func parseValidArrayFrame(_ jsonText: String) -> [LoungeChunkEvent]? {
        let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let outer = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return nil
        }
        var results: [LoungeChunkEvent] = []
        for entry in outer {
            guard let pair = entry as? [Any],
                  pair.count >= 2,
                  let aid = (pair[0] as? Int) ?? (pair[0] as? NSNumber)?.intValue,
                  let body = pair[1] as? [Any],
                  let name = body.first as? String else { continue }
            var dict: [String: String] = [:]
            if body.count >= 2, let rawMap = body[1] as? [String: Any] {
                for (k, v) in rawMap {
                    if let s = v as? String {
                        dict[k] = s
                    } else if JSONSerialization.isValidJSONObject(v),
                              let encoded = try? JSONSerialization.data(withJSONObject: v),
                              let encodedStr = String(data: encoded, encoding: .utf8) {
                        dict[k] = encodedStr
                    } else {
                        dict[k] = "\(v)"
                    }
                }
            } else if body.count >= 2, let strVal = body[1] as? String {
                dict["value"] = strVal
            }
            results.append(LoungeChunkEvent(aid: aid, commandName: name, payload: dict))
        }
        return results
    }

    /// Extracts BindChannel `SID`, `gsessionid`, and highest `AID` from handshake events.
    public static func extractHandshake(from events: [LoungeChunkEvent]) -> LoungeBindHandshake? {
        var sid: String?
        var gsessionID: String?
        var maxAID = 0

        for ev in events {
            if ev.aid > maxAID { maxAID = ev.aid }
            if ev.commandName == "c", let val = ev.payload["value"], !val.isEmpty {
                sid = val
            } else if ev.commandName == "S", let val = ev.payload["value"], !val.isEmpty {
                gsessionID = val
            }
        }

        guard let sid, let gsessionID else { return nil }
        return LoungeBindHandshake(sid: sid, gsessionID: gsessionID, maxAID: maxAID, events: events)
    }

    public static func decodeCommand(from event: LoungeChunkEvent) -> LoungeCommand {
        switch event.commandName {
        case "setPlaylist":
            guard let videoID = event.payload["videoId"], WatchLink.isValidID(videoID),
                  let time = Double(event.payload["currentTime"] ?? "0"), (0..<1_000_000).contains(time) else { return .noop }
            return .setPlaylist(videoID: videoID, currentTime: time, listID: event.payload["listId"])
        case "addVideo":
            guard let id = event.payload["videoId"], WatchLink.isValidID(id) else { return .noop }
            return .addVideo(videoID: id)
        case "play":
            return .play
        case "pause":
            return .pause
        case "seekTo":
            guard let seconds = event.payload["newTime"].flatMap(Double.init), (0..<1_000_000).contains(seconds) else { return .noop }
            return .seekTo(seconds: seconds)
        case "stopVideo":
            return .stopVideo
        case "next":
            return .next
        case "previous":
            return .previous
        case "setPlaybackSpeed":
            guard let speed = event.payload["playbackSpeed"].flatMap(Double.init), (0.1...4).contains(speed) else { return .noop }
            return .setPlaybackSpeed(speed)
        case "getNowPlaying":
            return .getNowPlaying
        case "remoteConnected":
            let name = event.payload["name"] ?? event.payload["user"] ?? "YouTube Remote"
            return .remoteConnected(name: name)
        case "remoteDisconnected":
            let name = event.payload["name"] ?? event.payload["user"] ?? "YouTube Remote"
            return .remoteDisconnected(name: name)
        case "loungeStatus":
            return .loungeStatus(remoteNames: parseLoungeStatusRemotes(from: event.payload["devices"]))
        case "noop", "c", "S":
            return .noop
        default:
            return .unknown(name: event.commandName)
        }
    }

    public static func parseLoungeStatusRemotes(from devicesJSON: String?) -> [String] {
        guard let devicesJSON,
              let data = devicesJSON.data(using: .utf8),
              let devices = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var names: [String] = []
        for dev in devices {
            guard (dev["type"] as? String) == "REMOTE_CONTROL" else { continue }
            let name = (dev["name"] as? String)
                ?? (dev["user"] as? String)
                ?? "YouTube Remote"
            if !names.contains(name) {
                names.append(name)
            }
        }
        return names
    }

    // MARK: - Outbound BindChannel Query & Event Field Builders

    /// `id` names this device, not the screen; the `loungeIdToken` already identifies the screen.
    /// Some remotes bind with the screen ID. Sharing that ID would merge the bindings and drop reports.
    public static func buildBindQuery(
        identity: LoungeScreenIdentity,
        loungeToken: String,
        sid: String? = nil,
        gsessionID: String? = nil,
        aid: Int? = nil,
        rid: String? = nil,
        isLongPoll: Bool = false
    ) -> [URLQueryItem] {
        var items = [
            URLQueryItem(name: "device", value: "LOUNGE_SCREEN"),
            URLQueryItem(name: "id", value: identity.deviceID),
            URLQueryItem(name: "name", value: identity.screenName),
            URLQueryItem(name: "screenIdSecret", value: identity.screenIDSecret),
            URLQueryItem(name: "enforce_screen_id_secret_validation", value: "true"),
            URLQueryItem(name: "app", value: appName),
            URLQueryItem(name: "theme", value: "cl"),
            URLQueryItem(name: "capabilities", value: "dsp,mic,dpa"),
            URLQueryItem(name: "mdxVersion", value: "2"),
            URLQueryItem(name: "loungeIdToken", value: loungeToken),
            URLQueryItem(name: "VER", value: "8"),
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "t", value: "1"),
            URLQueryItem(name: "zx", value: makeZX()),
        ]
        if let rid {
            items.append(URLQueryItem(name: "RID", value: rid))
        } else if isLongPoll {
            items.append(URLQueryItem(name: "RID", value: "rpc"))
        }
        if isLongPoll {
            items.append(URLQueryItem(name: "CI", value: "0"))
        }
        if let sid { items.append(URLQueryItem(name: "SID", value: sid)) }
        if let gsessionID { items.append(URLQueryItem(name: "gsessionid", value: gsessionID)) }
        if let aid { items.append(URLQueryItem(name: "AID", value: String(aid))) }
        return items
    }

    /// Builds `req0_*` form fields for an outbound `nowPlaying` snapshot.
    /// When `snapshot.isIdle`, sends an empty `nowPlaying` event so paired remotes flush progress cleanly.
    public static func nowPlayingFields(snapshot: LoungePlaybackSnapshot, ofs: Int) -> [(String, String)] {
        var fields: [(String, String)] = [
            ("count", "1"),
            ("ofs", String(ofs)),
            ("req0__sc", "nowPlaying"),
        ]
        guard let videoID = snapshot.videoID, !videoID.isEmpty else {
            return fields
        }

        fields.append(("req0_videoId", videoID))
        fields.append(("req0_state", snapshot.state.rawValue))
        fields.append(("req0_currentTime", formatSeconds(snapshot.currentTime)))
        fields.append(("req0_loadedTime", formatSeconds(snapshot.loadedTime)))
        fields.append(("req0_seekableStartTime", "0"))
        if snapshot.duration > 0 {
            let dur = formatSeconds(snapshot.duration)
            fields.append(("req0_duration", dur))
            fields.append(("req0_seekableEndTime", dur))
        }
        fields.append(("req0_cpn", snapshot.cpn))
        if let listID = snapshot.listID, !listID.isEmpty {
            fields.append(("req0_listId", listID))
        }
        if let idx = snapshot.currentIndex {
            fields.append(("req0_currentIndex", String(idx)))
        }
        if let ctt = snapshot.ctt, !ctt.isEmpty {
            fields.append(("req0_ctt", ctt))
        }
        return fields
    }

    /// Builds `req0_*` form fields for an outbound `onStateChange` event.
    public static func onStateChangeFields(snapshot: LoungePlaybackSnapshot, ofs: Int) -> [(String, String)] {
        var fields: [(String, String)] = [
            ("count", "1"),
            ("ofs", String(ofs)),
            ("req0__sc", "onStateChange"),
            ("req0_state", snapshot.state.rawValue),
            ("req0_currentTime", formatSeconds(snapshot.currentTime)),
            ("req0_loadedTime", formatSeconds(snapshot.loadedTime)),
            ("req0_seekableStartTime", "0"),
            ("req0_cpn", snapshot.cpn),
        ]
        if snapshot.duration > 0 {
            let dur = formatSeconds(snapshot.duration)
            fields.append(("req0_duration", dur))
            fields.append(("req0_seekableEndTime", dur))
        }
        return fields
    }

    /// Builds `req0_*` form fields for an outbound `onPlaybackSpeedChanged` event.
    public static func onPlaybackSpeedChangedFields(rate: Float, ofs: Int) -> [(String, String)] {
        [
            ("count", "1"),
            ("ofs", String(ofs)),
            ("req0__sc", "onPlaybackSpeedChanged"),
            ("req0_playbackSpeed", String(format: "%.2f", rate)),
        ]
    }

    public static func formatSeconds(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? max(0, seconds) : 0
        return String(format: "%.3f", clamped)
    }

    public static func formEncode(_ fields: [(String, String)]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=%")
        let joined = fields
            .map { k, v in
                "\(k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
            }
            .joined(separator: "&")
        return Data(joined.utf8)
    }
}

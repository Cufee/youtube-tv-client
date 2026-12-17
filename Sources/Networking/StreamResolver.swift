import Foundation

public enum StreamResolverError: Error, Equatable, LocalizedError, Sendable {
    case resolverNotConfigured
    case resolverUnavailable(String)
    case circuitOpen(retryAfterSeconds: Int)
    case formatUnavailable(String)
    case ageRestricted
    case geoBlocked
    case loginRequired
    case verificationRequired
    case playbackBlocked(String)
    case decodingFailed

    public var errorDescription: String? {
        switch self {
        case .resolverNotConfigured:
            return "No fallback resolver configured."
        case .resolverUnavailable(let detail):
            return "Stream resolver unreachable (\(detail))."
        case .circuitOpen(let secs):
            return "Stream resolver temporarily paused after repeated failures. Retry in \(secs)s."
        case .formatUnavailable(let detail):
            return "No playable stream format available (\(detail))."
        case .ageRestricted:
            return "This video is age-restricted and unavailable without account verification."
        case .geoBlocked:
            return "This video is not available in this region."
        case .loginRequired:
            return "YouTube requires sign-in for this video."
        case .verificationRequired:
            return "We couldn’t verify playback with YouTube. Try again later."
        case .playbackBlocked(let reason):
            return reason
        case .decodingFailed:
            return "Could not decode resolver response."
        }
    }
}

/// Pluggable seam for YouTube stream/format discovery.
/// Strictly decoupled from account authorization and watch-progress sync:
/// a resolver only maps `videoID -> ResolvedStream` (URLs, formats, captions, chapters).
public protocol StreamResolver: Sendable {
    func resolve(videoID: String, preferredMaxHeight: Int) async throws -> ResolvedStream
    func invalidateCache(videoID: String?) async
}

/// Optional self-hosted resolver (`GET /v1/resolve/{videoId}?maxHeight=2160`).
///
/// Design properties:
/// - **Zero Google credentials sent:** no `Authorization` header, no cookies, no user IDs.
/// - **Short-TTL format cache:** avoids redundant resolution on quick re-opens / pre-fetches.
/// - **Bounded circuit breaker:** trips after 3 consecutive network/5xx errors for 30 s so
///   unreachable-server failures fail fast instead of hanging the player.
public actor HTTPStreamResolver: StreamResolver {
    static func serverURL(_ value: String) -> URL? {
        guard let url = mediaURL(value), url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    static func mediaURL(_ value: String) -> URL? {
        guard let url = URL(string: value), let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        if url.scheme == "https" { return url }
        guard url.scheme == "http" else { return nil }
        if ["localhost", "[::1]"].contains(host) || host.hasSuffix(".local") { return url }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 != nil }), let first = parts[0], let second = parts[1],
              first == 127 || first == 10 || (first == 192 && second == 168) || (first == 172 && (16...31).contains(second)) else { return nil }
        return url
    }

    private var baseURL: URL?
    private let session: URLSession
    private var cache: [String: ResolvedStream] = [:]
    private var consecutiveFailures = 0
    private var circuitOpenedUntil: Date?
    private let failureThreshold: Int
    private let cooldownSeconds: TimeInterval

    public init(
        baseURL: URL? = nil,
        session: URLSession? = nil,
        failureThreshold: Int = 3,
        cooldownSeconds: TimeInterval = 30
    ) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        self.session = session ?? URLSession(configuration: config)
        self.failureThreshold = failureThreshold
        self.cooldownSeconds = cooldownSeconds
    }

    public func updateBaseURL(_ url: URL?) {
        baseURL = url
        consecutiveFailures = 0
        circuitOpenedUntil = nil
        cache.removeAll()
    }

    public func currentBaseURL() -> URL? {
        baseURL
    }

    public func invalidateCache(videoID: String? = nil) {
        if let videoID {
            cache.removeValue(forKey: videoID)
        } else {
            cache.removeAll()
        }
    }

    public func resolve(videoID: String, preferredMaxHeight: Int = 2160) async throws -> ResolvedStream {
        try await resolve(videoID: videoID, preferredMaxHeight: preferredMaxHeight, now: Date())
    }

    public func resolve(
        videoID: String,
        preferredMaxHeight: Int = 2160,
        now: Date
    ) async throws -> ResolvedStream {
        guard let baseURL else {
            throw StreamResolverError.resolverNotConfigured
        }

        if let cached = cache[videoID], cached.isFresh(now: now) {
            return cached
        }

        if let until = circuitOpenedUntil {
            if now < until {
                let remaining = max(1, Int(ceil(until.timeIntervalSince(now))))
                throw StreamResolverError.circuitOpen(retryAfterSeconds: remaining)
            }
            // Half-open probe
            circuitOpenedUntil = nil
        }

        let normalized = baseURL.absoluteString.hasSuffix("/") ? baseURL : baseURL.appendingPathComponent("")
        guard var comps = URLComponents(url: URL(string: "v1/resolve/\(videoID)", relativeTo: normalized)!, resolvingAgainstBaseURL: true) else {
            throw StreamResolverError.resolverUnavailable("invalid URL")
        }
        comps.queryItems = [URLQueryItem(name: "maxHeight", value: String(preferredMaxHeight))]
        guard let url = comps.url else {
            throw StreamResolverError.resolverUnavailable("invalid URL")
        }

        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.httpShouldHandleCookies = false
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("YouTubeTV/0.1 (Apple TV; tvOS)", forHTTPHeaderField: "User-Agent")
        // Security invariant: NEVER attach Google OAuth or cookie headers to the stream resolver.

        ProfileTrace.tag(&req)
        let started = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req, delegate: ProfileTrace.taskDelegate)
        } catch {
            recordTransportFailure(now: now)
            throw StreamResolverError.resolverUnavailable(error.localizedDescription)
        }

        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        if status >= 500 || status == 0 {
            recordTransportFailure(now: now)
            throw StreamResolverError.resolverUnavailable("HTTP \(status)")
        }

        // Client/domain errors mean the resolver is healthy — reset transport circuit breaker.
        consecutiveFailures = 0
        circuitOpenedUntil = nil

        if !(200..<300).contains(status) {
            throw parseErrorBody(data: data, status: status)
        }

        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let primaryDict = payload["primaryFormat"] as? [String: Any],
              let primary = parseFormat(primaryDict)
        else {
            throw StreamResolverError.decodingFailed
        }

        let alternates = (payload["alternateFormats"] as? [[String: Any]] ?? []).compactMap(parseFormat)
        let captions: [CaptionTrack] = (payload["captions"] as? [[String: Any]] ?? []).compactMap { c in
            guard let id = c["id"] as? String,
                  let lang = c["languageCode"] as? String,
                  let label = c["label"] as? String,
                  let urlStr = c["url"] as? String,
                  let url = Self.mediaURL(urlStr) else { return nil }
            let isAuto = (c["isAutoGenerated"] as? Bool) ?? id.hasPrefix("auto-")
            return CaptionTrack(id: id, languageCode: lang, label: CaptionTrack.label(label, isAutoGenerated: isAuto), url: url, isAutoGenerated: isAuto)
        }
        let chapters: [VideoChapter] = (payload["chapters"] as? [[String: Any]] ?? []).compactMap { ch in
            guard let title = ch["title"] as? String,
                  let start = ch["startSeconds"] as? Double,
                  let end = ch["endSeconds"] as? Double else { return nil }
            return VideoChapter(title: title, startSeconds: start, endSeconds: end, thumbnailURL: (ch["thumbnailURL"] as? String).flatMap(Self.mediaURL))
        }

        let ttlSeconds = (payload["ttlSeconds"] as? Double) ?? 1800
        let stream = ResolvedStream(
            videoID: (payload["videoId"] as? String) ?? videoID,
            title: (payload["title"] as? String) ?? "",
            durationSeconds: (payload["durationSeconds"] as? Double) ?? 0,
            primaryFormat: primary,
            alternateFormats: alternates,
            captions: captions,
            chapters: chapters,
            storyboard: (payload["storyboardSpec"] as? String).flatMap {
                VideoStoryboard(spec: $0, durationSeconds: (payload["durationSeconds"] as? Double) ?? 0)
            },
            resolvedAt: now,
            expiresAt: now.addingTimeInterval(max(180, ttlSeconds)),
            resolverEngine: (payload["engine"] as? String) ?? "http-resolver",
            resolveLatencyMs: elapsedMs
        )
        cache[videoID] = stream
        return stream
    }

    private func recordTransportFailure(now: Date) {
        consecutiveFailures += 1
        if consecutiveFailures >= failureThreshold {
            circuitOpenedUntil = now.addingTimeInterval(cooldownSeconds)
        }
    }

    private func parseFormat(_ dict: [String: Any]) -> PlaybackFormat? {
        guard let urlStr = dict["url"] as? String, let url = Self.mediaURL(urlStr) else { return nil }
        let headers = (dict["headers"] as? [String: String] ?? [:]).filter { name, value in
            ["user-agent", "referer", "origin", "accept", "accept-language"].contains(name.lowercased()) &&
                value.rangeOfCharacter(from: .controlCharacters) == nil
        }
        return PlaybackFormat(
            id: (dict["id"] as? String) ?? urlStr,
            url: url,
            mimeType: (dict["mimeType"] as? String) ?? "application/x-mpegURL",
            height: dict["height"] as? Int,
            fps: dict["fps"] as? Double,
            videoCodec: dict["videoCodec"] as? String,
            audioCodec: dict["audioCodec"] as? String,
            isHLS: (dict["isHLS"] as? Bool) ?? (url.pathExtension.lowercased() == "m3u8"),
            headers: headers
        )
    }

    private func parseErrorBody(data: Data, status: Int) -> StreamResolverError {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = json["code"] as? String {
            let msg = (json["message"] as? String) ?? code
            switch code {
            case "age_restricted": return .ageRestricted
            case "geo_blocked": return .geoBlocked
            case "login_required": return .loginRequired
            default: return .formatUnavailable(msg)
            }
        }
        return .formatUnavailable("HTTP \(status)")
    }
}

/// On-device, strictly credential-free fallback stream resolver for tvOS.
///
/// Uses only public watch-page anonymous session tokens (`VISITOR_DATA`, `STS`) and the public
/// `VISIONOS` player endpoint to obtain a direct adaptive HLS master manifest (`#EXTM3U`)
/// playable natively by `AVPlayer` — zero API keys, zero OAuth tokens, zero persistent cookies.
public actor DirectYouTubeStreamResolver: StreamResolver {
    public static let defaultUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private let baseURL: URL
    private let session: URLSession
    private var cache: [String: ResolvedStream] = [:]
    private let cacheTTLSeconds: TimeInterval

    public init(
        baseURL: URL = URL(string: "https://www.youtube.com")!,
        session: URLSession? = nil,
        cacheTTLSeconds: TimeInterval = 900
    ) {
        self.baseURL = baseURL
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = true
            config.httpCookieAcceptPolicy = .onlyFromMainDocumentDomain
            config.timeoutIntervalForRequest = 12
            config.timeoutIntervalForResource = 18
            self.session = URLSession(configuration: config)
        }
        self.cacheTTLSeconds = cacheTTLSeconds
    }

    public func invalidateCache(videoID: String? = nil) {
        if let videoID {
            cache.removeValue(forKey: videoID)
        } else {
            cache.removeAll()
        }
    }

    public func resolve(videoID: String, preferredMaxHeight: Int = 2160) async throws -> ResolvedStream {
        try await resolve(videoID: videoID, preferredMaxHeight: preferredMaxHeight, now: Date())
    }

    public func resolve(
        videoID: String,
        preferredMaxHeight: Int = 2160,
        now: Date
    ) async throws -> ResolvedStream {
        if let cached = cache[videoID], cached.isFresh(now: now) {
            return cached
        }

        let started = Date()
        let sessionTokens = await fetchWatchPageTokens(videoID: videoID)

        guard var comps = URLComponents(url: baseURL.appendingPathComponent("youtubei/v1/player"), resolvingAgainstBaseURL: false) else {
            throw StreamResolverError.resolverUnavailable("invalid player URL")
        }
        comps.queryItems = [URLQueryItem(name: "prettyPrint", value: "false")]
        guard let playerURL = comps.url else {
            throw StreamResolverError.resolverUnavailable("invalid player URL")
        }

        var clientContext: [String: Any] = [
            "clientName": "VISIONOS",
            "clientVersion": "0.1",
            "hl": "en",
            "gl": "US",
            "osName": "visionOS",
            "osVersion": "2.0"
        ]
        if let visitorData = sessionTokens.visitorData, !visitorData.isEmpty {
            clientContext["visitorData"] = visitorData
        }

        var contentPlaybackContext: [String: Any] = [
            "html5Preference": "HTML5_PREF_WANTS"
        ]
        if let sts = sessionTokens.signatureTimestamp {
            contentPlaybackContext["signatureTimestamp"] = sts
        }

        let body: [String: Any] = [
            "videoId": videoID,
            "context": ["client": clientContext],
            "playbackContext": ["contentPlaybackContext": contentPlaybackContext],
            "contentCheckOk": true,
            "racyCheckOk": true
        ]

        var req = URLRequest(url: playerURL, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(baseURL.absoluteString, forHTTPHeaderField: "Origin")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let visitorData = sessionTokens.visitorData, !visitorData.isEmpty {
            req.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw StreamResolverError.resolverUnavailable(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw StreamResolverError.resolverUnavailable("YouTube player HTTP \(status)")
        }

        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        let stream = try Self.parsePlayerResponse(
            data: data,
            videoID: videoID,
            now: now,
            ttlSeconds: cacheTTLSeconds,
            elapsedMs: elapsedMs
        )
        cache[videoID] = stream
        return stream
    }

    private struct WatchPageTokens {
        let visitorData: String?
        let signatureTimestamp: Int?
    }

    private func fetchWatchPageTokens(videoID: String) async -> WatchPageTokens {
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("watch"), resolvingAgainstBaseURL: false) else {
            return WatchPageTokens(visitorData: nil, signatureTimestamp: nil)
        }
        comps.queryItems = [
            URLQueryItem(name: "v", value: videoID),
            URLQueryItem(name: "hl", value: "en")
        ]
        guard let url = comps.url else {
            return WatchPageTokens(visitorData: nil, signatureTimestamp: nil)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "GET"
        req.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8)
        else {
            return WatchPageTokens(visitorData: nil, signatureTimestamp: nil)
        }

        let visitor = Self.firstCapture(in: html, pattern: #""VISITOR_DATA":"([^"]+)""#)
        let sts = Self.firstCapture(in: html, pattern: #""STS":(\d+)"#).flatMap(Int.init)
        return WatchPageTokens(visitorData: visitor, signatureTimestamp: sts)
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else {
            return nil
        }
        return String(text[range])
    }

    /// Pure parser for a `youtubei/v1/player` JSON payload; exposed for deterministic unit tests.
    public static func parsePlayerResponse(
        data: Data,
        videoID: String,
        now: Date = Date(),
        ttlSeconds: TimeInterval = 900,
        elapsedMs: Int = 0
    ) throws -> ResolvedStream {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StreamResolverError.decodingFailed
        }

        if let playability = root["playabilityStatus"] as? [String: Any] {
            let status = (playability["status"] as? String ?? "").uppercased()
            if status != "OK" && !status.isEmpty {
                let reason = (playability["reason"] as? String) ?? status
                let lower = reason.lowercased()
                if lower.contains("age") {
                    throw StreamResolverError.ageRestricted
                }
                if lower.contains("country") || lower.contains("region") || lower.contains("geo") {
                    throw StreamResolverError.geoBlocked
                }
                if lower.contains("not a bot") {
                    throw StreamResolverError.verificationRequired
                }
                if status == "LOGIN_REQUIRED" || lower.contains("sign in") {
                    throw StreamResolverError.loginRequired
                }
                throw StreamResolverError.formatUnavailable(reason)
            }
        }

        let details = root["videoDetails"] as? [String: Any] ?? [:]
        let title = (details["title"] as? String) ?? ""
        let durationSeconds = Double((details["lengthSeconds"] as? String) ?? "") ?? 0
        let streamingData = root["streamingData"] as? [String: Any] ?? [:]

        let headers = ["User-Agent": Self.defaultUserAgent]
        var formats: [PlaybackFormat] = []

        if let hlsStr = streamingData["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hlsStr) {
            formats.append(
                PlaybackFormat(
                    id: "on-device-hls",
                    url: hlsURL,
                    mimeType: "application/x-mpegURL",
                    height: nil,
                    fps: nil,
                    videoCodec: "avc1",
                    audioCodec: "mp4a.40.2",
                    isHLS: true,
                    headers: headers
                )
            )
        }

        if let muxed = streamingData["formats"] as? [[String: Any]] {
            for entry in muxed {
                guard let urlStr = entry["url"] as? String,
                      let url = URL(string: urlStr) else { continue }
                let mime = (entry["mimeType"] as? String)?.split(separator: ";").first.map(String.init) ?? "video/mp4"
                formats.append(
                    PlaybackFormat(
                        id: String(entry["itag"] as? Int ?? formats.count),
                        url: url,
                        mimeType: mime,
                        height: entry["height"] as? Int,
                        fps: (entry["fps"] as? Double) ?? (entry["fps"] as? Int).map(Double.init),
                        videoCodec: nil,
                        audioCodec: nil,
                        isHLS: false,
                        headers: headers
                    )
                )
            }
        }

        guard let primary = formats.first else {
            throw StreamResolverError.formatUnavailable("No HLS or progressive stream returned")
        }

        let captions = parseCaptionTracks(root: root)
        let expiresIn = Double((streamingData["expiresInSeconds"] as? String) ?? "") ?? ttlSeconds
        let effectiveTTL = min(ttlSeconds, max(180, expiresIn - 120))

        return ResolvedStream(
            videoID: (details["videoId"] as? String) ?? videoID,
            title: title,
            durationSeconds: durationSeconds,
            primaryFormat: primary,
            alternateFormats: Array(formats.dropFirst().prefix(4)),
            captions: captions,
            chapters: [],
            resolvedAt: now,
            expiresAt: now.addingTimeInterval(effectiveTTL),
            resolverEngine: "on-device-hls",
            resolveLatencyMs: elapsedMs
        )
    }

    private static func parseCaptionTracks(root: [String: Any]) -> [CaptionTrack] {
        guard let captions = root["captions"] as? [String: Any],
              let listRenderer = captions["playerCaptionsTracklistRenderer"] as? [String: Any],
              let rawTracks = listRenderer["captionTracks"] as? [[String: Any]]
        else {
            return []
        }
        var results: [CaptionTrack] = []
        var seen = Set<String>()
        for track in rawTracks {
            guard results.count < 10,
                  let baseURLStr = track["baseUrl"] as? String,
                  let lang = track["languageCode"] as? String,
                  var comps = URLComponents(string: baseURLStr)
            else { continue }
            var items = comps.queryItems ?? []
            items.removeAll { $0.name == "fmt" }
            items.append(URLQueryItem(name: "fmt", value: "vtt"))
            comps.queryItems = items
            guard let vttURL = comps.url else { continue }

            let kind = track["kind"] as? String ?? ""
            let isAuto = kind == "asr"
            let id = "\(isAuto ? "auto-" : "")\(lang)"
            guard seen.insert(id).inserted else { continue }

            let nameDict = track["name"] as? [String: Any]
            let rawName = (nameDict?["simpleText"] as? String)
                ?? ((nameDict?["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined())
                ?? lang
            results.append(CaptionTrack(
                id: id, languageCode: lang, label: CaptionTrack.label(rawName, isAutoGenerated: isAuto), url: vttURL, isAutoGenerated: isAuto
            ))
        }
        return results
    }
}

/// Warm the on-device client without contacting the optional fallback server.
extension CompositeStreamResolver {
    public func prepare(videoID: String) async {
        if !useFallbackOnly, let primary = primary as? YouTubeTVStreamResolver {
            await primary.prepare(videoID: videoID)
        }
    }
}

public actor CompositeStreamResolver: StreamResolver {
    private let primary: any StreamResolver
    private let fallback: any StreamResolver
    private var fallbackEnabled: Bool
    private var useFallbackOnly: Bool = false

    public init(
        primary: any StreamResolver,
        fallback: any StreamResolver,
        fallbackEnabled: Bool = true
    ) {
        self.primary = primary
        self.fallback = fallback
        self.fallbackEnabled = fallbackEnabled
    }

    public func setFallbackEnabled(_ enabled: Bool) {
        fallbackEnabled = enabled
    }

    public func setUseFallbackOnly(_ enabled: Bool) {
        useFallbackOnly = enabled
    }

    public func invalidateCache(videoID: String? = nil) async {
        await primary.invalidateCache(videoID: videoID)
        await fallback.invalidateCache(videoID: videoID)
    }

    public func resolve(videoID: String, preferredMaxHeight: Int = 2160) async throws -> ResolvedStream {
        if useFallbackOnly {
            return try await fallback.resolve(videoID: videoID, preferredMaxHeight: preferredMaxHeight)
        }
        do {
            return try await primary.resolve(videoID: videoID, preferredMaxHeight: preferredMaxHeight)
        } catch let primaryError {
            guard fallbackEnabled else {
                throw primaryError
            }
            if let resolverError = primaryError as? StreamResolverError {
                switch resolverError {
                case .ageRestricted, .geoBlocked, .loginRequired, .verificationRequired, .playbackBlocked:
                    throw resolverError
                case .resolverNotConfigured,
                     .resolverUnavailable,
                     .circuitOpen,
                     .formatUnavailable,
                     .decodingFailed:
                    break
                }
            }
            do {
                return try await fallback.resolve(videoID: videoID, preferredMaxHeight: preferredMaxHeight)
            } catch let fallbackError {
                // If optional fallback isn't configured, surface the primary plugin error cleanly.
                if let rErr = fallbackError as? StreamResolverError, rErr == .resolverNotConfigured {
                    throw primaryError
                }
                throw fallbackError
            }
        }
    }
}

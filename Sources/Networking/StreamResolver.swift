import Foundation
import YouTubeTVKit

public enum StreamResolverError: Error, Equatable, LocalizedError, Sendable {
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
    /// Invalidating a local delivery can select a different transport on the next resolution.
    var supportsDeliveryRecovery: Bool { get }
    func prepare(videoID: String) async
    func resolve(videoID: String, preferredMaxHeight: Int) async throws -> ResolvedStream
    func resolve(videoID: String, preferredMaxHeight: Int,
                 onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void) async throws -> ResolvedStream
    func invalidateCache(videoID: String?) async
}

extension StreamResolver {
    public var supportsDeliveryRecovery: Bool { false }

    public func prepare(videoID: String) async {}

    func resolve(videoID: String, allowHDR: Bool, startingAt seconds: Double = 0,
                 onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void) async throws -> ResolvedStream {
        try await YouTubeTVStreamResolver.$startupAllowsHDR.withValue(allowHDR) {
            try await YouTubeTVStreamResolver.$startupPosition.withValue(seconds) {
                try await resolve(videoID: videoID, preferredMaxHeight: 2160, onFailure: onFailure)
            }
        }
    }

    public func resolve(videoID: String, preferredMaxHeight: Int,
                        onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void) async throws -> ResolvedStream {
        try await resolve(videoID: videoID, preferredMaxHeight: preferredMaxHeight)
    }
}

/// Local fixture playback (`GET /v1/resolve/{videoId}?maxHeight=2160`).
///
/// Design properties:
/// - **Zero Google credentials sent:** no `Authorization` header, no cookies, no user IDs.
/// - **Short-TTL format cache:** avoids redundant resolution on quick re-opens / pre-fetches.
/// - **Bounded circuit breaker:** trips after 3 consecutive network/5xx errors for 30 s so
///   unreachable-server failures fail fast instead of hanging the player.
public actor HTTPStreamResolver: StreamResolver {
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

    private let baseURL: URL
    private let session: URLSession
    private var cache: [String: ResolvedStream] = [:]
    private var consecutiveFailures = 0
    private var circuitOpenedUntil: Date?
    private let failureThreshold: Int
    private let cooldownSeconds: TimeInterval

    public init(
        baseURL: URL,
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
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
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

        let storyboard = (payload["storyboard"] as? [String: Any]).flatMap { object in
            try? JSONDecoder().decode(YouTubeTVStoryboard.self, from: JSONSerialization.data(withJSONObject: object))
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
            storyboard: storyboard.flatMap(VideoStoryboard.init),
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

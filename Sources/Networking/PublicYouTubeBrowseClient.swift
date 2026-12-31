import Foundation
import YouTubeTVKit

public enum PublicBrowseError: Error, Equatable, LocalizedError, Sendable {
    case invalidURL
    case httpError(statusCode: Int)
    case decodingFailed

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid YouTube browse endpoint."
        case .httpError(let code):
            return "YouTube returned HTTP \(code)."
        case .decodingFailed:
            return "Could not read YouTube browse response."
        }
    }
}

/// Anonymous WEB topic, search and public playlist listings. Core reads the video cards locally;
/// channel search results and the WEB continuation command are not video cards.
public actor PublicYouTubeBrowseClient {
    public static let defaultBaseURL = URL(string: "https://www.youtube.com")!
    public static let defaultUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private var baseURL: URL
    private let session: URLSession
    private let client: any YouTubeTVMetadataClient
    private var categoryCache: [YouTubeBrowseCategory: (fetchedAt: Date, page: PublicBrowsePage)] = [:]
    private static let continuationEndpoints: Set<String> = ["browse", "search"]
    private let cacheTTL: TimeInterval = 300

    public init(baseURL: URL = PublicYouTubeBrowseClient.defaultBaseURL, session: URLSession? = nil,
                client: any YouTubeTVMetadataClient = YouTubeTV.client()) {
        self.baseURL = baseURL
        self.session = session ?? Self.makeSession()
        self.client = client
    }

    public func updateBaseURL(_ newURL: URL) {
        baseURL = newURL
        categoryCache.removeAll()
    }

    public func invalidateCache() {
        categoryCache.removeAll()
    }

    // MARK: - Public Endpoints

    public func fetchCategoryVideos(
        _ category: YouTubeBrowseCategory,
        limit: Int = 24,
        forceRefresh: Bool = false
    ) async throws -> [YouTubeVideo] {
        Array(try await fetchCategoryPage(category, forceRefresh: forceRefresh).videos.prefix(limit))
    }

    /// Every video on the first page of a category grid plus the token for
    /// `fetchContinuation(endpoint: "browse", ...)`. Not truncated, so the next page starts
    /// exactly where this one ends.
    public func fetchCategoryPage(
        _ category: YouTubeBrowseCategory,
        forceRefresh: Bool = false
    ) async throws -> PublicBrowsePage {
        let now = Date()
        if !forceRefresh,
           let cached = categoryCache[category],
           now.timeIntervalSince(cached.fetchedAt) < cacheTTL {
            return cached.page
        }

        let page = try await post(endpoint: "browse", body: ["browseId": category.browseID])
        categoryCache[category] = (now, page)
        return page
    }

    /// The whole WEB page, so the next token never skips the tail of a long page.
    public func fetchContinuation(endpoint: String, token: String) async throws -> PublicBrowsePage {
        guard Self.continuationEndpoints.contains(endpoint), !token.isEmpty else {
            throw PublicBrowseError.invalidURL
        }
        return try await post(endpoint: endpoint, body: ["continuation": token])
    }

    public func search(query: String) async throws -> PublicBrowsePage {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return PublicBrowsePage(videos: []) }
        return try await post(endpoint: "search", body: ["query": trimmed])
    }

    /// The card of one video. TV search answers a quoted ID with little more than that video.
    func card(id: String) async throws -> YouTubeVideo? {
        let tv = ["clientName": "TVHTML5", "clientVersion": "7.20261202.16.00"]
        return try await post(endpoint: "search", body: ["query": "\"\(id)\""], client: tv).videos.first { $0.id == id }
    }

    /// What people search for that starts the way `query` does, from Google's suggestion service
    /// for YouTube. The request names no account: it carries no token and no cookie, whoever is
    /// signed in. Nothing to suggest, or no answer, is an empty list.
    public func searchSuggestions(for query: String, limit: Int = 8) async -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        // A fixture server stands in for the suggestion service as it does for YouTube.
        let service = baseURL == Self.defaultBaseURL
            ? Self.suggestionServiceURL
            : baseURL.appendingPathComponent("complete/search")
        guard let url = Self.suggestionURL(service: service, query: trimmed) else { return [] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpShouldHandleCookies = false
        request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0) else { return [] }
        return Self.parseSearchSuggestions(data, for: trimmed, limit: limit)
    }

    /// The address that asks `service` what to suggest for `query`.
    nonisolated static func suggestionURL(service: URL, query: String) -> URL? {
        guard var comps = URLComponents(url: service, resolvingAgainstBaseURL: true) else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "client", value: "youtube-lr"),
            URLQueryItem(name: "ds", value: "yt"),
            URLQueryItem(name: "xhr", value: "t"),
            URLQueryItem(name: "oe", value: "utf-8"),
            URLQueryItem(name: "hl", value: "en"),
            URLQueryItem(name: "gl", value: "US"),
            URLQueryItem(name: "q", value: query),
        ]
        // A plus sign is left as it is in a query, where a server reads it as a space: "c++" was
        // answered as "c" and two spaces.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return comps.url
    }

    /// For suggestion requests, whose addresses hold what was typed: nothing of them is kept, in
    /// a cache on disk or as cookies. In the shared session they were found in its disk cache.
    private nonisolated static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    public static let suggestionServiceURL = URL(string: "https://clients1.google.com/complete/search")!

    /// The reply is `["query", [["suggestion", 0, [512]], …], {…}]`. The query itself is left
    /// out: choosing it would change nothing.
    public nonisolated static func parseSearchSuggestions(_ data: Data, for query: String, limit: Int) -> [String] {
        guard limit > 0, let reply = try? JSONSerialization.jsonObject(with: data) as? [Any],
              reply.count > 1, let entries = reply[1] as? [Any] else { return [] }
        var suggestions: [String] = []
        for entry in entries {
            guard let text = ((entry as? [Any])?.first as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.caseInsensitiveCompare(query) != .orderedSame,
                  !suggestions.contains(text) else { continue }
            suggestions.append(text)
            if suggestions.count == limit { break }
        }
        return suggestions
    }

    public func fetchPublicPlaylist(playlistID: String, limit: Int = 30) async throws -> [YouTubeVideo] {
        let browseID = playlistID.hasPrefix("VL") ? playlistID : "VL\(playlistID)"
        let page = try await post(endpoint: "browse", body: ["browseId": browseID])
        return Array(page.videos.prefix(limit))
    }

    // MARK: - HTTP Core

    private static let web = ["clientName": "WEB", "clientVersion": "2.20261201.00.00"]

    private func post(endpoint: String, body: [String: Any], client context: [String: String] = web) async throws -> PublicBrowsePage {
        let normalized = baseURL.absoluteString.hasSuffix("/") ? baseURL : baseURL.appendingPathComponent("")
        guard var comps = URLComponents(
            url: URL(string: "youtubei/v1/\(endpoint)", relativeTo: normalized)!,
            resolvingAgainstBaseURL: true
        ) else {
            throw PublicBrowseError.invalidURL
        }
        comps.queryItems = [URLQueryItem(name: "prettyPrint", value: "false")]
        guard let url = comps.url else { throw PublicBrowseError.invalidURL }

        var payload = body
        payload["context"] = ["client": context.merging(["hl": "en", "gl": "US"]) { value, _ in value }]

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        ProfileTrace.tag(&request)

        let operation: LocalDebugLog.Operation = endpoint == "search" ? .search : .browse
        do {
            let (data, response) = try await session.data(for: request, delegate: ProfileTrace.taskDelegate)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                throw PublicBrowseError.httpError(statusCode: status)
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw PublicBrowseError.decodingFailed
            }
            let cards = try await client.parseCards(json: data)
            let page = PublicBrowsePage(
                videos: YouTubeTVMapping.videos(cards),
                channels: endpoint == "search" ? Self.extractChannels(from: json, limit: 8) : [],
                continuationToken: Self.extractContinuationToken(from: json)
            )
            LocalDebugLog.shared.record(operation, .succeeded)
            return page
        } catch {
            LocalDebugLog.shared.failed(operation, error)
            throw error
        }
    }

    public nonisolated static func extractChannels(from root: Any, limit: Int) -> [YouTubeChannel] {
        var results: [YouTubeChannel] = []
        var seen = Set<String>()

        func walk(_ node: Any) {
            guard results.count < limit else { return }
            if let dict = node as? [String: Any] {
                if let cr = dict["channelRenderer"] as? [String: Any],
                   let id = cr["channelId"] as? String,
                   !id.isEmpty,
                   seen.insert(id).inserted {
                    let title = extractText(cr["title"])
                    if !title.isEmpty {
                        let thumb = bestThumbnailURL(from: (cr["thumbnail"] as? [String: Any])?["thumbnails"] as? [Any])
                        let subRaw = extractText(cr["subscriberCountText"])
                        let vidRaw = extractText(cr["videoCountText"])
                        let handle = subRaw.hasPrefix("@") ? subRaw : nil
                        let subLabel = vidRaw.lowercased().contains("subscriber") ? vidRaw : (subRaw.hasPrefix("@") ? "" : subRaw)
                        results.append(
                            YouTubeChannel(
                                id: id,
                                title: title,
                                handle: handle,
                                subscriberLabel: subLabel,
                                avatarURL: thumb
                            )
                        )
                    }
                    return
                }
                for value in dict.values {
                    walk(value)
                    if results.count >= limit { return }
                }
            } else if let array = node as? [Any] {
                for item in array {
                    walk(item)
                    if results.count >= limit { return }
                }
            }
        }

        walk(root)
        return results
    }

    /// Next-page token from `continuationItemRenderer` (or any `continuationCommand`) in a
    /// browse/search response or continuation response; nil when the feed has no more pages.
    public nonisolated static func extractContinuationToken(from root: Any) -> String? {
        func token(in node: Any) -> String? {
            guard let command = firstDict(named: "continuationCommand", in: node),
                  let token = command["token"] as? String,
                  !token.isEmpty
            else { return nil }
            return token
        }
        // Prefer the feed-level "load more" item over tokens attached to other UI (e.g. sort chips).
        if let item = firstDict(named: "continuationItemRenderer", in: root), let found = token(in: item) {
            return found
        }
        return token(in: root)
    }

    public nonisolated static func normalizeURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("//") {
            return "https:" + trimmed
        }
        return trimmed
    }

    nonisolated static func standardYouTubeThumbnail(videoID: String, hd: Bool) -> String {
        hd ? "https://i.ytimg.com/vi/\(videoID)/hq720.jpg"
           : "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg"
    }

    /// The widest of the images listed. Only an entry with an address an image can be loaded
    /// from counts: one that is no entry at all, or whose address is not a web address with a
    /// host, would otherwise hide the ones that are.
    private nonisolated static func bestThumbnailURL(from list: [Any]?) -> String? {
        var best: (url: String, width: Int)?
        for entry in list ?? [] {
            guard let entry = entry as? [String: Any],
                  let url = normalizeURL(entry["url"] as? String),
                  let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
                  scheme == "https" || scheme == "http", !(parsed.host ?? "").isEmpty else { continue }
            let width = (entry["width"] as? Int) ?? 0
            if best.map({ width > $0.width }) ?? true { best = (url, width) }
        }
        return best?.url
    }

    private nonisolated static func extractText(_ node: Any?) -> String {
        guard let node else { return "" }
        if let str = node as? String { return str }
        guard let dict = node as? [String: Any] else { return "" }
        if let simple = dict["simpleText"] as? String { return simple }
        if let content = dict["content"] as? String { return content }
        if let runs = dict["runs"] as? [[String: Any]] {
            return runs.compactMap { $0["text"] as? String }.joined()
        }
        return ""
    }

    private nonisolated static func firstDict(named key: String, in node: Any) -> [String: Any]? {
        if let dict = node as? [String: Any] {
            if let hit = dict[key] as? [String: Any] { return hit }
            for v in dict.values {
                if let found = firstDict(named: key, in: v) { return found }
            }
        } else if let array = node as? [Any] {
            for item in array {
                if let found = firstDict(named: key, in: item) { return found }
            }
        }
        return nil
    }
}

import Foundation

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

/// Clean-room public YouTube browse, search, channel, playlist, and related-video client.
///
/// Design invariants:
/// - Zero extracted API keys, zero cookies, zero Google credentials, zero platform-protection bypass.
/// - Calls standard public `www.youtube.com/youtubei/v1/{browse,search,next}` JSON endpoints with a
///   plain unauthenticated `WEB` client context so signed-out browsing works immediately on first launch.
/// - Configurable `baseURL` so local fixture tests exercise the exact same parser and network path.
public actor PublicYouTubeBrowseClient {
    public static let defaultBaseURL = URL(string: "https://www.youtube.com")!
    public static let defaultUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let channelVideosTabParams = "EgZ2aWRlb3PyBgQKAjoA"

    private var baseURL: URL
    private let session: URLSession
    private var categoryCache: [YouTubeBrowseCategory: (fetchedAt: Date, page: PublicBrowsePage)] = [:]
    /// Larger than any single YouTube browse/search page, so a page is never truncated before its token.
    public static let fullPageLimit = 100
    private static let continuationEndpoints: Set<String> = ["browse", "search"]
    private let cacheTTL: TimeInterval = 300

    public init(baseURL: URL = PublicYouTubeBrowseClient.defaultBaseURL, session: URLSession? = nil) {
        self.baseURL = baseURL
        self.session = session ?? Self.makeSession()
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

        let json = try await post(
            endpoint: "browse",
            body: ["browseId": category.browseID]
        )
        let page = PublicBrowsePage(
            videos: Self.extractVideos(from: json, fallbackChannel: nil, limit: Self.fullPageLimit),
            continuationToken: Self.extractContinuationToken(from: json)
        )
        categoryCache[category] = (now, page)
        return page
    }

    /// Loads the next page of a browse (category grid, channel uploads, playlist) or search feed.
    /// `endpoint` is `"browse"` or `"search"`, matching the request that returned `token`.
    /// Videos past `limit` on the returned page are dropped, so keep the default to page without gaps.
    public func fetchContinuation(endpoint: String, token: String, limit: Int = PublicYouTubeBrowseClient.fullPageLimit) async throws -> PublicBrowsePage {
        guard Self.continuationEndpoints.contains(endpoint), !token.isEmpty else {
            throw PublicBrowseError.invalidURL
        }
        let json = try await post(endpoint: endpoint, body: ["continuation": token])
        return PublicBrowsePage(
            videos: Self.extractVideos(from: json, fallbackChannel: nil, limit: limit),
            channels: endpoint == "search" ? Self.extractChannels(from: json, limit: 8) : [],
            continuationToken: Self.extractContinuationToken(from: json)
        )
    }

    public func search(query: String, limit: Int = 24) async throws -> PublicSearchResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return PublicSearchResult(videos: [], channels: [])
        }
        let json = try await post(
            endpoint: "search",
            body: ["query": trimmed]
        )
        let channels = Self.extractChannels(from: json, limit: 8)
        let videos = Self.extractVideos(from: json, fallbackChannel: nil, limit: limit)
        return PublicSearchResult(
            videos: videos,
            channels: channels,
            continuationToken: Self.extractContinuationToken(from: json)
        )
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

    public func fetchVideoContext(videoID: String, relatedLimit: Int = 18) async throws -> PublicVideoContext {
        let json = try await post(
            endpoint: "next",
            body: ["videoId": videoID]
        )
        return Self.parseVideoContext(videoID: videoID, json: json, relatedLimit: relatedLimit)
    }

    /// `knownChannel` is what the caller already has of the channel, such as the name on the card
    /// it was opened from. The page keeps it wherever the reply says nothing.
    public func fetchChannelPage(
        channelID: String,
        knownChannel: YouTubeChannel? = nil,
        limit: Int = 30
    ) async throws -> PublicChannelPage {
        let json = try await post(
            endpoint: "browse",
            body: [
                "browseId": channelID,
                "params": Self.channelVideosTabParams,
            ]
        )
        return Self.parseChannelPage(channelID: channelID, json: json, knownChannel: knownChannel, limit: limit)
    }

    public func fetchPublicPlaylist(playlistID: String, limit: Int = 30) async throws -> [YouTubeVideo] {
        let browseID = playlistID.hasPrefix("VL") ? playlistID : "VL\(playlistID)"
        let json = try await post(
            endpoint: "browse",
            body: ["browseId": browseID]
        )
        return Self.extractVideos(from: json, fallbackChannel: nil, limit: limit)
    }

    // MARK: - HTTP Core

    private func post(endpoint: String, body: [String: Any]) async throws -> [String: Any] {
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
        payload["context"] = [
            "client": [
                "clientName": "WEB",
                "clientVersion": "2.20261201.00.00",
                "hl": "en",
                "gl": "US",
            ]
        ]

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        ProfileTrace.tag(&request)

        let operation: LocalDebugLog.Operation = endpoint == "search" ? .search : endpoint == "next" ? .next : .browse
        do {
            let (data, response) = try await session.data(for: request, delegate: ProfileTrace.taskDelegate)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                throw PublicBrowseError.httpError(statusCode: status)
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw PublicBrowseError.decodingFailed
            }
            LocalDebugLog.shared.record(operation, .succeeded)
            return json
        } catch {
            LocalDebugLog.shared.failed(operation, error)
            throw error
        }
    }

    // MARK: - Pure Static Parsers (directly unit-testable)

    public nonisolated static func extractVideos(
        from root: Any,
        fallbackChannel: YouTubeChannel?,
        limit: Int
    ) -> [YouTubeVideo] {
        var results: [YouTubeVideo] = []
        var indexByID: [String: Int] = [:]
        /// How many of the videos listed have no channel avatar yet.
        var withoutAvatar = 0

        func appendIfValid(_ video: YouTubeVideo?) {
            guard let video, !video.id.isEmpty, !video.title.isEmpty else { return }
            if let index = indexByID[video.id] {
                // A later copy of a video already listed. The first keeps its place and takes
                // the channel avatar it lacked, when both copies name the same channel. A first
                // copy that names no channel takes the later one's with its avatar: it is the
                // same video.
                guard results[index].channelAvatarURL == nil, let avatar = video.channelAvatarURL else { return }
                if results[index].channelID.isEmpty { results[index].channelID = video.channelID }
                if results[index].channelID == video.channelID {
                    results[index].channelAvatarURL = avatar
                    withoutAvatar -= 1
                }
                return
            }
            // The limit counts videos, not copies: the walk goes on past it so that a video
            // already listed can still take its avatar from a later copy.
            guard results.count < limit else { return }
            indexByID[video.id] = results.count
            results.append(video)
            if video.channelAvatarURL == nil { withoutAvatar += 1 }
        }

        /// Past the limit a row matters only as a copy of a listed video that lacks its avatar,
        /// which its ID tells before the row is read: a long list cost ten times the reading
        /// when every row past the limit was read in full.
        func isWorthReading(_ id: Any?) -> Bool {
            guard results.count >= limit else { return true }
            guard let id = id as? String, let index = indexByID[id] else { return false }
            return results[index].channelAvatarURL == nil
        }

        func walk(_ node: Any) {
            // Nothing further in the list can add to what is kept.
            if results.count >= limit, withoutAvatar == 0 { return }
            if let dict = node as? [String: Any] {
                if let vr = dict["videoRenderer"] as? [String: Any] {
                    if isWorthReading(vr["videoId"]) { appendIfValid(parseVideoRenderer(vr, fallbackChannel: fallbackChannel)) }
                    return
                }
                if let vcr = dict["videoCardRenderer"] as? [String: Any] {
                    if isWorthReading(vcr["videoId"]) { appendIfValid(parseVideoCardRenderer(vcr, fallbackChannel: fallbackChannel)) }
                    return
                }
                if let lvm = dict["lockupViewModel"] as? [String: Any] {
                    if isWorthReading(lvm["contentId"]) { appendIfValid(parseLockupViewModel(lvm, fallbackChannel: fallbackChannel)) }
                    return
                }
                if let pvr = dict["playlistVideoRenderer"] as? [String: Any] {
                    if isWorthReading(pvr["videoId"]) { appendIfValid(parsePlaylistVideoRenderer(pvr, fallbackChannel: fallbackChannel)) }
                    return
                }
                if let gvr = dict["gridVideoRenderer"] as? [String: Any] {
                    if isWorthReading(gvr["videoId"]) { appendIfValid(parseVideoRenderer(gvr, fallbackChannel: fallbackChannel)) }
                    return
                }
                if let cvr = dict["compactVideoRenderer"] as? [String: Any] {
                    if isWorthReading(cvr["videoId"]) { appendIfValid(parseVideoRenderer(cvr, fallbackChannel: fallbackChannel)) }
                    return
                }
                if let slvm = dict["shortsLockupViewModel"] as? [String: Any] {
                    // A Short carries no channel avatar: past the limit it has nothing to give.
                    if results.count < limit { appendIfValid(parseShortsLockupViewModel(slvm, fallbackChannel: fallbackChannel)) }
                    return
                }
                if let rir = dict["reelItemRenderer"] as? [String: Any] {
                    if isWorthReading(rir["videoId"]) { appendIfValid(parseReelItemRenderer(rir, fallbackChannel: fallbackChannel)) }
                    return
                }
                for value in dict.values { walk(value) }
            } else if let array = node as? [Any] {
                for item in array { walk(item) }
            }
        }

        walk(root)
        return results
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

    public nonisolated static func parseVideoContext(
        videoID: String,
        json: [String: Any],
        relatedLimit: Int = 18
    ) -> PublicVideoContext {
        var title = ""
        var description = ""
        var channel: YouTubeChannel?
        var durationSeconds: Double = 0

        if let primary = firstDict(named: "videoPrimaryInfoRenderer", in: json) {
            title = extractText(primary["title"])
        }

        if let secondary = firstDict(named: "videoSecondaryInfoRenderer", in: json) {
            if let attrDesc = secondary["attributedDescription"] as? [String: Any],
               let content = attrDesc["content"] as? String {
                description = content
            } else {
                description = extractText(secondary["description"])
            }

            if let owner = (secondary["owner"] as? [String: Any])?["videoOwnerRenderer"] as? [String: Any] {
                let channelTitle = extractText(owner["title"])
                let subLabel = extractText(owner["subscriberCountText"])
                let avatar = bestThumbnailURL(from: (owner["thumbnail"] as? [String: Any])?["thumbnails"] as? [Any])
                let channelID = extractBrowseID(from: owner) ?? ""
                if !channelTitle.isEmpty {
                    channel = YouTubeChannel(
                        id: channelID,
                        title: channelTitle,
                        subscriberLabel: subLabel,
                        avatarURL: avatar
                    )
                }
            }
        }

        // Pull related videos from secondaryResults so we don't accidentally include the current video.
        let relatedRoot: Any = firstDict(named: "secondaryResults", in: json) ?? json
        let related = extractVideos(from: relatedRoot, fallbackChannel: nil, limit: relatedLimit + 2)
            .filter { $0.id != videoID }
            .prefix(relatedLimit)

        if let firstDur = firstString(named: "lengthSeconds", in: json), let parsed = Double(firstDur) {
            durationSeconds = parsed
        }
        let chapters = parseDescriptionChapters(description, totalDuration: durationSeconds)

        return PublicVideoContext(
            videoID: videoID,
            title: title,
            descriptionText: description,
            channel: channel,
            chapters: chapters,
            relatedVideos: Array(related)
        )
    }

    /// Not every reply names its channel. One for a channel that does not exist has a header with
    /// no title, and an auto-generated channel has a header of another kind with its name only in
    /// the page metadata. So the name comes from the header, else the metadata, else
    /// `knownChannel`; the handle, subscriber count and avatar are kept from `knownChannel` too
    /// where the reply has none.
    public nonisolated static func parseChannelPage(
        channelID: String,
        json: [String: Any],
        knownChannel: YouTubeChannel? = nil,
        limit: Int = 30
    ) -> PublicChannelPage {
        var title = ""
        var handle = knownChannel?.handle
        var subscriberLabel = knownChannel?.subscriberLabel ?? ""
        var avatarURL = knownChannel?.avatarURL
        var bannerURL: String?
        var description = ""

        if let pageHeader = firstDict(named: "pageHeaderViewModel", in: json) {
            title = extractDynamicText(pageHeader["title"])

            if let banner = pageHeader["banner"] as? [String: Any] {
                bannerURL = bestImageSourceURL(in: banner)
            }
            if let image = pageHeader["image"] as? [String: Any] {
                avatarURL = bestImageSourceURL(in: image) ?? avatarURL
            }
            if let descPreview = pageHeader["description"] as? [String: Any] {
                description = extractDynamicText(descPreview)
            }
            if let metaRows = (pageHeader["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any],
               let rows = metaRows["metadataRows"] as? [[String: Any]] {
                let parts = rows.flatMap { row -> [String] in
                    (row["metadataParts"] as? [[String: Any]] ?? []).compactMap { part in
                        (part["text"] as? [String: Any])?["content"] as? String
                    }
                }
                for part in parts {
                    if part.hasPrefix("@") {
                        handle = part
                    } else if part.lowercased().contains("subscriber") {
                        subscriberLabel = part
                    }
                }
            }
        } else if let c4 = firstDict(named: "c4TabbedHeaderRenderer", in: json) {
            title = c4["title"] as? String ?? ""
            avatarURL = bestThumbnailURL(from: (c4["avatar"] as? [String: Any])?["thumbnails"] as? [Any])
                ?? avatarURL
            bannerURL = bestThumbnailURL(from: (c4["banner"] as? [String: Any])?["thumbnails"] as? [Any])
            let subscribers = extractText(c4["subscriberCountText"])
            if !subscribers.isEmpty { subscriberLabel = subscribers }
            let handleText = extractText(c4["channelHandleText"])
            if !handleText.isEmpty { handle = handleText }
        }

        let metadata = firstDict(named: "channelMetadataRenderer", in: json)
        if title.isEmpty {
            title = metadata?["title"] as? String ?? ""
        }
        // The metadata has the avatar at 900 px, where a header stops at 160, and it is the only
        // place an auto-generated channel has one.
        if let largest = bestThumbnailURL(from: (metadata?["avatar"] as? [String: Any])?["thumbnails"] as? [Any]) {
            avatarURL = largest
        }
        if title.isEmpty {
            title = knownChannel?.title ?? ""
        }
        if title.isEmpty {
            title = "Channel"
        }

        let channel = YouTubeChannel(
            id: channelID,
            title: title,
            handle: handle,
            subscriberLabel: subscriberLabel,
            avatarURL: avatarURL
        )
        let videos = extractVideos(from: json, fallbackChannel: channel, limit: limit)
        return PublicChannelPage(
            channel: channel,
            bannerURL: bannerURL,
            descriptionText: description,
            videos: videos,
            continuationToken: extractContinuationToken(from: json)
        )
    }

    // MARK: - Individual Renderer Parsers

    private nonisolated static func parseVideoRenderer(
        _ dict: [String: Any],
        fallbackChannel: YouTubeChannel?
    ) -> YouTubeVideo? {
        guard let videoID = dict["videoId"] as? String, !videoID.isEmpty else { return nil }
        let title = extractText(dict["title"])
        guard !title.isEmpty else { return nil }

        let ownerText = extractText(dict["ownerText"])
        let longByline = extractText(dict["longBylineText"])
        let shortByline = extractText(dict["shortBylineText"])
        let channelTitle = [ownerText, longByline, shortByline, fallbackChannel?.title ?? ""]
            .first { !$0.isEmpty } ?? "YouTube"

        // The channel's avatar beside the video, as a topic's list and search results carry it.
        // It links to the channel too, which names the owner when the byline has no link.
        let avatarRenderer = (dict["channelThumbnailSupportedRenderers"] as? [String: Any])?["channelThumbnailWithLinkRenderer"]
        let linkedChannelID = extractBrowseID(from: dict["ownerText"])
            ?? extractBrowseID(from: dict["longBylineText"])
            ?? extractBrowseID(from: dict["shortBylineText"])
            ?? extractBrowseID(from: avatarRenderer)
        let channelID = linkedChannelID ?? fallbackChannel?.id ?? ""

        let thumbs = (dict["thumbnail"] as? [String: Any])?["thumbnails"] as? [Any]
        let thumbURL = bestThumbnailURL(from: thumbs) ?? standardYouTubeThumbnail(videoID: videoID, hd: false)
        let bannerURL = preferredBannerURL(videoID: videoID, fallbackThumbnail: thumbURL)
        let byline = [ownerText, longByline, shortByline].first { !$0.isEmpty }
        // A link that names the page's channel settles whose video it is, whatever name the
        // byline gives: an artist's video on their "- Topic" channel is credited to the artist.
        // Only a byline with no link is weighed by its name.
        let avatarURL = avatarRenderer.flatMap(bestImageSourceURL(in:))
            ?? fallbackAvatar(of: fallbackChannel, for: channelID, byline: linkedChannelID == nil ? byline : nil)

        let lengthStr = extractText(dict["lengthText"])
        let durationSeconds = parseClockDuration(lengthStr)
        let views = extractText(dict["shortViewCountText"]).isEmpty
            ? extractText(dict["viewCountText"])
            : extractText(dict["shortViewCountText"])
        let published = extractText(dict["publishedTimeText"])
        let desc = extractText(dict["descriptionSnippet"])
        let isLive = containsLiveMarker(dict["badges"])
            || containsLiveMarker(dict["thumbnailOverlays"])
            || views.lowercased().contains("watching")
        let isShort = containsShortMarker(dict)
            || YouTubeVideo.containsShortHashtag(title)
            || YouTubeVideo.containsShortHashtag(desc)

        return YouTubeVideo(
            id: videoID,
            title: title,
            channelID: channelID,
            channelTitle: channelTitle,
            channelAvatarURL: avatarURL,
            descriptionText: desc,
            thumbnailURL: thumbURL,
            bannerURL: bannerURL,
            durationSeconds: durationSeconds,
            publishedLabel: published,
            viewCountLabel: views,
            isLive: isLive,
            isShort: isShort
        )
    }

    private nonisolated static func parseVideoCardRenderer(
        _ dict: [String: Any],
        fallbackChannel: YouTubeChannel?
    ) -> YouTubeVideo? {
        guard let videoID = dict["videoId"] as? String, !videoID.isEmpty else { return nil }
        let title = extractText(dict["title"])
        guard !title.isEmpty else { return nil }

        let byline = extractText(dict["bylineText"])
        let channelTitle = !byline.isEmpty ? byline : (fallbackChannel?.title ?? "YouTube")
        let channelID = extractBrowseID(from: dict["bylineText"]) ?? fallbackChannel?.id ?? ""

        let thumbs = (dict["thumbnail"] as? [String: Any])?["thumbnails"] as? [Any]
        let thumbURL = bestThumbnailURL(from: thumbs) ?? standardYouTubeThumbnail(videoID: videoID, hd: false)
        let bannerURL = preferredBannerURL(videoID: videoID, fallbackThumbnail: thumbURL)
        let durationSeconds = parseClockDuration(extractText(dict["lengthText"]))
        let views = extractText(dict["metadataText"])
        let isLive = containsLiveMarker(dict["badges"])
            || containsLiveMarker(dict["thumbnailOverlays"])
            || views.lowercased().contains("watching")
        let isShort = containsShortMarker(dict) || YouTubeVideo.containsShortHashtag(title)

        return YouTubeVideo(
            id: videoID,
            title: title,
            channelID: channelID,
            channelTitle: channelTitle,
            thumbnailURL: thumbURL,
            bannerURL: bannerURL,
            durationSeconds: durationSeconds,
            viewCountLabel: views,
            isLive: isLive,
            isShort: isShort
        )
    }

    private nonisolated static func parseLockupViewModel(
        _ dict: [String: Any],
        fallbackChannel: YouTubeChannel?
    ) -> YouTubeVideo? {
        // Ignore playlists/mixes/collections inside lockupViewModel unless it's a video.
        if let contentType = dict["contentType"] as? String,
           contentType != "LOCKUP_CONTENT_TYPE_VIDEO",
           contentType != "LOCKUP_CONTENT_TYPE_LIVE_VIDEO" {
            return nil
        }
        guard let videoID = dict["contentId"] as? String, !videoID.isEmpty else { return nil }

        let metadataVM = (dict["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
        let title = (metadataVM?["title"] as? [String: Any])?["content"] as? String ?? ""
        guard !title.isEmpty else { return nil }

        var channelTitle = fallbackChannel?.title ?? ""
        var views = ""
        var published = ""

        if let contentMeta = (metadataVM?["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any],
           let rows = contentMeta["metadataRows"] as? [[String: Any]] {
            var flatParts: [String] = []
            for (rowIdx, row) in rows.enumerated() {
                let parts = (row["metadataParts"] as? [[String: Any]] ?? []).compactMap { part -> String? in
                    let raw = (part["text"] as? [String: Any])?["content"] as? String
                    return raw?.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }

                if rowIdx == 0, let first = parts.first, channelTitle.isEmpty {
                    // On channel upload pages row 0 is views/age because channel is implied.
                    if !looksLikeViewCount(first) && !looksLikeRelativeAge(first) {
                        channelTitle = first
                        continue
                    }
                }
                flatParts.append(contentsOf: parts)
            }

            for part in flatParts {
                if views.isEmpty && looksLikeViewCount(part) {
                    views = part.lowercased().contains("view") || part.lowercased().contains("watching")
                        ? part
                        : "\(part) views"
                } else if published.isEmpty && looksLikeRelativeAge(part) {
                    published = part
                }
            }
        }

        if channelTitle.isEmpty {
            if let a11y = ((metadataVM?["image"] as? [String: Any])?["decoratedAvatarViewModel"] as? [String: Any])?["a11yLabel"] as? String,
               a11y.hasPrefix("Go to channel ") {
                channelTitle = String(a11y.dropFirst("Go to channel ".count))
            } else {
                channelTitle = fallbackChannel?.title ?? "YouTube"
            }
        }

        let channelID = extractBrowseID(from: metadataVM?["image"]) ?? fallbackChannel?.id ?? ""
        // One channel's avatar; a stack of several artists' has no one channel to stand for.
        let avatarURL = ((metadataVM?["image"] as? [String: Any])?["decoratedAvatarViewModel"])
            .flatMap(bestImageSourceURL(in:)) ?? fallbackAvatar(of: fallbackChannel, for: channelID)

        let thumbVM = (dict["contentImage"] as? [String: Any])?["thumbnailViewModel"] as? [String: Any]
        let thumbSources = (thumbVM?["image"] as? [String: Any])?["sources"] as? [Any]
        let thumbURL = bestThumbnailURL(from: thumbSources) ?? standardYouTubeThumbnail(videoID: videoID, hd: false)
        let bannerURL = preferredBannerURL(videoID: videoID, fallbackThumbnail: thumbURL)

        var durationSeconds: Double = 0
        if let badge = firstDict(named: "thumbnailBadgeViewModel", in: thumbVM ?? [:]),
           let badgeText = badge["text"] as? String {
            durationSeconds = parseClockDuration(badgeText)
        }
        let isLive = dict["contentType"] as? String == "LOCKUP_CONTENT_TYPE_LIVE_VIDEO"
            || containsLiveMarker(thumbVM)
            || views.lowercased().contains("watching")
        let isShort = containsShortMarker(dict) || YouTubeVideo.containsShortHashtag(title)

        return YouTubeVideo(
            id: videoID,
            title: title,
            channelID: channelID,
            channelTitle: channelTitle,
            channelAvatarURL: avatarURL,
            thumbnailURL: thumbURL,
            bannerURL: bannerURL,
            durationSeconds: durationSeconds,
            publishedLabel: published,
            viewCountLabel: views,
            isLive: isLive,
            isShort: isShort
        )
    }

    private nonisolated static func parseShortsLockupViewModel(
        _ dict: [String: Any],
        fallbackChannel: YouTubeChannel?
    ) -> YouTubeVideo? {
        let entityID = (dict["entityId"] as? String) ?? ""
        let reelVideoID = ((dict["onTap"] as? [String: Any])?["innertubeCommand"] as? [String: Any])
            .flatMap { ($0["reelWatchEndpoint"] as? [String: Any])?["videoId"] as? String }
        let videoID = reelVideoID ?? (entityID.hasPrefix("shorts-shelf-item-") ? String(entityID.dropFirst("shorts-shelf-item-".count)) : "")
        guard !videoID.isEmpty else { return nil }

        let overlay = dict["overlayMetadata"] as? [String: Any]
        let title = ((overlay?["primaryText"] as? [String: Any])?["content"] as? String)
            ?? (dict["accessibilityText"] as? String)
            ?? ""
        guard !title.isEmpty else { return nil }

        let views = (overlay?["secondaryText"] as? [String: Any])?["content"] as? String ?? ""
        let thumbs = (dict["thumbnail"] as? [String: Any])?["sources"] as? [Any]
        let thumbURL = bestThumbnailURL(from: thumbs) ?? standardYouTubeThumbnail(videoID: videoID, hd: false)
        return YouTubeVideo(
            id: videoID,
            title: title,
            channelID: fallbackChannel?.id ?? "",
            channelTitle: fallbackChannel?.title ?? "Shorts",
            thumbnailURL: thumbURL,
            bannerURL: preferredBannerURL(videoID: videoID, fallbackThumbnail: thumbURL),
            durationSeconds: 0,
            viewCountLabel: views,
            isLive: false,
            isShort: true
        )
    }

    private nonisolated static func parseReelItemRenderer(
        _ dict: [String: Any],
        fallbackChannel: YouTubeChannel?
    ) -> YouTubeVideo? {
        guard let videoID = dict["videoId"] as? String, !videoID.isEmpty else { return nil }
        let title = extractText(dict["headline"])
        guard !title.isEmpty else { return nil }
        let views = extractText(dict["viewCountText"])
        let thumbs = (dict["thumbnail"] as? [String: Any])?["thumbnails"] as? [Any]
        let thumbURL = bestThumbnailURL(from: thumbs) ?? standardYouTubeThumbnail(videoID: videoID, hd: false)
        return YouTubeVideo(
            id: videoID,
            title: title,
            channelID: fallbackChannel?.id ?? "",
            channelTitle: fallbackChannel?.title ?? "Shorts",
            thumbnailURL: thumbURL,
            bannerURL: preferredBannerURL(videoID: videoID, fallbackThumbnail: thumbURL),
            durationSeconds: 0,
            viewCountLabel: views,
            isLive: false,
            isShort: true
        )
    }

    private nonisolated static func containsShortMarker(_ node: Any?) -> Bool {
        guard let node else { return false }
        if let dict = node as? [String: Any] {
            if dict["reelWatchEndpoint"] != nil { return true }
            if let style = dict["style"] as? String, style.uppercased() == "SHORTS" { return true }
            if let url = dict["url"] as? String, url.contains("/shorts/") { return true }
            if let text = dict["text"] as? String, text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "SHORTS" {
                return true
            }
            for value in dict.values where containsShortMarker(value) {
                return true
            }
        } else if let arr = node as? [Any] {
            for item in arr where containsShortMarker(item) {
                return true
            }
        }
        return false
    }

    private nonisolated static func parsePlaylistVideoRenderer(
        _ dict: [String: Any],
        fallbackChannel: YouTubeChannel?
    ) -> YouTubeVideo? {
        guard let videoID = dict["videoId"] as? String, !videoID.isEmpty else { return nil }
        let title = extractText(dict["title"])
        guard !title.isEmpty else { return nil }
        let channelTitle = extractText(dict["shortBylineText"]).isEmpty
            ? (fallbackChannel?.title ?? "YouTube")
            : extractText(dict["shortBylineText"])
        let channelID = extractBrowseID(from: dict["shortBylineText"]) ?? fallbackChannel?.id ?? ""
        let thumbs = (dict["thumbnail"] as? [String: Any])?["thumbnails"] as? [Any]
        let thumbURL = bestThumbnailURL(from: thumbs) ?? standardYouTubeThumbnail(videoID: videoID, hd: false)
        let durationSeconds = (dict["lengthSeconds"] as? String).flatMap(Double.init)
            ?? parseClockDuration(extractText(dict["lengthText"]))
        return YouTubeVideo(
            id: videoID,
            title: title,
            channelID: channelID,
            channelTitle: channelTitle,
            thumbnailURL: thumbURL,
            bannerURL: preferredBannerURL(videoID: videoID, fallbackThumbnail: thumbURL),
            durationSeconds: durationSeconds
        )
    }

    // MARK: - Helpers

    private nonisolated static let liveMarkers: Set<String> = [
        "LIVE", "LIVE NOW", "BADGE_STYLE_TYPE_LIVE_NOW", "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE",
    ]

    /// True when a badge/overlay subtree carries a live style (`BADGE_STYLE_TYPE_LIVE_NOW`,
    /// `THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE`, time-status style `LIVE`) or a bare "LIVE" label.
    private nonisolated static func containsLiveMarker(_ node: Any?) -> Bool {
        if let str = node as? String {
            return liveMarkers.contains(str.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
        }
        if let dict = node as? [String: Any] {
            return dict.values.contains { containsLiveMarker($0) }
        }
        if let array = node as? [Any] {
            return array.contains { containsLiveMarker($0) }
        }
        return false
    }

    public nonisolated static func parseClockDuration(_ raw: String) -> Double {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains(":") else { return 0 }
        let parts = trimmed.split(separator: ":").compactMap { Int($0) }
        guard !parts.isEmpty else { return 0 }
        if parts.count == 2 {
            return Double(parts[0] * 60 + parts[1])
        }
        if parts.count == 3 {
            return Double(parts[0] * 3600 + parts[1] * 60 + parts[2])
        }
        return 0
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

    private nonisolated static func preferredBannerURL(videoID: String, fallbackThumbnail: String?) -> String? {
        if let fallbackThumbnail, !fallbackThumbnail.contains("i.ytimg.com") {
            // Preserve local fixture or non-YouTube image URLs directly.
            return fallbackThumbnail
        }
        return standardYouTubeThumbnail(videoID: videoID, hd: true)
    }

    /// The avatar of the channel whose page the list is on, for a video of that channel. A video
    /// the list names another channel for does not take it.
    private nonisolated static func fallbackAvatar(of channel: YouTubeChannel?, for channelID: String, byline: String? = nil) -> String? {
        guard let channel, channel.id == channelID else { return nil }
        // A byline with no link leaves the page's channel as the owner. When it names someone
        // else, the page's avatar is not theirs.
        if let byline, byline.compare(channel.title, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame { return nil }
        return channel.avatarURL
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

    private nonisolated static func bestImageSourceURL(in node: Any) -> String? {
        bestThumbnailURL(from: firstArray(named: "sources", in: node))
            ?? bestThumbnailURL(from: firstArray(named: "thumbnails", in: node))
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

    private nonisolated static func extractDynamicText(_ node: Any?) -> String {
        guard let dict = node as? [String: Any] else { return "" }
        if let text = (dict["dynamicTextViewModel"] as? [String: Any])?["text"] as? [String: Any],
           let content = text["content"] as? String {
            return content
        }
        if let text = (dict["descriptionPreviewViewModel"] as? [String: Any])?["description"] as? [String: Any],
           let content = text["content"] as? String {
            return content
        }
        return extractText(dict)
    }

    private nonisolated static func extractBrowseID(from node: Any?) -> String? {
        guard let node else { return nil }
        if let ep = firstDict(named: "browseEndpoint", in: node),
           let id = ep["browseId"] as? String,
           id.hasPrefix("UC") {
            return id
        }
        return nil
    }

    private nonisolated static func looksLikeViewCount(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("view") || lower.contains("watching") { return true }
        // Compact view badges such as "4.2M", "128K", "910"
        let trimmed = lower.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first.isNumber else { return false }
        return trimmed.hasSuffix("k") || trimmed.hasSuffix("m") || trimmed.hasSuffix("b")
    }

    private nonisolated static func looksLikeRelativeAge(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("ago") || lower.contains("streamed") || lower.contains("premiered")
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

    private nonisolated static func firstArray(named key: String, in node: Any) -> [Any]? {
        if let dict = node as? [String: Any] {
            if let hit = dict[key] as? [Any] { return hit }
            for v in dict.values {
                if let found = firstArray(named: key, in: v) { return found }
            }
        } else if let array = node as? [Any] {
            for item in array {
                if let found = firstArray(named: key, in: item) { return found }
            }
        }
        return nil
    }

    private nonisolated static func firstString(named key: String, in node: Any) -> String? {
        if let dict = node as? [String: Any] {
            if let hit = dict[key] as? String { return hit }
            for v in dict.values {
                if let found = firstString(named: key, in: v) { return found }
            }
        } else if let array = node as? [Any] {
            for item in array {
                if let found = firstString(named: key, in: item) { return found }
            }
        }
        return nil
    }
}

extension PublicYouTubeBrowseClient {
    /// Chapters listed in a video description, such as `0:00 Intro`.
    static func parseDescriptionChapters(_ description: String, totalDuration: Double) -> [VideoChapter] {
        var markers: [(Double, String)] = []
        let regex = try? NSRegularExpression(pattern: #"^(\d{1,2}:)?(\d{1,2}):(\d{2})\s+(.+)$"#)
        for line in description.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            guard let match = regex?.firstMatch(in: trimmed, range: range) else { continue }
            var secs: Double = 0
            if let hRange = Range(match.range(at: 1), in: trimmed) {
                let hStr = trimmed[hRange].replacingOccurrences(of: ":", with: "")
                secs += (Double(hStr) ?? 0) * 3600
            }
            if let mRange = Range(match.range(at: 2), in: trimmed),
                let sRange = Range(match.range(at: 3), in: trimmed),
                let tRange = Range(match.range(at: 4), in: trimmed) {
                secs += (Double(trimmed[mRange]) ?? 0) * 60
                secs += Double(trimmed[sRange]) ?? 0
                markers.append((secs, String(trimmed[tRange])))
            }
        }
        guard markers.count >= 2 else { return [] }
        return markers.enumerated().map { idx, entry in
            let end = idx + 1 < markers.count ? markers[idx + 1].0 : max(entry.0, totalDuration)
            return VideoChapter(title: entry.1, startSeconds: entry.0, endSeconds: end)
        }
    }
}

import Foundation
@_spi(Fixture) import YouTubeTVKit

/// The library's client backed by the local fixture server, for tests.
///
/// It implements the same API as the real client and holds no credentials: it names the fixture
/// account it serves with the plain `X-Fixture-Account` label, and its sign-in is scripted rather
/// than exchanged with anyone. The data routes it reads are the ones the fixture tests were
/// written against; the app itself never calls YouTube's Data API.
public actor FixtureYouTubeTVClient: YouTubeTVClient {
    public func prepare(videoID: String) async {}

    /// The code the scripted sign-in shows.
    public static let userCode = "ABCD-EFGH"

    private let baseURL: URL
    private let session: URLSession
    private var accounts: [YouTubeTVAccount] = []
    private var uploadTokens: [YouTubeTVContinuation: String] = [:]
    private var activeAccountID: String? {
        didSet {
            accountTurn += 1
            uploadTokens.removeAll()
        }
    }
    /// Counts the changes of the account in use, as the library does: a watch report belongs to
    /// the turn its tracking was issued in.
    private var accountTurn = 0

    /// `signedInAs` starts the client signed in to that fixture account, such as `"acct_a"`.
    public init(baseURL: URL, session: URLSession = .shared, signedInAs accountID: String? = nil) {
        self.baseURL = baseURL
        self.session = session
        if let accountID {
            accounts = [Self.account(accountID)]
            activeAccountID = accountID
        }
    }

    // MARK: - Accounts

    public func accounts() async throws -> [YouTubeTVAccount] {
        accounts
    }

    public func activeAccount() async throws -> YouTubeTVAccount? {
        accounts.first { $0.id == activeAccountID }
    }

    public func selectAccount(_ account: YouTubeTVAccount) async throws {
        guard accounts.contains(where: { $0.id == account.id }) else {
            throw YouTubeTVError.unknownAccount
        }
        activeAccountID = account.id
    }

    public func signOut(_ account: YouTubeTVAccount) async throws {
        guard accounts.contains(where: { $0.id == account.id }) else {
            throw YouTubeTVError.unknownAccount
        }
        accounts.removeAll { $0.id == account.id }
        if activeAccountID == account.id {
            activeAccountID = nil
        }
    }

    // MARK: - Sign-in

    private struct ScriptedSignIn: YouTubeTVSignIn {
        let userCode: String = FixtureYouTubeTVClient.userCode
        let verificationURL: URL = URL(string: "https://example.org/device")!
        let expiresAt: Date = Date().addingTimeInterval(600)
    }

    public func beginSignIn() async throws -> any YouTubeTVSignIn {
        ScriptedSignIn()
    }

    /// Signs in to the fixture server's first account. `YT_FIXTURE_APPROVAL_DELAY` (seconds) makes
    /// the scripted approval take that long, so a UI test can see the screen that waits for it.
    public func completeSignIn(_ signIn: any YouTubeTVSignIn) async throws -> YouTubeTVAccount {
        if let delay = Double(ProcessInfo.processInfo.environment["YT_FIXTURE_APPROVAL_DELAY"] ?? ""), delay > 0 {
            try await Task.sleep(for: .seconds(delay))
        }
        return try await signInAs("acct_a")
    }

    /// Scripts a sign-in to a fixture account, as if the user had approved it.
    public func signInAs(_ accountID: String) async throws -> YouTubeTVAccount {
        let account = Self.account(accountID)
        accounts.removeAll { $0.id == accountID }
        accounts.insert(account, at: 0)
        activeAccountID = accountID
        return account
    }

    private static func account(_ id: String) -> YouTubeTVAccount {
        YouTubeTVAccount(id: id, name: id == "acct_b" ? "Viewer B" : "Viewer A", email: "\(id)@example.test")
    }

    // MARK: - Personal content

    public func homeFeed() async throws -> YouTubeTVPage {
        try await requireSignedIn()
        return try await recommendationPage(0)
    }

    public func subscriptions() async throws -> YouTubeTVPage {
        let uploads = try await subscribedChannels().map { "UU" + $0.id.dropFirst(2) }
        var seen = Set<String>()
        var videos: [YouTubeTVVideo] = []
        // One request per channel, all at once, as the real feed arrives in one piece.
        let tasks = uploads.prefix(6).map { playlistID in
            Task { (try? await self.playlistVideos(playlistID).prefix(3).map { $0 }) ?? [] }
        }
        for task in tasks {
            for video in await task.value where seen.insert(video.id).inserted {
                videos.append(video)
            }
        }
        return YouTubeTVPage(sections: [YouTubeTVSection(title: nil, items: videos.map(YouTubeTVItem.video))])
    }

    public func library() async throws -> YouTubeTVPage {
        let playlists = try await savedPlaylists().items
        let liked = try await likedItems()
        return YouTubeTVPage(sections: [
            YouTubeTVSection(title: "Your playlists", items: playlists),
            YouTubeTVSection(title: "Liked videos", items: liked),
        ])
    }

    public func watchHistory() async throws -> YouTubeTVPage {
        try await requireSignedIn()
        return try await historyPage(0)
    }

    public func likedVideos() async throws -> YouTubeTVPage {
        YouTubeTVPage(sections: [YouTubeTVSection(title: nil, items: try await likedItems())])
    }

    public func watchLater() async throws -> YouTubeTVPage {
        try await requireSignedIn()
        return YouTubeTVPage(sections: [])
    }

    public func savedPlaylists() async throws -> YouTubeTVPage {
        let items = try await get("youtube/v3/playlists")["items"] as? [[String: Any]] ?? []
        return YouTubeTVPage(sections: [YouTubeTVSection(
            title: nil,
            items: items.compactMap(Self.playlist).map(YouTubeTVItem.playlist)
        )])
    }

    public func subscribedChannels() async throws -> [YouTubeTVChannel] {
        let items = try await get("youtube/v3/subscriptions")["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = (item["snippet"] as? [String: Any])?["resourceId"] as? [String: Any] else { return nil }
            guard let channelID = id["channelId"] as? String else { return nil }
            let snippet = item["snippet"] as? [String: Any] ?? [:]
            let avatar = ((snippet["thumbnails"] as? [String: Any])?["high"] as? [String: Any])?["url"] as? String
            return YouTubeTVChannel(id: channelID, title: snippet["title"] as? String ?? "", avatarURL: avatar.flatMap(URL.init(string:)))
        }
    }

    public func playlist(id: String) async throws -> YouTubeTVPage {
        let videos = try await playlistVideos(id).map(YouTubeTVItem.video)
        return YouTubeTVPage(sections: [YouTubeTVSection(title: nil, items: videos)])
    }

    public func channelMetadata(id: String) async throws -> YouTubeTVChannelMetadata {
        let data = try await response("browse", ["browseId": id])
        return try await parseChannel(channelID: id, json: data)
    }

    public func channel(id: String) async throws -> YouTubeTVChannelPage {
        let data = try await response("browse", ["browseId": id, "params": "EgZ2aWRlb3PyBgQKAjoA"])
        let cards = try await parseCards(json: data)
        let header = try? await parseChannel(channelID: id, json: data)
        let channel = YouTubeTVChannel(id: id, title: header?.title ?? "", handle: header?.handle,
                                       avatarURL: header?.thumbnails.last?.url, subscriberCountLabel: header?.subscriberLabel)
        return try YouTubeTVChannelPage(channel: channel, description: header?.description, bannerURL: header?.banner?.url,
                                        page: uploadPage(data), uploadCards: cards)
    }

    public func search(_ text: String) async throws -> YouTubeTVPage {
        let ids = try await get("youtube/v3/search", query: [URLQueryItem(name: "q", value: text)])["items"] as? [[String: Any]] ?? []
        let videoIDs = ids.compactMap { ($0["id"] as? [String: Any])?["videoId"] as? String }
        let videos = try await videos(withIDs: videoIDs).map(YouTubeTVItem.video)
        return YouTubeTVPage(sections: [YouTubeTVSection(title: nil, items: videos)])
    }

    public func videoMetadata(id: String, parts: [YouTubeTVVideoPart]) async throws -> YouTubeTVVideoMetadata {
        let data = try await response("player", ["videoId": id])
        return try await parseVideo(json: data, videoID: id, parts: parts)
    }

    public func video(id: String) async throws -> YouTubeTVVideoDetails {
        let data = try await response("next", ["videoId": id])
        let cards = try await parseCards(json: data)
        var video: YouTubeTVVideo?
        var rating: YouTubeTVRating?
        if activeAccountID != nil {
            video = try await videos(withIDs: [id]).first
            let ratings = try await get("youtube/v3/videos/getRating", query: [URLQueryItem(name: "id", value: id)])["items"] as? [[String: Any]]
            rating = Self.rating(ratings?.first?["rating"] as? String)
        }
        return YouTubeTVVideoDetails(
            videoID: id, title: video?.title ?? "",
            channel: video?.channelID.map { YouTubeTVChannel(id: $0, title: video?.channelTitle ?? "") },
            viewCountLabel: video?.viewCountLabel, isLive: video?.isLive ?? false, rating: rating,
            related: YouTubeTVPage(sections: []), relatedCards: cards
        )
    }

    private func response(_ endpoint: String, _ body: [String: String]) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent("youtubei/v1/\(endpoint)"))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw PublicBrowseError.httpError(statusCode: status) }
        return data
    }

    private func uploadPage(_ data: Data, items: [YouTubeTVItem] = []) throws -> YouTubeTVPage {
        var continuation: YouTubeTVContinuation?
        if let token = PublicYouTubeBrowseClient.extractContinuationToken(from: try JSONSerialization.jsonObject(with: data)) {
            let next = YouTubeTVContinuation.continuation(token: token)
            uploadTokens[next] = token
            continuation = next
        }
        return YouTubeTVPage(sections: [YouTubeTVSection(title: nil, items: items, continuation: continuation)])
    }

    public func loadMore(_ continuation: YouTubeTVContinuation) async throws -> YouTubeTVPage {
        if let token = uploadTokens[continuation] {
            let data = try await response("browse", ["continuation": token])
            // Only the initial listing carries cards. Continuations return section items.
            let cards = try await parseCards(json: data)
            let items = cards.compactMap { card -> YouTubeTVItem? in
                guard card.isPlayable != false, let title = card.title else { return nil }
                return .video(YouTubeTVVideo(
                    id: card.id, title: title, channelID: card.channelID, channelTitle: card.channelTitle,
                    thumbnailURL: card.thumbnails.last?.url, durationSeconds: card.durationSeconds,
                    viewCountLabel: card.viewCountLabel, publishedLabel: card.publishedLabel,
                    isLive: card.contentKind.kind == "stream", isShort: card.contentKind.kind == "short"
                ))
            }
            return try uploadPage(data, items: items)
        }
        for page in 1...100 where continuation == .continuation(token: "recommendations-\(page)") {
            return try await recommendationPage(page)
        }
        for page in 1...100 where continuation == .continuation(token: "history-\(page)") {
            return try await historyPage(page)
        }
        return YouTubeTVPage(sections: [])
    }

    // MARK: - Playback

    public func playback(videoID: String) async throws -> YouTubeTVPlayback {
        // Fixture tests play through the local stream resolver instead.
        throw YouTubeTVError.streamsUnavailable
    }

    // MARK: - Actions

    public func setRating(_ rating: YouTubeTVRating, forVideo videoID: String) async throws {
        _ = try await get(
            "youtube/v3/videos/rate",
            query: [URLQueryItem(name: "id", value: videoID), URLQueryItem(name: "rating", value: Self.fixtureRating(rating))],
            method: "POST"
        )
    }

    public func subscribe(toChannelID channelID: String) async throws {}

    public func unsubscribe(fromChannelID channelID: String) async throws {}

    public func addToWatchLater(videoID: String) async throws {
        try await requireSignedIn()
    }

    public func removeFromWatchLater(videoID: String) async throws {
        try await requireSignedIn()
    }

    // MARK: - Watch history

    /// Read from the fixture server's player answer the way the library reads YouTube's.
    public func watchTracking(videoID: String, accountID: String) async throws -> YouTubeTVWatchTracking? {
        let turn = accountTurn
        let answer = try await get("fixture/player", query: [URLQueryItem(name: "videoId", value: videoID)], as: accountID)
        guard activeAccountID == accountID, accountTurn == turn else { throw YouTubeTVError.notSignedIn }
        let address = ((answer["playbackTracking"] as? [String: Any])?["videostatsWatchtimeUrl"] as? [String: Any])?["baseUrl"] as? String
        return address.flatMap { YouTubeTVWatchTracking(videoID: videoID, watchtimeAddress: $0) }?.issued(inAccountTurn: turn)
    }

    /// The library's own request for the report, sent to the fixture server's stats routes.
    public func report(_ ping: YouTubeTVWatchPing, accountID: String) async throws {
        guard ping.tracking.accountTurn == accountTurn else { throw YouTubeTVError.notSignedIn }
        _ = try await get(ping.path, query: ping.queryItems, as: accountID)
    }

    // MARK: - Fixture data

    private func recommendationPage(_ page: Int) async throws -> YouTubeTVPage {
        let payload = try await get(
            "fixture/recommendations",
            query: [URLQueryItem(name: "page", value: String(page))]
        )
        let items = (payload["items"] as? [[String: Any]] ?? []).compactMap(Self.video).map(YouTubeTVItem.video)
        let continuation = (payload["nextPage"] as? Int).map {
            YouTubeTVContinuation.continuation(token: "recommendations-\($0)")
        }
        return YouTubeTVPage(sections: [
            YouTubeTVSection(title: nil, items: items, continuation: continuation)
        ])
    }

    /// One untitled list, as YouTube's TV history page is.
    private func historyPage(_ page: Int) async throws -> YouTubeTVPage {
        let payload = try await get("fixture/history", query: [URLQueryItem(name: "page", value: String(page))])
        let items = (payload["items"] as? [[String: Any]] ?? []).compactMap(Self.video).map(YouTubeTVItem.video)
        let continuation = (payload["nextPage"] as? Int).map {
            YouTubeTVContinuation.continuation(token: "history-\($0)")
        }
        return YouTubeTVPage(sections: [YouTubeTVSection(title: nil, items: items, continuation: continuation)])
    }

    private func requireSignedIn() async throws {
        guard activeAccountID != nil else { throw YouTubeTVError.notSignedIn }
    }

    private func likedItems() async throws -> [YouTubeTVItem] {
        let channel = try await get("youtube/v3/channels")["items"] as? [[String: Any]]
        let likesID = ((channel?.first?["contentDetails"] as? [String: Any])?["relatedPlaylists"] as? [String: Any])?["likes"] as? String
        guard let likesID else { return [] }
        return try await playlistVideos(likesID).map(YouTubeTVItem.video)
    }

    /// The videos of one of the fixture server's playlists.
    private func playlistVideos(_ playlistID: String) async throws -> [YouTubeTVVideo] {
        let items = try await get("youtube/v3/playlistItems", query: [URLQueryItem(name: "playlistId", value: playlistID)])["items"] as? [[String: Any]] ?? []
        let ids = items.compactMap { item -> String? in
            if let id = (item["contentDetails"] as? [String: Any])?["videoId"] as? String {
                return id
            }
            return ((item["snippet"] as? [String: Any])?["resourceId"] as? [String: Any])?["videoId"] as? String
        }
        return try await videos(withIDs: ids)
    }

    private func videos(withIDs ids: [String]) async throws -> [YouTubeTVVideo] {
        guard !ids.isEmpty else { return [] }
        let items = try await get("youtube/v3/videos", query: [URLQueryItem(name: "id", value: ids.joined(separator: ","))])["items"] as? [[String: Any]] ?? []
        return items.compactMap(Self.video)
    }

    /// Asks the fixture server for account data, naming the account with a plain label. `pinned`
    /// names the account a request is for, which must be the one in use.
    private func get(_ path: String, query: [URLQueryItem] = [], method: String = "GET", as pinned: String? = nil) async throws -> [String: Any] {
        guard let accountID = activeAccountID, pinned == nil || pinned == accountID else { throw YouTubeTVError.notSignedIn }
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        components?.queryItems = query.isEmpty ? nil : query
        guard let url = components?.url else { throw YouTubeTVError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(accountID, forHTTPHeaderField: "X-Fixture-Account")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw YouTubeTVError.notSignedIn }
        guard (200..<300).contains(status) else {
            throw YouTubeTVError.requestFailed(statusCode: status, message: String(data: data, encoding: .utf8) ?? "")
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: - Reading the fixture server's records

    private static func playlist(_ item: [String: Any]) -> YouTubeTVPlaylist? {
        guard let id = item["id"] as? String else { return nil }
        let snippet = item["snippet"] as? [String: Any] ?? [:]
        return YouTubeTVPlaylist(
            id: id,
            title: snippet["title"] as? String ?? "",
            videoCount: (item["contentDetails"] as? [String: Any])?["itemCount"] as? Int,
            thumbnailURL: (snippet["thumbnails"] as? [String: Any])?["high"].flatMap { ($0 as? [String: Any])?["url"] as? String }.flatMap(URL.init(string:)),
            channelTitle: snippet["channelTitle"] as? String
        )
    }

    private static func video(_ item: [String: Any]) -> YouTubeTVVideo? {
        guard let id = item["id"] as? String else { return nil }
        let snippet = item["snippet"] as? [String: Any] ?? [:]
        let title = snippet["title"] as? String ?? ""
        let duration = durationSeconds((item["contentDetails"] as? [String: Any])?["duration"] as? String ?? "")
        let isLive = (snippet["liveBroadcastContent"] as? String ?? "none") != "none"
        // The place YouTube has for the account in the video, where the server has one.
        let watch = item["fixtureWatch"] as? [String: Any]
        return YouTubeTVVideo(
            id: id,
            title: title,
            channelID: snippet["channelId"] as? String,
            channelTitle: snippet["channelTitle"] as? String,
            thumbnailURL: (snippet["thumbnails"] as? [String: Any])?["high"].flatMap { ($0 as? [String: Any])?["url"] as? String }.flatMap(URL.init(string:)),
            durationSeconds: duration,
            viewCountLabel: viewCountLabel((item["statistics"] as? [String: Any])?["viewCount"] as? String),
            publishedLabel: String((snippet["publishedAt"] as? String ?? "").prefix(10)),
            isLive: isLive,
            isShort: !isLive && (YouTubeVideo.containsShortHashtag(title) || (duration > 0 && duration <= 61)),
            watchPercent: watch?["percent"] as? Int,
            resumePositionSeconds: watch?["resumeSeconds"] as? Double
        )
    }

    private static func fixtureRating(_ rating: YouTubeTVRating) -> String {
        switch rating {
        case .like: return "like"
        case .dislike: return "dislike"
        case .none: return "none"
        }
    }

    private static func rating(_ raw: String?) -> YouTubeTVRating? {
        switch raw {
        case "like": return .like
        case "dislike": return .dislike
        case "none": return YouTubeTVRating.none
        default: return nil
        }
    }

    private static func durationSeconds(_ raw: String) -> Double {
        var total = 0.0
        var number = ""
        for character in raw {
            if character.isNumber {
                number.append(character)
            } else if let value = Double(number) {
                switch character {
                case "D": total += value * 86400
                case "H": total += value * 3600
                case "M": total += value * 60
                case "S": total += value
                default: break
                }
                number = ""
            }
        }
        return total
    }

    private static func viewCountLabel(_ raw: String?) -> String? {
        guard let raw, let count = Int(raw), count > 0 else { return nil }
        if count >= 1_000_000 {
            return String(format: "%.1fM views", Double(count) / 1_000_000)
        }
        if count >= 1_000 {
            return String(format: "%.1fK views", Double(count) / 1_000)
        }
        return "\(count) views"
    }
}

import Foundation
import XCTest
@testable import YouTubeTV

/// LIVE badge detection and continuation pagination for `PublicYouTubeBrowseClient`.
/// Network tests use an in-process `URLProtocol` stub, so no fixture server is needed.
final class BrowsePaginationTests: XCTestCase {

    // MARK: - Renderer fixtures (shapes mirror real youtubei/v1 WEB responses)

    private func videoRenderer(
        _ id: String,
        title: String = "Some video",
        length: String? = "12:34",
        views: String = "1.2M views",
        badges: [[String: Any]] = [],
        overlays: [[String: Any]] = []
    ) -> [String: Any] {
        var r: [String: Any] = [
            "videoId": id,
            "title": ["runs": [["text": title]]],
            "ownerText": ["runs": [["text": "Channel"]]],
            "viewCountText": ["simpleText": views],
            "badges": badges,
            "thumbnailOverlays": overlays,
        ]
        if let length { r["lengthText"] = ["simpleText": length] }
        return ["videoRenderer": r]
    }

    private func lockup(_ id: String, contentType: String = "LOCKUP_CONTENT_TYPE_VIDEO", badge: [String: Any], meta: [String]) -> [String: Any] {
        [
            "lockupViewModel": [
                "contentId": id,
                "contentType": contentType,
                "contentImage": [
                    "thumbnailViewModel": [
                        "image": ["sources": [["url": "https://i.ytimg.com/vi/\(id)/hqdefault.jpg", "width": 480]]],
                        "overlays": [["thumbnailBottomOverlayViewModel": ["badges": [["thumbnailBadgeViewModel": badge]]]]],
                    ]
                ],
                "metadata": [
                    "lockupMetadataViewModel": [
                        "title": ["content": "Lockup \(id)"],
                        "metadata": [
                            "contentMetadataViewModel": [
                                "metadataRows": [
                                    ["metadataParts": [["text": ["content": "Lockup Channel"]]]],
                                    ["metadataParts": meta.map { ["text": ["content": $0]] }],
                                ]
                            ]
                        ],
                    ]
                ],
            ]
        ]
    }

    private func videoCard(_ id: String, metadata: String, badges: [[String: Any]] = []) -> [String: Any] {
        [
            "videoCardRenderer": [
                "videoId": id,
                "title": ["runs": [["text": "Card \(id)"]]],
                "bylineText": ["runs": [["text": "Card Channel"]]],
                "metadataText": ["simpleText": metadata],
                "badges": badges,
            ]
        ]
    }

    private func continuationItem(_ token: String) -> [String: Any] {
        [
            "continuationItemRenderer": [
                "trigger": "CONTINUATION_TRIGGER_ON_ITEM_SHOWN",
                "continuationEndpoint": ["continuationCommand": ["token": token, "request": "CONTINUATION_REQUEST_TYPE_BROWSE"]],
            ]
        ]
    }

    private func liveByID(_ items: [[String: Any]]) -> [String: Bool] {
        let videos = PublicYouTubeBrowseClient.extractVideos(from: ["contents": ["items": items]], fallbackChannel: nil, limit: 50)
        return Dictionary(uniqueKeysWithValues: videos.map { ($0.id, $0.isLive) })
    }

    // MARK: - Channel avatars

    /// A topic's list shows each video's channel avatar beside it. Featured Channels are built
    /// from those videos, and showed a placeholder for every channel while the avatar was dropped.
    func testAVideoCarriesTheChannelAvatarItsListShows() {
        let avatar = "https://yt3.ggpht.com/abc=s68-c-k-c0x00ffffff-no-rj"
        var withAvatar = videoRenderer("with_avatar")
        var renderer = withAvatar["videoRenderer"] as! [String: Any]
        // The list also holds what YouTube should not send: no entry, and an address that is none.
        renderer["channelThumbnailSupportedRenderers"] = [
            "channelThumbnailWithLinkRenderer": ["thumbnail": ["thumbnails": [
                NSNull(), ["url": "junk", "width": 900, "height": 900],
                ["url": "https:///missing-host.png", "width": 128, "height": 128],
                ["url": avatar, "width": 68, "height": 68],
            ] as [Any]]],
        ]
        withAvatar["videoRenderer"] = renderer
        // The same list names a video twice, and only the later copy carries the avatar: the
        // first copy keeps its place and takes it.
        var laterCopy = videoRenderer("with_avatar")
        laterCopy["videoRenderer"] = renderer.merging(["videoId": "listed_twice"]) { _, new in new }
        let videos = PublicYouTubeBrowseClient.extractVideos(
            from: ["contents": ["items": [withAvatar, videoRenderer("listed_twice"), videoRenderer("without_avatar"), laterCopy]]],
            fallbackChannel: nil, limit: 50
        )
        XCTAssertEqual(videos.map(\.id), ["with_avatar", "listed_twice", "without_avatar"])
        XCTAssertEqual(videos.map(\.channelAvatarURL), [avatar, avatar, nil])
        // The limit counts videos, not copies: a copy past it still gives the one listed its avatar.
        let limited = PublicYouTubeBrowseClient.extractVideos(
            from: ["contents": ["items": [videoRenderer("listed_twice"), videoRenderer("without_avatar"), videoRenderer("past_the_limit"), laterCopy]]],
            fallbackChannel: nil, limit: 2
        )
        XCTAssertEqual(limited.map(\.id), ["listed_twice", "without_avatar"])
        XCTAssertEqual(limited.map(\.channelAvatarURL), [avatar, nil])
        // A channel among search results keeps its avatar beside an entry that is none.
        let found = PublicYouTubeBrowseClient.extractChannels(
            from: ["contents": [["channelRenderer": [
                "channelId": "UCfound", "title": ["simpleText": "Found"],
                "thumbnail": ["thumbnails": [NSNull(), ["url": avatar, "width": 88, "height": 88]] as [Any]],
            ]]]],
            limit: 10
        )
        XCTAssertEqual(found.map(\.avatarURL), [avatar])

        // On a channel's page a video without an avatar of its own takes the page's, unless the
        // list names another channel for it, in a video renderer and in a lockup alike.
        let page = YouTubeChannel(id: "UC_page", title: "Page", avatarURL: "https://yt3.ggpht.com/page")
        func named(_ id: String, channel: String) -> [String: Any] {
            var item = videoRenderer(id)
            var renderer = item["videoRenderer"] as! [String: Any]
            renderer["ownerText"] = ["runs": [["text": channel, "navigationEndpoint": ["browseEndpoint": ["browseId": channel]]]]]
            item["videoRenderer"] = renderer
            return item
        }
        func lockupNamed(_ id: String, channel: String?) -> [String: Any] {
            var item = lockup(id, badge: ["text": "1:00"], meta: ["1K views"])
            var model = item["lockupViewModel"] as! [String: Any]
            var metadata = (model["metadata"] as! [String: Any])["lockupMetadataViewModel"] as! [String: Any]
            if let channel { metadata["image"] = ["decoratedAvatarViewModel": ["browseEndpoint": ["browseId": channel]]] }
            model["metadata"] = ["lockupMetadataViewModel": metadata]
            item["lockupViewModel"] = model
            return item
        }
        // A byline without a link: the avatar beside the video names its channel when it has
        // one, and the page's avatar is not given to a video under another channel's name.
        func unlinked(_ id: String, byline: String, avatarOf channel: String? = nil) -> [String: Any] {
            var item = videoRenderer(id)
            var renderer = item["videoRenderer"] as! [String: Any]
            renderer["ownerText"] = ["runs": [["text": byline]]]
            if let channel {
                renderer["channelThumbnailSupportedRenderers"] = ["channelThumbnailWithLinkRenderer": [
                    "thumbnail": ["thumbnails": [["url": "https://yt3.ggpht.com/\(channel)", "width": 68, "height": 68]]],
                    "navigationEndpoint": ["browseEndpoint": ["browseId": channel]],
                ]]
            }
            item["videoRenderer"] = renderer
            return item
        }
        // A link to the page's channel under another name, as an artist's video has on the
        // artist's "- Topic" channel: the link says whose it is, and it takes the page's avatar.
        var credited = videoRenderer("credited_to_the_artist")
        var creditedRenderer = credited["videoRenderer"] as! [String: Any]
        creditedRenderer["ownerText"] = ["runs": [["text": "The Artist", "navigationEndpoint": ["browseEndpoint": ["browseId": "UC_page"]]]]]
        credited["videoRenderer"] = creditedRenderer
        let onPage = PublicYouTubeBrowseClient.extractVideos(
            from: ["contents": ["items": [
                unlinked("own", byline: "Page"), named("foreign", channel: "UC_foreign"),
                lockupNamed("own_lockup", channel: nil), lockupNamed("foreign_lockup", channel: "UC_foreign"),
                unlinked("foreign_by_avatar", byline: "Foreign", avatarOf: "UC_foreign"), unlinked("foreign_by_name", byline: "Foreign"),
                credited,
            ]]],
            fallbackChannel: page, limit: 50
        )
        XCTAssertEqual(onPage.map(\.channelID), ["UC_page", "UC_foreign", "UC_page", "UC_foreign", "UC_foreign", "UC_page", "UC_page"])
        XCTAssertEqual(onPage.map(\.channelAvatarURL), [page.avatarURL, nil, page.avatarURL, nil, "https://yt3.ggpht.com/UC_foreign", nil, page.avatarURL])

        // A first copy that names no channel takes the later copy's channel with its avatar.
        let lateOwner = PublicYouTubeBrowseClient.extractVideos(
            from: ["contents": ["items": [videoRenderer("twice"), videoRenderer("once"), unlinked("twice", byline: "Channel", avatarOf: "UC_late")]]],
            fallbackChannel: nil, limit: 2
        )
        XCTAssertEqual(lateOwner.map(\.channelID), ["UC_late", ""])
        XCTAssertEqual(lateOwner.map(\.channelAvatarURL), ["https://yt3.ggpht.com/UC_late", nil])
    }

    /// A video listed under two topics is shown once, as the first copy. Where only the later
    /// copy carried the channel's avatar, Featured Channels dropped it with that copy.
    func testFeaturedChannelsTakeAnAvatarFromAnyTopicsCopyOfAVideo() {
        func video(_ id: String, channel: String, avatar: String?) -> YouTubeVideo {
            YouTubeVideo(id: id, title: id, channelID: channel, channelTitle: channel, channelAvatarURL: avatar)
        }
        let music = [video("synth", channel: "signal", avatar: nil), video("drums", channel: "beat", avatar: "https://a.test/beat")]
        let live = [video("synth", channel: "signal", avatar: "https://a.test/signal"), video("walk", channel: "paths", avatar: nil)]
        // What the page lists: each video once, the first copy.
        let listed = music + [live[1]]

        let channels = AppState.featuredChannels(of: listed, avatarsFrom: [music, live])

        XCTAssertEqual(channels.map(\.id), ["signal", "beat", "paths"], "The order of the videos listed stays")
        XCTAssertEqual(channels.map(\.avatarURL), ["https://a.test/signal", "https://a.test/beat", nil])
    }

    // MARK: - LIVE detection

    func testLiveDetectionAcrossRendererTypes() {
        let live = liveByID([
            videoRenderer("vr_badge", length: nil, views: "3.4K watching",
                          badges: [["metadataBadgeRenderer": ["style": "BADGE_STYLE_TYPE_LIVE_NOW", "label": "LIVE"]]]),
            videoRenderer("vr_overlay_only", length: nil, views: "Scheduled",
                          overlays: [["thumbnailOverlayTimeStatusRenderer": ["style": "LIVE", "text": ["simpleText": "LIVE"]]]]),
            videoRenderer("vr_watching_only", length: nil, views: "812 watching"),
            lockup("lvm_live", badge: ["text": "LIVE", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE"], meta: ["2.1K watching"]),
            videoCard("vcr_live", metadata: "Card Channel", badges: [["metadataBadgeRenderer": ["label": "LIVE"]]]),
            videoCard("vcr_watching", metadata: "5.6K watching"),

            // Controls: non-live videos whose text mentions live/streams must stay non-live.
            videoRenderer("vr_vod", title: "LIVE at Wembley 1986", views: "Streamed 2 days ago",
                          badges: [["metadataBadgeRenderer": ["style": "BADGE_STYLE_TYPE_SIMPLE", "label": "New"]]],
                          overlays: [["thumbnailOverlayTimeStatusRenderer": ["style": "DEFAULT", "text": ["simpleText": "12:34"]]]]),
            lockup("lvm_vod", badge: ["text": "1:02:05", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_DEFAULT"], meta: ["98K views", "Streamed 1 day ago"]),
            videoCard("vcr_vod", metadata: "44K views"),
        ])

        XCTAssertEqual(live, [
            "vr_badge": true,
            "vr_overlay_only": true,
            "vr_watching_only": true,
            "lvm_live": true,
            "vcr_live": true,
            "vcr_watching": true,
            "vr_vod": false,
            "lvm_vod": false,
            "vcr_vod": false,
        ])

        // A live video keeps no duration; a finished one keeps its own.
        let videos = PublicYouTubeBrowseClient.extractVideos(
            from: [
                lockup("lvm_live", badge: ["text": "LIVE", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE"], meta: ["2.1K watching"]),
                lockup("lvm_vod", badge: ["text": "1:02:05"], meta: ["98K views", "3 days ago"]),
            ],
            fallbackChannel: nil,
            limit: 10
        )
        XCTAssertEqual(videos.map(\.durationSeconds), [0, 3725])
        XCTAssertEqual(videos.first?.viewCountLabel, "2.1K watching")
    }

    func testIsLiveCodableIsBackwardCompatible() throws {
        let legacy = Data("""
        {"id":"abc","title":"Old","channelID":"UC1","channelTitle":"C","descriptionText":"",
         "durationSeconds":60,"publishedLabel":"","viewCountLabel":"","chapters":[]}
        """.utf8)
        let decoded = try JSONDecoder().decode(YouTubeVideo.self, from: legacy)
        XCTAssertFalse(decoded.isLive)
        XCTAssertEqual(decoded.durationSeconds, 60)

        let live = YouTubeVideo(id: "x", title: "Now", channelTitle: "C", thumbnailURL: "t", isLive: true)
        let roundTrip = try JSONDecoder().decode(YouTubeVideo.self, from: JSONEncoder().encode(live))
        XCTAssertEqual(roundTrip, live)
        XCTAssertTrue(roundTrip.isLive)
    }

    // MARK: - Continuation token extraction

    func testContinuationTokenPrefersFeedContinuationItem() {
        let response: [String: Any] = [
            "header": ["chipBarViewModel": ["chips": [["tapCommand": ["continuationCommand": ["token": "CHIP_SORT_TOKEN"]]]]]],
            "contents": ["richGridRenderer": ["contents": [videoRenderer("a"), continuationItem("FEED_PAGE_2")]]],
        ]
        XCTAssertEqual(PublicYouTubeBrowseClient.extractContinuationToken(from: response), "FEED_PAGE_2")

        let appendAction: [String: Any] = [
            "onResponseReceivedActions": [[
                "appendContinuationItemsAction": ["continuationItems": [videoRenderer("b"), continuationItem("FEED_PAGE_3")]]
            ]]
        ]
        XCTAssertEqual(PublicYouTubeBrowseClient.extractContinuationToken(from: appendAction), "FEED_PAGE_3")

        let bareCommand: [String: Any] = ["x": [["continuationCommand": ["token": "BARE"]]]]
        XCTAssertEqual(PublicYouTubeBrowseClient.extractContinuationToken(from: bareCommand), "BARE")

        XCTAssertNil(PublicYouTubeBrowseClient.extractContinuationToken(from: ["contents": ["items": [videoRenderer("c")]]]))
        XCTAssertNil(PublicYouTubeBrowseClient.extractContinuationToken(from: [continuationItem("")]))
    }

    // MARK: - Channel page identity

    /// Reply shapes are those of youtubei/v1/browse: a channel that does not exist answers 200
    /// with a title-less header, and an auto-generated channel names itself only in its metadata.
    func testChannelPageKeepsTheKnownNameWhereTheReplyHasNone() {
        let card = YouTubeChannel(id: "UCchan", title: "Card Name", handle: "@card", subscriberLabel: "5 subscribers")
        func page(_ json: [String: Any], known: YouTubeChannel? = card) -> PublicChannelPage {
            PublicYouTubeBrowseClient.parseChannelPage(channelID: "UCchan", json: json, knownChannel: known)
        }

        let missing: [String: Any] = [
            "alerts": [["alertRenderer": ["type": "ERROR", "text": ["simpleText": "This channel does not exist."]]]],
            "header": ["c4TabbedHeaderRenderer": ["channelId": "UCchan"]],
        ]
        XCTAssertEqual(page(missing).channel.title, "Card Name")
        XCTAssertEqual(page(missing).channel.handle, "@card")
        XCTAssertEqual(page(missing).channel.subscriberLabel, "5 subscribers")
        XCTAssertTrue(page(missing).videos.isEmpty)

        // No header at all, with uploads: they are still read.
        let headerless = page(["contents": ["items": [lockup("up_0", badge: ["text": "4:05"], meta: ["9 views"])]]])
        XCTAssertEqual(headerless.channel.title, "Card Name")
        XCTAssertEqual(headerless.videos.map(\.id), ["up_0"])

        let generated: [String: Any] = [
            "header": ["carouselHeaderRenderer": ["contents": []]],
            "metadata": ["channelMetadataRenderer": ["title": "Metadata Name", "externalId": "UCchan"]],
        ]
        XCTAssertEqual(page(generated).channel.title, "Metadata Name", "The reply's own name wins over the card's")

        let titled: [String: Any] = [
            "header": ["pageHeaderRenderer": ["content": ["pageHeaderViewModel": [
                "title": ["dynamicTextViewModel": ["text": ["content": "Header Name"]]],
                "metadata": ["contentMetadataViewModel": ["metadataRows": [
                    ["metadataParts": [["text": ["content": "@header"]], ["text": ["content": "9M subscribers"]]]]
                ]]],
            ]]]],
            "metadata": ["channelMetadataRenderer": ["title": "Metadata Name"]],
        ]
        XCTAssertEqual(page(titled).channel.title, "Header Name")
        XCTAssertEqual(page(titled).channel.handle, "@header")
        XCTAssertEqual(page(titled).channel.subscriberLabel, "9M subscribers")

        // Nothing known and nothing in the reply: the page still has a title.
        XCTAssertEqual(page(missing, known: nil).channel.title, "Channel")
        XCTAssertEqual(page(missing, known: YouTubeChannel(id: "UCchan", title: "")).channel.title, "Channel")
    }

    /// A header offers the avatar at 160 px at most; the page's metadata has it at 900, and is the
    /// only place an auto-generated channel has one.
    func testChannelPageTakesItsLargestAvatar() {
        let known = YouTubeChannel(id: "UCchan", title: "Card Name", avatarURL: "https://yt3.ggpht.com/card=s88-c-k-c0x00ffffff-no-rj")
        func avatar(_ json: [String: Any]) -> String? {
            PublicYouTubeBrowseClient.parseChannelPage(channelID: "UCchan", json: json, knownChannel: known).channel.avatarURL
        }
        func sources(_ sizes: [Int]) -> [[String: Any]] {
            sizes.map { ["url": "https://yt3.googleusercontent.com/head=s\($0)-c-k-c0x00ffffff-no-rj", "width": $0, "height": $0] }
        }
        let header: [String: Any] = ["pageHeaderRenderer": ["content": ["pageHeaderViewModel": [
            "title": ["dynamicTextViewModel": ["text": ["content": "Header Name"]]],
            "image": ["decoratedAvatarViewModel": ["avatar": ["avatarViewModel": ["image": ["sources": sources([72, 160, 120])]]]]],
        ]]]]
        let metadata: [String: Any] = ["channelMetadataRenderer": [
            "title": "Metadata Name",
            "avatar": ["thumbnails": [["url": "https://yt3.googleusercontent.com/meta=s900-c-k-c0x00ffffff-no-rj", "width": 900, "height": 900]]],
        ]]

        XCTAssertEqual(avatar(["header": header, "metadata": metadata]), "https://yt3.googleusercontent.com/meta=s900-c-k-c0x00ffffff-no-rj")
        XCTAssertEqual(avatar(["header": header]), "https://yt3.googleusercontent.com/head=s160-c-k-c0x00ffffff-no-rj",
                       "Without metadata, the header's largest")
        XCTAssertEqual(avatar(["header": ["carouselHeaderRenderer": ["contents": []]], "metadata": metadata]),
                       "https://yt3.googleusercontent.com/meta=s900-c-k-c0x00ffffff-no-rj",
                       "An auto-generated channel's header has no avatar")
        XCTAssertEqual(avatar(["header": ["c4TabbedHeaderRenderer": ["channelId": "UCchan"]]]), known.avatarURL,
                       "A reply with no avatar keeps the one the page was opened with")
    }

    /// The size is part of an avatar's address, and YouTube serves the size asked for.
    func testAvatarAddressAsksForTheSizeItIsDrawnAt() {
        func sized(_ address: String, _ pixels: Int = 400) -> String? {
            YouTubeChannel(id: "UCchan", title: "Name", avatarURL: address).avatarURL(pixels: pixels)
        }
        XCTAssertEqual(sized("https://yt3.googleusercontent.com/AbC_d-9=s160-c-k-c0x00ffffff-no-rj"),
                       "https://yt3.googleusercontent.com/AbC_d-9=s400-c-k-c0x00ffffff-no-rj")
        XCTAssertEqual(sized("https://yt3.ggpht.com/ytc/AbC=s88-c-k-c0x00ffffff-no-rj", 280),
                       "https://yt3.ggpht.com/ytc/AbC=s280-c-k-c0x00ffffff-no-rj", "The Data API's host")
        XCTAssertEqual(sized("https://yt3.googleusercontent.com/meta=s900-c-k-c0x00ffffff-no-rj"),
                       "https://yt3.googleusercontent.com/meta=s400-c-k-c0x00ffffff-no-rj", "No more than is drawn")
        XCTAssertEqual(sized("https://yt3.googleusercontent.com/a/default-user=s100-c-k-c0x00ffffff-no-rj"),
                       "https://yt3.googleusercontent.com/a/default-user=s400-c-k-c0x00ffffff-no-rj")
        XCTAssertEqual(sized("https://yt3.googleusercontent.com/AbC=s200-c-k-c0x00ffffff-no-rj?days_since_epoch=20797"),
                       "https://yt3.googleusercontent.com/AbC=s400-c-k-c0x00ffffff-no-rj?days_since_epoch=20797")
        XCTAssertEqual(sized("https://yt3.googleusercontent.com/AbC=s88"), "https://yt3.googleusercontent.com/AbC=s400")

        // Addresses that do not name a square size are left alone.
        for other in [
            "https://yt3.googleusercontent.com/banner=w1060-fcrop64=1,00005a57ffffa5a8-k-c0xffffffff-no-nd-rj",
            "https://yt3.googleusercontent.com/ytc/no-size-at-all",
            "https://yt3.googleusercontent.com/odd=s88/and-more",
            "http://127.0.0.1:44199/art/vid_alpine_4k.png",
            "https://example.com/avatar=s88-c-k",
            "not an address",
        ] {
            XCTAssertEqual(sized(other), other)
        }
        XCTAssertNil(YouTubeChannel(id: "UCchan", title: "Name").avatarURL(pixels: 400))
    }

    // MARK: - Paging through the client

    override func tearDown() {
        StubYouTubeProtocol.reset()
        super.tearDown()
    }

    // MARK: - Search suggestions

    /// "c++" was sent with its plus signs bare, which the service read as spaces and answered
    /// for "c".
    func testASuggestionRequestKeepsThePlusSignsOfTheQuery() throws {
        let url = try XCTUnwrap(PublicYouTubeBrowseClient.suggestionURL(service: PublicYouTubeBrowseClient.suggestionServiceURL, query: "c++ tips"))
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        XCTAssertTrue(query.hasSuffix("&q=c%2B%2B%20tips"), query)
    }

    /// The suggestions of the query before stayed, to be chosen, until the new query's came.
    @MainActor
    func testSuggestionsForTheQueryBeforeGoWhenTheQueryChanges() {
        StubYouTubeProtocol.reset()
        let catalog = SearchCatalog()
        catalog.query = "a"
        catalog.suggest(using: stubbedClient())
        catalog.suggestions = ["apple", "atlas"]

        catalog.query = "a "
        catalog.suggest(using: stubbedClient())
        XCTAssertEqual(catalog.suggestions, ["apple", "atlas"], "The same query, but for a space, keeps them")
        catalog.query = "ab"
        catalog.suggest(using: stubbedClient())
        XCTAssertEqual(catalog.suggestions, [])
        // Nothing is left asking once the test is over.
        catalog.query = ""
        catalog.suggest(using: stubbedClient())
    }

    /// Paging is automatic, so a next page asked for under one query could arrive after the
    /// viewer searched again, and join the new query's results with its own continuation.
    @MainActor
    func testANextPageOfAnEarlierQueryIsDroppedAfterANewSearch() async throws {
        StubYouTubeProtocol.respond { [self] _, body in
            if let token = body["continuation"] as? String {
                return ["contents": [videoRenderer(token)], "_delay": token == "A2" ? 1.5 : 0]
            }
            let q = body["query"] as? String ?? ""
            return ["contents": [videoRenderer(q.uppercased() + "1"), continuationItem(q.uppercased() + "2")]]
        }
        let client = stubbedClient()
        let catalog = SearchCatalog()
        func searchAndWait(_ q: String) async throws {
            catalog.query = q
            catalog.search(using: client)
            for _ in 0..<50 where catalog.results.items.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        }
        try await searchAndWait("a")
        XCTAssertEqual(catalog.continuationToken, "A2")

        let pageOfA = Task { await catalog.loadMore(using: client) }
        try await Task.sleep(for: .milliseconds(200))
        try await searchAndWait("b")
        XCTAssertEqual(catalog.results.items.map(\.id), ["B1"], "The new query's results came before the earlier page")
        await pageOfA.value

        XCTAssertEqual(catalog.results.items.map(\.id), ["B1"], "The earlier query's page stays out")
        XCTAssertEqual(catalog.continuationToken, "B2", "The new query keeps its own continuation")
        await catalog.loadMore(using: client)
        XCTAssertEqual(catalog.results.items.map(\.id), ["B1", "B2"], "The new query still pages")
    }

    private func stubbedClient() -> PublicYouTubeBrowseClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubYouTubeProtocol.self]
        return PublicYouTubeBrowseClient(baseURL: URL(string: "https://stub.invalid")!, session: URLSession(configuration: config))
    }

    func testCategorySearchAndChannelPagesPaginateThroughFetchContinuation() async throws {
        // 35 first-page videos: more than the 24 `fetchCategoryVideos` returns, so the page must not be cut.
        let firstPage = (0..<35).map { videoRenderer("p1_\($0)") } + [continuationItem("BROWSE_P2")]
        StubYouTubeProtocol.respond { path, body in
            switch (path, body["browseId"] as? String, body["continuation"] as? String, body["query"] as? String) {
            case ("/youtubei/v1/browse", YouTubeBrowseCategory.news.browseID?, nil, nil):
                return ["contents": ["richGridRenderer": ["contents": firstPage]]]
            case ("/youtubei/v1/browse", nil, "BROWSE_P2", nil):
                return ["onResponseReceivedActions": [["appendContinuationItemsAction": ["continuationItems": [
                    self.videoRenderer("p2_0"),
                    self.lockup("p2_live", badge: ["text": "LIVE", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE"], meta: ["900 watching"]),
                    self.continuationItem("BROWSE_P3"),
                ]]]]]
            case ("/youtubei/v1/browse", nil, "BROWSE_P3", nil):
                return ["onResponseReceivedActions": [["appendContinuationItemsAction": ["continuationItems": [self.videoRenderer("p3_0")]]]]]
            case ("/youtubei/v1/search", nil, nil, "cats"?):
                return ["contents": ["sectionListRenderer": ["contents": [
                    ["itemSectionRenderer": ["contents": [self.videoRenderer("s1_0")]]],
                    self.continuationItem("SEARCH_P2"),
                ]]]]
            case ("/youtubei/v1/search", nil, "SEARCH_P2", nil):
                return ["onResponseReceivedCommands": [["appendContinuationItemsAction": ["continuationItems": [
                    ["itemSectionRenderer": ["contents": [
                        ["channelRenderer": ["channelId": "UCcats", "title": ["simpleText": "Cat Channel"]]],
                        self.videoRenderer("s2_0"),
                    ]]],
                ]]]]]
            case ("/youtubei/v1/browse", "UCchan", nil, nil):
                return ["contents": ["items": [self.videoRenderer("c1_0"), self.continuationItem("CHANNEL_P2")]]]
            default:
                return nil
            }
        }
        let client = stubbedClient()

        // Category: legacy API unchanged, page API carries every video plus the token.
        let legacy = try await client.fetchCategoryVideos(.news)
        XCTAssertEqual(legacy.count, 24)
        let page1 = try await client.fetchCategoryPage(.news)
        XCTAssertEqual(page1.videos.count, 35)
        XCTAssertEqual(page1.videos.last?.id, "p1_34")
        XCTAssertEqual(page1.continuationToken, "BROWSE_P2")
        XCTAssertEqual(StubYouTubeProtocol.requestCount, 1, "Second category call must come from the cache")

        let page2 = try await client.fetchContinuation(endpoint: "browse", token: "BROWSE_P2")
        XCTAssertEqual(page2.videos.map(\.id), ["p2_0", "p2_live"])
        XCTAssertEqual(page2.videos.map(\.isLive), [false, true])
        XCTAssertEqual(page2.continuationToken, "BROWSE_P3")

        let page3 = try await client.fetchContinuation(endpoint: "browse", token: "BROWSE_P3")
        XCTAssertEqual(page3.videos.map(\.id), ["p3_0"])
        XCTAssertNil(page3.continuationToken, "Last page has no token")

        // Search: first page token, continuation returns channels and videos.
        let search = try await client.search(query: "  cats ")
        XCTAssertEqual(search.videos.map(\.id), ["s1_0"])
        XCTAssertEqual(search.continuationToken, "SEARCH_P2")
        let search2 = try await client.fetchContinuation(endpoint: "search", token: "SEARCH_P2")
        XCTAssertEqual(search2.videos.map(\.id), ["s2_0"])
        XCTAssertEqual(search2.channels.map(\.id), ["UCcats"])
        XCTAssertNil(search2.continuationToken)

        // Channel uploads.
        let channel = try await client.fetchChannelPage(channelID: "UCchan")
        XCTAssertEqual(channel.videos.map(\.id), ["c1_0"])
        XCTAssertEqual(channel.continuationToken, "CHANNEL_P2")

        // Continuation requests carry only the token plus the WEB client context.
        let continuationBody = try XCTUnwrap(StubYouTubeProtocol.bodies.first { $0["continuation"] as? String == "BROWSE_P2" })
        XCTAssertNil(continuationBody["browseId"])
        XCTAssertEqual(((continuationBody["context"] as? [String: Any])?["client"] as? [String: Any])?["clientName"] as? String, "WEB")
    }

    func testFetchContinuationRejectsUnknownEndpointAndEmptyTokenWithoutNetwork() async {
        let client = stubbedClient()
        for (endpoint, token) in [("next", "T"), ("player", "T"), ("browse", "")] {
            do {
                _ = try await client.fetchContinuation(endpoint: endpoint, token: token)
                XCTFail("Expected invalidURL for \(endpoint)/\(token)")
            } catch {
                XCTAssertEqual(error as? PublicBrowseError, .invalidURL)
            }
        }
        XCTAssertEqual(StubYouTubeProtocol.requestCount, 0)
    }
}

/// Serves canned youtubei JSON keyed on request path and decoded body; unknown requests get HTTP 404.
final class StubYouTubeProtocol: URLProtocol {
    typealias Responder = (_ path: String, _ body: [String: Any]) -> [String: Any]?

    private static let lock = NSLock()
    nonisolated(unsafe) private static var responder: Responder?
    nonisolated(unsafe) private static var recordedBodies: [[String: Any]] = []

    static func respond(_ responder: @escaping Responder) {
        lock.withLock { self.responder = responder }
    }

    static func reset() {
        lock.withLock {
            responder = nil
            recordedBodies = []
        }
    }

    static var bodies: [[String: Any]] { lock.withLock { recordedBodies } }
    static var requestCount: Int { bodies.count }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = (try? JSONSerialization.jsonObject(with: Self.readBody(request))) as? [String: Any] ?? [:]
        let responder = Self.lock.withLock { () -> Responder? in
            Self.recordedBodies.append(body)
            return Self.responder
        }
        var json = responder?(request.url?.path ?? "", body)
        // A reply with "_delay" (seconds) comes that much later, without holding up other requests.
        let delay = json?.removeValue(forKey: "_delay") as? Double ?? 0
        let finish = { [self] in
            let response = HTTPURLResponse(url: request.url!, statusCode: json == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: json ?? [:])) ?? Data())
            client?.urlProtocolDidFinishLoading(self)
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: finish)
        } else {
            finish()
        }
    }

    override func stopLoading() {}

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

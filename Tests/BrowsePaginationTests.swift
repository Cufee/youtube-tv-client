import Foundation
import XCTest
import YouTubeTVKit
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

    private func cards(_ items: [[String: Any]]) async throws -> [YouTubeVideo] {
        StubYouTubeProtocol.respond { _, _ in ["contents": ["items": items]] }
        return try await stubbedClient().fetchCategoryPage(.news).videos
    }

    // MARK: - Channel avatars

    /// A topic's list shows each video's channel avatar beside it. Featured Channels are built
    /// from those videos, and showed a placeholder for every channel while the avatar was dropped.
    func testAVideoCarriesTheChannelAvatarItsListShows() async throws {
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
        let videos = try await cards([withAvatar, videoRenderer("listed_twice"), videoRenderer("without_avatar"), laterCopy])
        XCTAssertEqual(videos.map(\.id), ["with_avatar", "listed_twice", "without_avatar"])
        XCTAssertEqual(videos.map(\.channelAvatarURL), [avatar, avatar, nil])
        // The limit counts videos, not copies: a copy past it still gives the one listed its avatar.
        let items = [videoRenderer("listed_twice"), videoRenderer("without_avatar"), videoRenderer("past_the_limit"), laterCopy]
        StubYouTubeProtocol.respond { _, _ in ["contents": ["items": items]] }
        let limited = try await stubbedClient().fetchCategoryVideos(.news, limit: 2)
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
    }

    func testPartialCardsKeepSectionVideosAndReconcileOwners() async throws {
        let client = FixtureYouTubeTVClient(baseURL: URL(string: "https://stub.invalid")!)
        let owner = YouTubeChannel(id: "UC1234567890123456789012", title: "Page", avatarURL: "https://yt3.ggpht.com/page")
        let other = "UC1234567890123456789013"
        func item(_ id: String, _ name: String, link: String? = nil, avatar: String? = nil) -> [String: Any] {
            var byline: [String: Any] = ["text": name]
            if let link { byline["navigationEndpoint"] = ["browseEndpoint": ["browseId": link]] }
            var video: [String: Any] = ["videoId": id, "title": ["simpleText": id], "ownerText": ["runs": [byline]]]
            if let avatar {
                video["channelThumbnailSupportedRenderers"] = ["channelThumbnailWithLinkRenderer": [
                    "thumbnail": ["thumbnails": [["url": avatar, "width": 68, "height": 68]]],
                ]]
            }
            return ["videoRenderer": video]
        }
        let contents: [[String: Any]] = [
            item("twice", "Foreign"), item("unlinked", "Foreign"), item("own", "Page"),
            item("credited", "Artist", link: owner.id), item("twice", "Foreign", link: other, avatar: "https://yt3.ggpht.com/other"),
            ["playlistVideoRenderer": ["videoId": "hidden", "title": ["simpleText": "Hidden"], "isPlayable": false]],
        ]
        let cards = try await client.parseCards(json: JSONSerialization.data(withJSONObject: ["contents": contents]))
        let page = YouTubeTVPage(sections: [YouTubeTVSection(title: nil, items: [
            .video(YouTubeTVVideo(id: "twice", title: "Copy", durationSeconds: 62)),
            .video(YouTubeTVVideo(id: "missing", title: "Available only in the listing")),
            .video(YouTubeTVVideo(id: "hidden", title: "Hidden")),
        ])])
        let related = YouTubeTVMapping.videos(cards, page: page)
        XCTAssertEqual(related.map(\.id), ["twice", "missing", "unlinked", "own", "credited"])
        XCTAssertEqual(related.first?.channelID, other)
        XCTAssertEqual(related.first?.durationSeconds, 62)
        XCTAssertEqual(related.first?.channelAvatarURL, "https://yt3.ggpht.com/other")
        XCTAssertNil(try XCTUnwrap(related.first { $0.id == "missing" }).channel)
        let uploads = YouTubeTVMapping.videos(cards, page: page, owner: owner)
        XCTAssertEqual(uploads.map(\.id), related.map(\.id))
        XCTAssertEqual(uploads.map(\.channelID), [other, owner.id, owner.id, owner.id, owner.id])
        XCTAssertEqual(uploads.map(\.channelAvatarURL), ["https://yt3.ggpht.com/other", owner.avatarURL, nil, owner.avatarURL, owner.avatarURL])
        XCTAssertEqual(uploads.first { $0.id == "missing" }?.channelTitle, owner.title)

        let later = item("later", "Artist", link: owner.id, avatar: owner.avatarURL)
        let listing = try await client.parseCards(json: JSONSerialization.data(withJSONObject: ["contents": contents + [later]]))
        let fallback = YouTubeTVMapping.channelPage(YouTubeChannel(id: owner.id, title: ""), header: nil,
                                                    uploads: YouTubeTVUploadsPage(channelID: owner.id, cards: listing))
        XCTAssertEqual(fallback.channel.title, "Artist")
        XCTAssertEqual(fallback.channel.avatarURL, owner.avatarURL)
    }

    func testContinuationUsesTheOwnerFromALaterSectionWithoutReordering() {
        let page = YouTubeTVPage(sections: [
            YouTubeTVSection(title: nil, items: [
                .video(YouTubeTVVideo(id: "first", title: "Original", durationSeconds: 90)),
                .video(YouTubeTVVideo(id: "second", title: " ")),
                .video(YouTubeTVVideo(id: "third", title: "Third")),
            ]),
            YouTubeTVSection(title: nil, items: [
                .video(YouTubeTVVideo(id: "second", title: "Second")),
                .video(YouTubeTVVideo(id: "first", title: "Duplicate", channelID: "UCguest", channelTitle: "Guest", isLive: true)),
                .video(YouTubeTVVideo(id: "third", title: "Copy", channelTitle: "Creator", isShort: true)),
            ]),
        ])
        let owner = YouTubeChannel(id: "UChost", title: "Host", avatarURL: "https://yt3.ggpht.com/host")
        let uploads = YouTubeTVMapping.videos([], page: page, owner: owner)
        XCTAssertEqual(uploads.map(\.title), ["Original", "Second", "Third"])
        XCTAssertEqual(uploads.first?.durationSeconds, 90)
        XCTAssertEqual(uploads.map(\.channelID), ["UCguest", owner.id, owner.id])
        XCTAssertEqual(uploads.map(\.channelTitle), ["Guest", "Host", "Creator"])
        XCTAssertEqual(uploads.map(\.channelAvatarURL), [nil, owner.avatarURL, nil])
        XCTAssertEqual(uploads.map(\.isLive), [true, false, false])
        XCTAssertEqual(uploads.map(\.isShort), [false, false, true])
        let related = YouTubeTVMapping.videos([], page: page)
        XCTAssertEqual(related.first?.channelID, "UCguest")
        XCTAssertEqual(related.last?.channelTitle, "Creator")
    }

    func testRecommendedUsesMovieSignalsAcrossMixedShelves() {
        let page = YouTubeTVPage(sections: [
            YouTubeTVSection(title: "For you", items: [
                .video(YouTubeTVVideo(id: "film", title: "First listing")),
                .video(YouTubeTVVideo(id: "live", title: "Live", isLive: true, contentKind: .init(kind: "stream"))),
            ]),
            YouTubeTVSection(title: "Movies", items: [
                .video(YouTubeTVVideo(id: "review", title: "Movie review", contentKind: .init(kind: "video"))),
                .video(YouTubeTVVideo(id: "film", title: "Another listing", contentKind: .init(kind: "movie"))),
                .video(YouTubeTVVideo(id: "clip", title: "Clip", isShort: true, contentKind: .init(kind: "short"))),
            ]),
        ])
        let feed = RecommendationFeed(page: page)
        XCTAssertEqual(feed.videos(hidingMovies: true) { _ in true }.map(\.id), ["live", "review", "clip"])
        XCTAssertEqual(feed.videos(hidingMovies: true) { !$0.isLive && !$0.isShort }.map(\.id), ["review"])
        XCTAssertEqual(feed.videos(hidingMovies: false) { _ in true }.map(\.title), ["First listing", "Live", "Movie review", "Clip"])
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

    func testLiveDetectionAcrossRendererTypes() async throws {
        let items = try await cards([
            videoRenderer("vr_badge", length: nil, views: "3.4K watching",
                          badges: [["metadataBadgeRenderer": ["style": "BADGE_STYLE_TYPE_LIVE_NOW", "label": "LIVE"]]]),
            videoRenderer("vr_overlay_only", length: nil, views: "Scheduled",
                          overlays: [["thumbnailOverlayTimeStatusRenderer": ["style": "LIVE", "text": ["simpleText": "LIVE"]]]]),
            ["tileRenderer": ["contentId": "vr_watching_only", "metadata": ["tileMetadataRenderer": ["title": ["simpleText": "First tile"]]]]],
            videoRenderer("vr_watching_only", length: nil, views: "812 watching"),
            lockup("lvm_live_01", badge: ["text": "LIVE", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE"], meta: ["2.1K watching"]),
            videoCard("vcr_live", metadata: "Card Channel", badges: [["metadataBadgeRenderer": ["label": "LIVE"]]]),
            videoCard("vcr_watching", metadata: "5.6K watching"),

            // Controls: non-live videos whose text mentions live/streams must stay non-live.
            videoRenderer("vr_vod", title: "LIVE at Wembley 1986", views: "Streamed 2 days ago",
                          badges: [["metadataBadgeRenderer": ["style": "BADGE_STYLE_TYPE_SIMPLE", "label": "New"]]],
                          overlays: [["thumbnailOverlayTimeStatusRenderer": ["style": "DEFAULT", "text": ["simpleText": "12:34"]]]]),
            lockup("lvm_vod_001", badge: ["text": "1:02:05", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_DEFAULT"], meta: ["98K views", "Streamed 1 day ago"]),
            videoCard("vcr_vod", metadata: "44K views"),
        ])

        let live = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.isLive) })
        XCTAssertEqual(live, [
            "vr_badge": true,
            "vr_overlay_only": true,
            "vr_watching_only": true,
            "lvm_live_01": true,
            "vcr_live": true,
            "vcr_watching": true,
            "vr_vod": false,
            "lvm_vod_001": false,
            "vcr_vod": false,
        ])

        // A live video keeps no duration; a finished one keeps its own.
        let videos = items.filter { $0.id.hasPrefix("lvm_") }
        XCTAssertEqual(videos.map(\.durationSeconds), [0, 3725])
        XCTAssertEqual(videos.first?.viewCountLabel, "2.1K watching")
        let duplicate = try XCTUnwrap(items.first { $0.id == "vr_watching_only" })
        XCTAssertEqual(duplicate.title, "First tile")
        XCTAssertEqual(duplicate.channelTitle, "Channel")
        XCTAssertEqual(duplicate.contentKindSource, "watching_label")
    }

    func testUnknownTileSurvivesWithoutPromotingAdsOrPlaylists() async throws {
        let items = try await cards([
            ["adSlotRenderer": ["content": videoRenderer("advert")]],
            ["tileRenderer": ["contentId": "fixture_008", "metadata": ["tileMetadataRenderer": ["title": ["simpleText": "No signal"]]]]],
            ["tileRenderer": ["contentId": "UCabcdefghi", "metadata": ["tileMetadataRenderer": ["title": ["simpleText": "Video"]]]]],
            ["tileRenderer": ["contentId": "UC1234567890123456789012", "metadata": ["tileMetadataRenderer": ["title": ["simpleText": "Channel"]]]]],
            lockup("playlist_01", contentType: "LOCKUP_CONTENT_TYPE_PLAYLIST", badge: [:], meta: []),
            ["playlistVideoRenderer": ["videoId": "fixture_009", "title": ["simpleText": "In a list"], "lengthSeconds": "497"]],
        ])
        XCTAssertEqual(items.map(\.id), ["fixture_008", "UCabcdefghi", "fixture_009"])
        XCTAssertEqual(items.first?.contentKind, "unknown")
        XCTAssertNil(items.first?.contentKindSource)
        XCTAssertEqual(items.last?.durationSeconds, 497)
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

    @MainActor private func stubbedApp() -> AppState {
        let client = FixtureYouTubeTVClient(baseURL: URL(string: "https://stub.invalid")!, session: stubbedSession())
        return AppState(defaults: UserDefaults(suiteName: "BrowseTests.\(UUID())")!, publicBrowseClient: stubbedClient(), youTubeTV: client)
    }

    @MainActor func testChannelHeaderAndUploadsFailIndependently() async throws {
        let app = stubbedApp()
        let known = YouTubeChannel(id: "UC1234567890123456789012", title: "Chánnel", handle: "@card",
                                   subscriberLabel: "5 subscribers", avatarURL: "https://yt3.ggpht.com/known=s88")
        StubYouTubeProtocol.respond { [self] _, body in
            if body["continuation"] as? String == "CHANNEL_P2" {
                return ["contents": [videoRenderer("c2_0")]]
            }
            guard body["params"] != nil else { return nil }
            return ["contents": [videoRenderer("c1_0"), videoRenderer("c1_0"), continuationItem("CHANNEL_P2")]]
        }
        let first = try await app.channelPage(for: known)
        XCTAssertEqual(first.channel, known)
        XCTAssertEqual(first.videos?.map(\.id), ["c1_0"])
        XCTAssertEqual(first.videos?.first?.channelAvatarURL, known.avatarURL)
        let more = try await app.moreUploads(XCTUnwrap(first.continuation), for: known)
        XCTAssertEqual(more.videos.map(\.id), ["c2_0"])
        XCTAssertEqual(more.videos.first?.channelID, known.id)
        XCTAssertNil(more.continuation)

        let thumbnails: [[String: Any]] = [160, 900, 72].map { ["url": "https://yt3.ggpht.com/channel=s\($0)", "width": $0, "height": $0] }
        StubYouTubeProtocol.respond { _, body in
            guard body["params"] == nil else { return nil }
            return ["metadata": ["channelMetadataRenderer": ["title": "Metadata Name", "externalId": known.id,
                                                              "avatar": ["thumbnails": thumbnails]]]]
        }
        let header = try await app.channelPage(for: known)
        XCTAssertEqual(header.channel.title, "Metadata Name")
        XCTAssertEqual(header.channel.handle, known.handle)
        XCTAssertEqual(header.channel.avatarURL, "https://yt3.ggpht.com/channel=s900")
        XCTAssertNil(header.videos, "A failed listing needs Retry, not an empty shelf")
        StubYouTubeProtocol.respond { _, _ in [:] }
        let missing = try await app.channelPage(for: known)
        XCTAssertEqual(missing.channel, known)
        XCTAssertEqual(missing.videos, [])
    }

    @MainActor func testVideosKnownOnlyByTheirIDGetTheirNames() async throws {
        StubYouTubeProtocol.respond { path, body in
            guard path.hasSuffix("/player"), let id = body["videoId"] as? String else { return nil }
            return ["playabilityStatus": ["status": "OK"],
                    "videoDetails": ["videoId": id, "title": "Title of \(id)", "channelId": "UCowner", "author": "Owner"]]
        }
        let state = stubbedApp()
        let playing = YouTubeVideo(id: "playing", title: "Playing", channelTitle: "Owner")
        state.activeVideo = playing
        state.activeQueue = [playing]
        state.handleLoungeCommand(.addVideo(videoID: "cast"))
        XCTAssertEqual(state.activeQueue.map(\.title), ["Playing", ""])

        let id = "saved"
        await state.progressEngine.clearAccountProgress(accountID: "guest")
        let unnamed = YouTubeVideo(id: id, title: "", channelTitle: "")
        await state.progressEngine.beginSession(accountID: "guest", video: unnamed, startPosition: 60, duration: 600)
        await state.progressEngine.recordPause(position: 60, duration: 600)
        await state.refreshContinueWatchingOnly()
        XCTAssertFalse(state.continueWatching.contains { $0.videoID == id }, "Not shown before it has a title")
        for _ in 0..<200 where state.activeQueue.last?.title == "" || !state.continueWatching.contains(where: { $0.videoID == id }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(state.activeQueue.last?.title, "Title of cast")
        XCTAssertEqual(state.activeQueue.last?.channelTitle, "Owner")
        let saved = try XCTUnwrap(state.continueWatching.first { $0.videoID == id })
        XCTAssertEqual(saved.title, "Title of \(id)")
        XCTAssertEqual(saved.channelID, "UCowner")
        XCTAssertEqual(saved.positionSeconds, 60)
        await state.progressEngine.clearAccountProgress(accountID: "guest")

        // Playback cannot start here, so its answer names nothing.
        state.setSponsorBlockEnabled(false)
        defer { state.exitPlayback() }
        await state.play(WatchLink(videoID: "l1nkedVideo"))
        XCTAssertEqual(state.activeVideo?.title, "Title of l1nkedVideo")
    }

    func testAnIDSavedAsATitleIsForgotten() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        for (id, title) in [("6UrZJK4yIgk", "6UrZJK4yIgk"), ("named", "YouTube Rewind")] {
            await LocalDeviceProgressStore(fileURL: file).save(WatchProgressRecord(
                accountID: "guest", videoID: id, title: title, channelTitle: "YouTube", positionSeconds: 60, durationSeconds: 600,
                isCompleted: false, origin: .localDeviceOnly
            ))
        }
        let store = LocalDeviceProgressStore(fileURL: file)
        let cast = await store.progress(accountID: "guest", videoID: "6UrZJK4yIgk")
        XCTAssertEqual([cast?.title, cast?.channelTitle], ["", ""])
        let named = await store.progress(accountID: "guest", videoID: "named")
        XCTAssertEqual([named?.title, named?.channelTitle], ["YouTube Rewind", "YouTube"])
    }

    @MainActor func testPartialVideoAndRelatedResponsesKeepKnownFields() async throws {
        let app = stubbedApp()
        let card = YouTubeVideo(id: "fixture_001", title: "Known", channelID: "UCknown", channelTitle: "Saved",
                                channelAvatarURL: "https://yt3.ggpht.com/old", thumbnailURL: "https://i.ytimg.com/known.jpg",
                                durationSeconds: 425, publishedLabel: "yesterday", viewCountLabel: "8K views")
        StubYouTubeProtocol.respond { [self] path, _ in
            if path.hasSuffix("/player") { return ["playabilityStatus": ["status": "LOGIN_REQUIRED"]] }
            return ["contents": [videoRenderer(card.id), videoRenderer("other"), videoRenderer("other")]]
        }
        let partial = try await app.videoContext(for: card)
        XCTAssertEqual(partial.video.title, card.title)
        XCTAssertEqual(partial.video.channel, card.channel)
        XCTAssertEqual(partial.video.durationSeconds, 425)
        XCTAssertEqual(partial.video.thumbnailURL, card.thumbnailURL)
        XCTAssertEqual(partial.video.publishedLabel, "yesterday")
        XCTAssertEqual(partial.relatedVideos?.map(\.id), ["other"])
        XCTAssertEqual(StubYouTubeProtocol.requestCount, 2)

        let unknownOwner = YouTubeVideo(id: card.id, title: "Another card", channelTitle: "")
        let fallback = await app.channel(for: unknownOwner)
        XCTAssertNil(fallback, "The refused response did not confirm the card's owner")

        StubYouTubeProtocol.respond { path, _ in
            guard path.hasSuffix("/player") else { return nil }
            return ["playabilityStatus": ["status": "OK"],
                    "videoDetails": ["videoId": card.id, "title": "New title", "channelId": "UCnew", "author": "New owner",
                                     "shortDescription": "0:00 Intro\n1:30 Deep Dive\n5:00 Wrap"]]
        }
        let updated = try await app.videoContext(for: card)
        XCTAssertNil(updated.relatedVideos)
        XCTAssertEqual(updated.video.title, "New title")
        XCTAssertEqual(updated.video.channelID, "UCnew")
        XCTAssertNil(updated.video.channelAvatarURL)
        XCTAssertEqual(updated.video.viewCountLabel, card.viewCountLabel)
        XCTAssertEqual(updated.video.chapters.map(\.startSeconds), [0, 90, 300])
        XCTAssertEqual(updated.video.durationSeconds, 425)
        let shared = YouTubeVideo(id: card.id, title: "Shared", channelTitle: "New owner and Guest")
        let sharedContext = try await app.videoContext(for: shared)
        XCTAssertEqual(sharedContext.video.channelTitle, "New owner and Guest", "The player names only the uploader")
        XCTAssertEqual(sharedContext.owner?.title, "New owner")
        XCTAssertEqual(sharedContext.owner?.id, "UCnew")
        StubYouTubeProtocol.respond { _, _ in nil }
        let confirmed = await app.channel(for: unknownOwner)
        XCTAssertEqual(confirmed?.id, "UCnew")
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

    @MainActor
    func testSearchCanPagePastOffersAndReconcileALateMemberBadge() async throws {
        StubYouTubeProtocol.respond { [self] _, body in
            let paid = [["metadataBadgeRenderer": ["style": "BADGE_STYLE_TYPE_YPC"]]]
            let members = [["metadataBadgeRenderer": ["style": "BADGE_STYLE_TYPE_MEMBERS_ONLY"]]]
            switch body["continuation"] as? String {
            case "page2":
                return ["contents": [videoRenderer("upload"), continuationItem("page3")]]
            case "page3":
                return ["contents": [videoRenderer("upload", badges: members), videoRenderer("next")]]
            default:
                return ["contents": [videoRenderer("offer", badges: paid), continuationItem("page2")]]
            }
        }
        let client = stubbedClient()
        let state = stubbedApp()
        let catalog = state.searchCatalog
        let current = YouTubeVideo(id: "current", title: "Current", channelTitle: "")
        let hidden = YouTubeVideo(id: "offer", title: "Offer", channelTitle: "")
        let late = YouTubeVideo(id: "upload", title: "Upload", channelTitle: "")
        state.activeVideo = current
        state.activeQueue = [current, hidden, late]
        catalog.query = "show"
        catalog.search(using: client, visible: state.filterVideos)
        for _ in 0..<50 where catalog.continuationToken != "page3" {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(state.filterShelf(catalog.results).items.map(\.id), ["upload"])
        XCTAssertEqual(state.activeQueue.map(\.id), ["current", "upload"])
        await catalog.loadMore(using: client, visible: state.filterVideos)
        XCTAssertEqual(state.filterShelf(catalog.results).items.map(\.id), ["next"])
        XCTAssertEqual(state.activeQueue.map(\.id), ["current"])
        XCTAssertTrue(state.filterVideos([hidden, late]).isEmpty)
        state.handleLoungeCommand(.addVideo(videoID: "upload"))
        XCTAssertEqual(state.activeQueue.map(\.id), ["current"])
        state.startPlayback(video: late)
        XCTAssertEqual(state.activeVideo?.id, "current", "An open Details page cannot start a newly restricted item")
        XCTAssertNil(catalog.continuationToken)
    }

    private func stubbedSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubYouTubeProtocol.self]
        return URLSession(configuration: config)
    }

    private func stubbedClient() -> PublicYouTubeBrowseClient {
        PublicYouTubeBrowseClient(baseURL: URL(string: "https://stub.invalid")!, session: stubbedSession())
    }

    func testCategoryAndSearchPagesPaginateThroughFetchContinuation() async throws {
        // 35 first-page videos: more than the 24 `fetchCategoryVideos` returns, so the page must not be cut.
        let firstPage = (0..<35).map { videoRenderer("p1_\($0)") } + [continuationItem("BROWSE_P2")]
        StubYouTubeProtocol.respond { path, body in
            switch (path, body["browseId"] as? String, body["continuation"] as? String, body["query"] as? String) {
            case ("/youtubei/v1/browse", YouTubeBrowseCategory.news.browseID?, nil, nil):
                return ["contents": ["richGridRenderer": ["contents": firstPage]]]
            case ("/youtubei/v1/browse", nil, "BROWSE_P2", nil):
                return ["onResponseReceivedActions": [["appendContinuationItemsAction": ["continuationItems": [
                    self.videoRenderer("p2_0"),
                    self.lockup("p2_live_001", badge: ["text": "LIVE", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE"], meta: ["900 watching"]),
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
        XCTAssertEqual(page2.videos.map(\.id), ["p2_0", "p2_live_001"])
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

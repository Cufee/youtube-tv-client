import Foundation
import XCTest
@testable import YouTubeTV

final class AccountSwitchTests: XCTestCase {
    @MainActor
    func testLatePagesCannotFollowTheViewerAcrossAccounts() async throws {
        let name = "AccountSwitchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            StubYouTubeProtocol.reset()
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubYouTubeProtocol.self]
        let session = URLSession(configuration: config)
        let base = URL(string: "https://stub.invalid")!
        let client = FixtureYouTubeTVClient(baseURL: base, session: session, signedInAs: "acct_b")
        _ = try await client.signInAs("acct_a")
        let browse = PublicYouTubeBrowseClient(baseURL: base, session: session)
        let app = AppState(defaults: defaults, publicBrowseClient: browse, youTubeTV: client)
        StubYouTubeProtocol.respond { _, _ in [:] }
        await app.switchAccount(to: "acct_a")

        func servePlaylist(video: String, delay: Double) {
            StubYouTubeProtocol.respond { path, _ in
                switch path {
                case "/youtube/v3/playlistItems": return ["items": [["contentDetails": ["videoId": video]]]]
                case "/youtube/v3/videos": return ["items": [["id": video]], "_delay": delay]
                default: return [:]
                }
            }
        }
        func savedHome() throws -> HomeDestination {
            try JSONDecoder().decode(HomeDestination.self, from: XCTUnwrap(defaults.data(forKey: "home_destination")))
        }

        StubYouTubeProtocol.reset()
        servePlaylist(video: "private_a", delay: 1)
        app.setHomeDestination(.playlist(id: "PL_home", title: "A's private playlist"))
        app.searchCatalog.query = "private query"
        app.activeQueue = [YouTubeVideo(id: "private_a", title: "A", channelTitle: "A")]
        app.recordRemoteEvent(RecordedRemoteEvent(channel: "Lounge", name: "play"))
        // Both Home and a separate playlist page have asked for A's videos. The latter
        // isn't cancelled by the switch, so its delayed response exercises the account guard.
        let oldPage = Task { try await app.playlistVideos(id: "PL_other") }
        for _ in 0..<100 where StubYouTubeProtocol.requestCount < 4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(StubYouTubeProtocol.requestCount, 4)
        XCTAssertEqual(try savedHome(), app.homeDestination)

        let video = YouTubeVideo(id: "fixture_001", title: "Card", channelTitle: "Owner")
        let channel = YouTubeChannel(id: "UC1234567890123456789012", title: "Owner")
        let previousKey = try XCTUnwrap(app.detailKey(for: video.id))
        StubYouTubeProtocol.respond { path, _ in
            switch path {
            case "/youtubei/v1/player": return ["_delay": 0.5, "videoDetails": ["videoId": video.id, "title": "A's title"]]
            case "/youtubei/v1/browse": return ["_delay": 0.5, "contents": []]
            default: return [:]
            }
        }
        let oldVideo = Task { try await app.videoContext(for: video) }
        let oldChannel = Task { try await app.channelPage(for: channel) }
        let oldUploads = Task { try await app.moreUploads("older", for: channel) }
        func pendingRequests() -> Int {
            StubYouTubeProtocol.bodies.filter { $0["videoId"] != nil || $0["browseId"] != nil || $0["continuation"] != nil }.count
        }
        for _ in 0..<100 where pendingRequests() < 5 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(pendingRequests(), 5)
        servePlaylist(video: "private_b", delay: 0)
        await app.switchAccount(to: "acct_b")
        XCTAssertEqual(app.activeAccount?.id, "acct_b")
        XCTAssertNotEqual(try XCTUnwrap(app.detailKey(for: video.id)), previousKey)
        XCTAssertEqual(app.homeDestination, .defaultHome)
        XCTAssertEqual(try savedHome(), .defaultHome)
        XCTAssertEqual(app.customHomePlaylistShelf, .pending)
        XCTAssertTrue(app.searchCatalog.query.isEmpty)
        XCTAssertTrue(app.activeQueue.isEmpty)
        XCTAssertTrue(app.recordedRemoteEvents.isEmpty)

        // The same playlist ID must start a fresh request under B.
        app.setHomeDestination(.playlist(id: "PL_home", title: "B's playlist"))
        await app.loadCustomHomePlaylist(id: "PL_home")
        XCTAssertEqual(app.customHomePlaylistShelf.items.map(\.id), ["private_b"])
        do {
            _ = try await oldVideo.value
            XCTFail("A's details returned after the switch")
        } catch is CancellationError {}
        do {
            _ = try await oldChannel.value
            XCTFail("A's uploads returned after the switch")
        } catch is CancellationError {}
        do {
            _ = try await oldUploads.value
            XCTFail("A's next page of uploads returned after the switch")
        } catch is CancellationError {}
        do {
            _ = try await oldPage.value
            XCTFail("A's playlist page returned after the switch")
        } catch is CancellationError {}
        XCTAssertEqual(app.customHomePlaylistShelf.items.map(\.id), ["private_b"])

        let signedOut = await app.signOutActiveAccount()
        XCTAssertTrue(signedOut)
        XCTAssertEqual(app.homeDestination, .defaultHome)
        XCTAssertEqual(try savedHome(), .defaultHome)
        XCTAssertEqual(app.customHomePlaylistShelf, .pending)
    }
}

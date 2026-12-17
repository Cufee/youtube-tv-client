import XCTest
@testable import YouTubeTV

final class TopShelfFeedTests: XCTestCase {
    private func record(_ id: String, at position: Double, of duration: Double, minutesAgo: Double, completed: Bool = false) -> WatchProgressRecord {
        WatchProgressRecord(
            accountID: "acct_private",
            videoID: id,
            title: "Title \(id)",
            channelTitle: "Channel \(id)",
            positionSeconds: position,
            durationSeconds: duration,
            isCompleted: completed,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000 - minutesAgo * 60),
            origin: .localDeviceOnly
        )
    }

    func testFeedListsUnfinishedVideosNewestFirstThenWhatHomeOffers() throws {
        let watching = [
            record("old", at: 90, of: 600, minutesAgo: 50),
            record("done", at: 600, of: 600, minutesAgo: 5, completed: true),
            record("new", at: 252.9, of: 600, minutesAgo: 1),
            record("unknownLength", at: 40, of: 0, minutesAgo: 20),
        ]
        let offered = ["new", "next1", "live1"].map {
            YouTubeVideo(id: $0, title: "Title \($0)", channelTitle: "Channel \($0)", isLive: $0 == "live1")
        } + (0..<20).map { YouTubeVideo(id: "more\($0)", title: "More \($0)", channelTitle: "") }

        let sections = TopShelfFeed.sections(continueWatching: watching, upNext: offered) { $0 == "new" ? "/art/new.jpg" : nil }

        XCTAssertEqual(sections.map(\.title), ["Continue Watching", "Up Next"])
        let continuing = sections[0].items
        XCTAssertEqual(continuing.map(\.id), ["new", "unknownLength", "old"], "Most recently watched first, without the finished one")
        XCTAssertEqual(try XCTUnwrap(continuing[0].progress), 0.4215, accuracy: 0.0001)
        XCTAssertEqual(continuing[0].subtitle, "Channel new · 6 min left", "347 s left rounds up to the minute")
        XCTAssertEqual(continuing[0].link, "youtubetv://watch?v=new&t=252", "The link carries the place in whole seconds")
        XCTAssertEqual(continuing[0].image, "/art/new.jpg")
        XCTAssertEqual(continuing[0].shape, "wide")
        XCTAssertNil(continuing[1].progress, "No progress without a known length")
        XCTAssertEqual(continuing[1].subtitle, "Channel unknownLength")
        XCTAssertEqual(continuing[2].progress, 0.15)

        let next = sections[1].items
        XCTAssertEqual(next.count, TopShelfFeed.itemLimit)
        XCTAssertEqual(next.prefix(3).map(\.id), ["next1", "live1", "more0"], "A video already in Continue Watching is not offered again")
        XCTAssertEqual(next[0].link, "youtubetv://watch?v=next1")
        XCTAssertNil(next[0].progress)
        XCTAssertEqual(next[1].subtitle, "Channel live1 · Live")
        XCTAssertNil(next[2].subtitle)

        // The file holds what a card shows and nothing about whose it is.
        let json = String(decoding: try JSONEncoder().encode(TopShelfFeed(updated: "2026-12-10T12:00:00Z", sections: sections)), as: UTF8.self)
        XCTAssertFalse(json.contains("acct_private"))
        XCTAssertTrue(json.contains("\"version\":1"))

        XCTAssertEqual(
            TopShelfFeed.sections(continueWatching: [], upNext: Array(offered.prefix(1)), imagePath: { _ in nil }).map(\.title),
            ["Up Next"], "A section with nothing in it is left out"
        )
    }

    func testWatchLinkGivesTheVideoAndTheTimeAndRejectsEverythingElse() throws {
        let link = try XCTUnwrap(WatchLink(url: XCTUnwrap(URL(string: "youtubetv://watch?v=fixture_001&t=754"))))
        XCTAssertEqual(link, WatchLink(videoID: "fixture_001", startSeconds: 754))
        XCTAssertEqual(WatchLink(url: link.url), link, "A link the feed wrote reads back the same")

        func parsed(_ text: String) -> WatchLink? { URL(string: text).flatMap(WatchLink.init(url:)) }
        XCTAssertEqual(parsed("YouTubeTV://watch?t=12.5&v=a-b_c"), WatchLink(videoID: "a-b_c", startSeconds: 12.5))
        XCTAssertEqual(parsed("youtubetv://watch?v=abc"), WatchLink(videoID: "abc"), "Without a time the video resumes where it was left")
        for badTime in ["soon", "-5", "nan", "inf"] {
            XCTAssertEqual(parsed("youtubetv://watch?v=abc&t=\(badTime)"), WatchLink(videoID: "abc"), "t=\(badTime) is dropped and the link still plays")
        }
        for notALink in [
            "youtubetv://watch", "youtubetv://watch?v=", "youtubetv://watch?t=30", "youtubetv://settings?v=abc",
            "https://watch?v=abc", "youtubetv://watch?v=abc/../def", "youtubetv://watch?v=abc%20def",
            "youtubetv://watch?v=" + String(repeating: "a", count: 65),
        ] {
            XCTAssertNil(parsed(notALink), notALink)
        }
    }
}

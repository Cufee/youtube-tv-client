import XCTest
@testable import YouTubeTV

@MainActor
final class VideoNumbersTests: XCTestCase {
    func testAVideoKeepsItsNumbersWhenABarerCardOfItArrives() {
        let numbers = VideoNumbers()
        let bare = YouTubeVideo(id: "0V-4lQYNugA", title: "You can't touch Stonehenge any more.", channelTitle: "Tom Scott")
        XCTAssertEqual(numbers.filled(bare), bare)
        numbers.note(bare.id, durationSeconds: 1585, views: "4.8M", published: "1mo ago")
        // The show's tile, and then a player that knows only the length.
        numbers.note(bare.id, durationSeconds: nil, views: nil, published: nil)
        numbers.note(bare.id, durationSeconds: 1586)

        let filled = numbers.filled(bare)
        XCTAssertEqual([filled.title, filled.viewCountLabel, filled.publishedLabel], [bare.title, "4.8M", "1mo ago"])
        XCTAssertEqual(filled.durationSeconds, 1586)
        let live = YouTubeVideo(id: bare.id, title: "Live", channelTitle: "Tom Scott", isLive: true)
        XCTAssertEqual(numbers.filled(live), live)
        let own = YouTubeVideo(id: bare.id, title: "T", channelTitle: "Tom Scott", durationSeconds: 60, viewCountLabel: "5M")
        XCTAssertEqual(numbers.filled(own), own)
    }
}

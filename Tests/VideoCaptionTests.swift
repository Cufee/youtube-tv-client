import Foundation
import XCTest
@testable import YouTubeTV

final class VideoCaptionTests: XCTestCase {

    private let now: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 12))!
    }()

    private func video(channel: String = "Alpine Frame", views: String, published: String) -> YouTubeVideo {
        YouTubeVideo(
            id: "v",
            title: "Title",
            channelID: "UC1",
            channelTitle: channel,
            thumbnailURL: nil,
            bannerURL: nil,
            durationSeconds: 60,
            publishedLabel: published,
            viewCountLabel: views
        )
    }

    func testViewCountsAreNormalisedOnlyWhenTheyOverflowTheirUnit() {
        XCTAssertEqual(VideoCaption.views("1420K views"), "1.4M views")
        XCTAssertEqual(VideoCaption.views("2500 views"), "2.5K views")
        XCTAssertEqual(VideoCaption.views("1,234,567 views"), "1.2M views")
        XCTAssertEqual(VideoCaption.views("318000K views"), "318M views")
        XCTAssertEqual(VideoCaption.views("1000M views"), "1B views")

        // Already in range, or not a count we understand: left exactly as sent.
        XCTAssertEqual(VideoCaption.views("96K views"), "96K views")
        XCTAssertEqual(VideoCaption.views("1.4M views"), "1.4M views")
        XCTAssertEqual(VideoCaption.views("999 views"), "999 views")
        XCTAssertEqual(VideoCaption.views("2.1K watching"), "2.1K watching")
        XCTAssertEqual(VideoCaption.views("5000B views"), "5000B views")
        XCTAssertEqual(VideoCaption.views("No views"), "No views")
        XCTAssertEqual(VideoCaption.views(""), "")
    }

    func testISODatesBecomeRelativeAgesAndOtherLabelsPassThrough() {
        XCTAssertEqual(VideoCaption.age("2026-12-07", now: now), "Today")
        XCTAssertEqual(VideoCaption.age("2026-12-06", now: now), "1 day ago")
        XCTAssertEqual(VideoCaption.age("2026-12-01", now: now), "6 days ago")
        XCTAssertEqual(VideoCaption.age("2026-11-30", now: now), "1 week ago")
        XCTAssertEqual(VideoCaption.age("2026-11-18", now: now), "2 weeks ago")
        XCTAssertEqual(VideoCaption.age("2026-11-07T23:59:00Z", now: now), "1 month ago")
        XCTAssertEqual(VideoCaption.age("2026-06-07", now: now), "6 months ago")
        XCTAssertEqual(VideoCaption.age("2025-12-07", now: now), "1 year ago")
        XCTAssertEqual(VideoCaption.age("2021-12-01", now: now), "5 years ago")

        XCTAssertEqual(VideoCaption.age("2 days ago", now: now), "2 days ago")
        XCTAssertEqual(VideoCaption.age("Streamed 3 weeks ago", now: now), "Streamed 3 weeks ago")
        XCTAssertEqual(VideoCaption.age("2027-01-01", now: now), "", "A date in the future has no age")
        XCTAssertEqual(VideoCaption.age("2026-13-45", now: now), "2026-13-45", "Not a date: left as sent")
        XCTAssertEqual(VideoCaption.age("", now: now), "")
    }

    func testCaptionOffersAShorterLineThatKeepsTheAge() {
        let full = video(views: "1420K views", published: "2026-11-18")
        XCTAssertEqual(
            VideoCaption.lines(for: full, now: now),
            ["Alpine Frame · 1.4M views · 2 weeks ago", "Alpine Frame · 2 weeks ago"]
        )
        // A channel's own page drops the channel and has nothing shorter to fall back to.
        XCTAssertEqual(VideoCaption.lines(for: full, showsChannel: false, now: now), ["1.4M views · 2 weeks ago"])
        // Live: there is no age, so the count is what stays.
        XCTAssertEqual(
            VideoCaption.lines(for: video(views: "2.1K watching", published: ""), now: now),
            ["Alpine Frame · 2.1K watching"]
        )
        XCTAssertEqual(VideoCaption.lines(for: video(views: "", published: ""), now: now), ["Alpine Frame"])
        XCTAssertEqual(VideoCaption.details(for: full, now: now), ["1.4M views", "2 weeks ago"])
    }

    @MainActor
    func testWatchedCardsFillTheStripEvenWithoutAResumePoint() {
        let clip = video(views: "", published: "")
        let marked = WatchProgressRecord(
            accountID: "guest", videoID: clip.id, positionSeconds: 0, durationSeconds: 0,
            isCompleted: true, origin: .localDeviceOnly, markedWatchedAt: now
        )
        let history = MergedWatchHistory(accountID: nil, saved: [marked], history: [], places: AccountPlaces())
        let local = VideoCardLabel(
            video: clip, progress: history.progress[clip.id], watched: history.completedVideoIDs.contains(clip.id)
        )
        XCTAssertEqual(local.progressFraction, 1)

        let completed = WatchProgressRecord(
            accountID: "viewer", videoID: clip.id, positionSeconds: 57, durationSeconds: 60,
            isCompleted: true, origin: .verifiedRemoteAccount
        )
        XCTAssertEqual(VideoCardLabel(video: clip, progress: completed, nowPlaying: true).progressFraction, 1)
        XCTAssertEqual(completed.fraction, 0.95)
    }

    @MainActor
    func testUnfinishedCardsKeepTheirProgressAndVisibilityThreshold() {
        let clip = video(views: "", published: "")
        func fraction(_ position: Double, of duration: Double) -> Double? {
            let progress = WatchProgressRecord(
                accountID: "guest", videoID: clip.id, positionSeconds: position, durationSeconds: duration,
                isCompleted: false, origin: .localDeviceOnly
            )
            return VideoCardLabel(video: clip, progress: progress).progressFraction
        }

        XCTAssertNil(VideoCardLabel(video: clip).progressFraction)
        XCTAssertNil(fraction(5, of: 0))
        XCTAssertNil(fraction(5, of: 500))
        XCTAssertEqual(fraction(6, of: 500), 0.012)
        XCTAssertEqual(fraction(5, of: 20), 0.25)
    }

    func testDescriptionDropsChapterLinesButKeepsOtherTimes() {
        let text = """
        Sunrise over the ridge, shot at 5:30 in the morning.

        0:00 Trailhead
        0:05 Ridge Ascent
        (1:02:10) Summit Panorama
        [12:00] Credits

        Music by Signal Craft. Premieres 10:00 PST.
        """
        XCTAssertEqual(
            VideoCaption.descriptionWithoutChapterLines(text),
            "Sunrise over the ridge, shot at 5:30 in the morning.\n\nMusic by Signal Craft. Premieres 10:00 PST."
        )
        XCTAssertEqual(VideoCaption.descriptionWithoutChapterLines("0:00 Intro\n1:00 End"), "")
        XCTAssertEqual(VideoCaption.descriptionWithoutChapterLines("No chapters here."), "No chapters here.")
    }
}

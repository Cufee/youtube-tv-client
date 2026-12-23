import UIKit
import XCTest
@testable import YouTubeTV

@MainActor
final class MPVQualityTests: XCTestCase {
    func testHLSVideoTracksChangeDecodedSizeAndKeepPlaying() async throws {
        let port = UInt16(ProcessInfo.processInfo.environment["YT_FIXTURE_PORT"] ?? "") ?? 44199
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let health = try? await URLSession.shared.data(from: base.appendingPathComponent("healthz"))
        guard (health?.1 as? HTTPURLResponse)?.statusCode == 200 else { throw XCTSkip("Fixture server not running") }

        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first)
        let engine = MPVPlaybackEngine()
        let view = engine.makePlayerView()
        view.frame = window.bounds
        window.addSubview(view)
        defer { engine.stop(); engine.shutdown(); view.removeFromSuperview() }
        engine.load(url: base.appendingPathComponent("media/hls/quality.m3u8"),
                    title: "Quality", channel: "Test", qualityLabel: "Auto")

        let initial = try await playingPicture(engine, height: nil)
        XCTAssertNil(initial.selectedQualityLabel)
        XCTAssertEqual(initial.qualityOptions.map(\.label), ["1080p", "720p"])
        for height in [720, 1080, 720, nil] {
            let label = height.map { "\($0)p" }
            let before = engine.snapshot.positionSeconds
            engine.selectQuality(label: label, shouldStartPaused: { false })
            let picture = try await playingPicture(engine, height: height)
            XCTAssertGreaterThan(picture.positionSeconds, before)
            XCTAssertEqual(picture.qualityOptions.map(\.label), ["1080p", "720p"])
            XCTAssertEqual(picture.selectedQualityLabel, label)
            if let height {
                XCTAssertEqual(picture.videoWidth, height == 720 ? 1280 : 1920)
                XCTAssertEqual(picture.videoHeight, height)
                XCTAssertEqual(picture.playingQualityLabel, label)
            } else {
                // Auto may keep the last track, but it still has an observed picture.
                XCTAssertTrue([720, 1080].contains(picture.videoHeight))
                XCTAssertEqual(picture.videoWidth, picture.videoHeight * 16 / 9)
                XCTAssertEqual(picture.playingQualityLabel, "\(picture.videoHeight)p")
            }
        }
    }

    private func playingPicture(_ engine: MPVPlaybackEngine, height: Int?) async throws -> PlaybackSnapshot {
        struct Timeout: Error { let expected: String, actual: String }
        let deadline = ContinuousClock.now + .seconds(8)
        var firstPosition: Double?
        while true {
            let s = engine.snapshot
            // A track selection can update the menu before video-params reports the new picture.
            if s.phase == .playing, !s.isSeeking, s.firstFrameMs != nil, s.videoHeight > 0,
               height == nil || s.videoHeight == height {
                if let firstPosition, s.positionSeconds > firstPosition + 0.25 { return s }
                if firstPosition == nil { firstPosition = s.positionSeconds }
            } else {
                firstPosition = nil
            }
            guard ContinuousClock.now < deadline else {
                throw Timeout(expected: height.map { "\($0)p" } ?? "Auto",
                              actual: "\(s.phase), \(s.videoWidth)x\(s.videoHeight), \(s.positionSeconds)s, \(s.qualityOptions.map(\.label))")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

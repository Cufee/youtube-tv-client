#if os(tvOS)
import Foundation
import QuartzCore
import UIKit

/// With `--frame-trace`, record only focus timestamps and frame durations through half a
/// second after the last focus move.
@MainActor
final class FrameTrace: NSObject {
    private static var shared: FrameTrace?

    static func startIfRequested() {
        guard shared == nil, ProcessInfo.processInfo.arguments.contains("--frame-trace") else { return }
        let trace = FrameTrace()
        shared = trace
        trace.start()
    }

    private struct Document: Encodable {
        var expectedFrameMs: Double = 1000 / 60
        /// Seconds since the trace started.
        var focusMoves: [Double] = []
        /// When each frame was shown, in seconds since the trace started, and how long after the
        /// previous one, in milliseconds.
        var frames: [[Double]] = []
    }

    private var link: CADisplayLink?
    private let startedAt = CACurrentMediaTime()
    private var lastTimestamp: CFTimeInterval = 0
    private var activeUntil: CFTimeInterval = 0
    private var doc = Document()
    private var dirty = false
    private let fileURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("youtubetv-frames.json")

    private func start() {
        try? FileManager.default.removeItem(at: fileURL)
        NotificationCenter.default.addObserver(
            self, selector: #selector(focusDidUpdate), name: UIFocusSystem.didUpdateNotification, object: nil
        )
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func focusDidUpdate() {
        let now = CACurrentMediaTime()
        doc.focusMoves.append(now - startedAt)
        activeUntil = now + 0.5
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        defer { lastTimestamp = now }
        guard lastTimestamp > 0 else { return }
        if now <= activeUntil {
            doc.frames.append([now - startedAt, (now - lastTimestamp) * 1000])
            doc.expectedFrameMs = (link.targetTimestamp - link.timestamp) * 1000
            dirty = true
        } else if dirty {
            dirty = false
            if let data = try? JSONEncoder().encode(doc) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }
}
#else
/// The scrolling benchmark drives the tvOS Simulator only.
@MainActor
enum FrameTrace {
    static func startIfRequested() {}
}
#endif

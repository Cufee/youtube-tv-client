import Foundation
import QuartzCore
#if os(tvOS)
import UIKit
#endif
import os

/// Opt-in profiling (`--profile`). Each JSON line has a kind and a monotonic timestamp.
/// Only app-defined labels, counters and timings belong in the trace or signposts.
final class ProfileTrace: NSObject, @unchecked Sendable {
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("--profile")
    static let shared: ProfileTrace? = isEnabled ? ProfileTrace() : nil
    static let requestHeader = "X-Profile-Request"

    /// Callers may supply video identifiers or raw errors. Keep only known metrics and phases.
    static func event(_ kind: String, _ fields: @autoclosure () -> [String: Any] = [:]) {
        guard let shared else { return }
        let keys: Set<String>
        switch kind {
        case "req": keys = ["id", "status", "bytes", "cache", "reused", "start", "end", "sent", "first", "error"]
        case "art", "decode", "resolved", "firstFrame", "displayedFrame": keys = ["ms"]
        case "shelf": keys = ["ms", "count", "failed"]
        case "preparing", "prebuffer", "prepared", "adopt", "play", "playError", "seek", "seekDone": keys = []
        case "phase":
            let phase = fields()["phase"] as? String ?? ""
            let labels = ["idle", "loading", "playing", "paused", "buffering", "ended", "failed"]
            let label = labels.first { phase == $0 || phase.hasPrefix($0 + "(") } ?? "unknown"
            shared.record(kind, ["phase": label])
            return
        default: return
        }
        shared.record(kind, keys.isEmpty ? [:] : fields().filter { keys.contains($0.key) && $0.value is NSNumber })
    }

    /// Records the request's timing once it finishes. Pass it as `data(for:delegate:)`'s delegate.
    static var taskDelegate: (any URLSessionTaskDelegate)? { shared?.metrics }

    /// Gives the request an ID the fixture server's request log repeats, so both sides join.
    static func tag(_ request: inout URLRequest) {
        guard let shared else { return }
        request.setValue(String(shared.nextRequestID()), forHTTPHeaderField: requestHeader)
    }

    static func time(of date: Date) -> Double {
        guard let shared else { return 0 }
        return date.timeIntervalSince1970 - shared.wall0
    }

    @MainActor static func startIfRequested() {
        shared?.start()
    }

    private let start0 = CACurrentMediaTime()
    private let wall0: Double
    private let lock = NSLock()
    private var buffer = Data()
    private var requestCounter = 0
    private let queue = DispatchQueue(label: "youtubetv.profile", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var handle: FileHandle?
    #if os(tvOS)
    private var link: CADisplayLink?
    #endif
    private var lastFrame: CFTimeInterval = 0
    private let metrics = ProfileTaskMetrics()
    private let signposter = OSSignposter(subsystem: "TVClient", category: .pointsOfInterest)
    private let fileURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("youtubetv-profile.jsonl")

    private override init() {
        wall0 = Date().timeIntervalSince1970
        super.init()
    }

    private var now: Double { CACurrentMediaTime() - start0 }

    private func nextRequestID() -> Int {
        lock.lock()
        defer { lock.unlock() }
        requestCounter += 1
        return requestCounter
    }

    private func record(_ kind: String, _ fields: [String: Any], at t: Double? = nil) {
        var obj = fields
        obj["k"] = kind
        obj["t"] = ((t ?? now) * 10_000).rounded() / 10_000
        guard var line = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        lock.lock()
        buffer.append(line)
        lock.unlock()
        if !["f", "mem", "req", "decode"].contains(kind) {
            signposter.emitEvent("profile", "\(kind, privacy: .public)")
        }
    }

    @MainActor private func start() {
        try? FileManager.default.removeItem(at: fileURL)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: fileURL)
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        record("start", [
            "w0": wall0,
            "build": configuration,
        ], at: 0)

        #if os(tvOS)
        NotificationCenter.default.addObserver(
            self, selector: #selector(focusDidUpdate(_:)), name: UIFocusSystem.didUpdateNotification, object: nil
        )
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        UIApplication.profileSwizzleSendEvent()
        #endif

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        // @Sendable: runs on `queue`, so it must not inherit start()'s main-actor isolation.
        timer.setEventHandler { @Sendable [weak self] in
            guard let self else { return }
            self.record("mem", ["mb": Self.footprintMB()])
            self.flush()
        }
        timer.resume()
        self.timer = timer
    }

    private func flush() {
        lock.lock()
        let data = buffer
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
        guard !data.isEmpty else { return }
        handle?.write(data)
    }

    #if os(tvOS)
    @objc private func tick(_ link: CADisplayLink) {
        let ts = link.timestamp
        defer { lastFrame = ts }
        guard lastFrame > 0 else {
            record("display", ["expectedFrameMs": (link.targetTimestamp - link.timestamp) * 1000], at: ts - start0)
            return
        }
        record("f", ["ms": ((ts - lastFrame) * 10_000).rounded() / 10], at: ts - start0)
    }

    /// UIFocusSystem posts its updates on the main thread.
    @MainActor @objc private func focusDidUpdate(_ note: Notification) {
        let context = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext
        var fields: [String: Any] = [:]
        if let view = context?.nextFocusedItem as? UIView, let window = view.window {
            let frame = view.convert(view.bounds, to: window)
            fields["x"] = Int(frame.minX)
            fields["y"] = Int(frame.minY)
        }
        record("focus", fields)
    }

    fileprivate func pressed(_ press: UIPress) {
        let phase: String
        switch press.phase {
        case .began: phase = "down"
        case .ended: phase = "up"
        case .cancelled: phase = "cancel"
        default: return
        }
        let button: String
        switch press.type {
        case .upArrow: button = "up"
        case .downArrow: button = "down"
        case .leftArrow: button = "left"
        case .rightArrow: button = "right"
        case .select: button = "select"
        case .menu: button = "menu"
        case .playPause: button = "playPause"
        case .pageUp: button = "pageUp"
        case .pageDown: button = "pageDown"
        default: button = "other\(press.type.rawValue)"
        }
        record("press", ["button": button, "phase": phase])
    }
    #endif

    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return (Double(info.phys_footprint) / 1_048_576 * 10).rounded() / 10
    }
}

/// Records each finished request's timing as a `req` event.
private final class ProfileTaskMetrics: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let tx = metrics.transactionMetrics.last else { return }
        var fields: [String: Any] = [
            "status": (task.response as? HTTPURLResponse)?.statusCode ?? 0,
            "bytes": tx.countOfResponseBodyBytesReceived,
            "cache": tx.resourceFetchType == .localCache,
            "reused": tx.isReusedConnection,
            "start": ProfileTrace.time(of: metrics.taskInterval.start),
            "end": ProfileTrace.time(of: metrics.taskInterval.end),
        ]
        if let id = task.originalRequest?.value(forHTTPHeaderField: ProfileTrace.requestHeader) { fields["id"] = Int(id) }
        if let sent = tx.requestStartDate { fields["sent"] = ProfileTrace.time(of: sent) }
        if let first = tx.responseStartDate { fields["first"] = ProfileTrace.time(of: first) }
        if task.error != nil { fields["error"] = true }
        ProfileTrace.event("req", fields)
    }
}

#if os(tvOS)
extension UIApplication {
    fileprivate static func profileSwizzleSendEvent() {
        guard let original = class_getInstanceMethod(UIApplication.self, #selector(sendEvent(_:))),
              let replacement = class_getInstanceMethod(UIApplication.self, #selector(profileSendEvent(_:)))
        else { return }
        method_exchangeImplementations(original, replacement)
    }

    /// Swapped with `sendEvent(_:)` while profiling, so this calls the original.
    @objc private func profileSendEvent(_ event: UIEvent) {
        if let presses = event as? UIPressesEvent {
            for press in presses.allPresses {
                ProfileTrace.shared?.pressed(press)
            }
        }
        profileSendEvent(event)
    }
}
#endif

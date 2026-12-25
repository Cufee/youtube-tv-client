import AVFoundation
import AVKit

// What playback needs from the platform: a view that hosts the AVPlayerLayer, the audio session,
// and matching the TV's display mode to the video. The rest of the engine is shared.
#if canImport(UIKit)
import UIKit
public typealias PlatformView = UIView

final class PlayerSurfaceView: UIView {
    private(set) var playerLayer = AVPlayerLayer()
    var onAttach: (() -> Void)?

    func resetPlayerLayer() {
        playerLayer.removeFromSuperlayer()
        playerLayer = AVPlayerLayer()
        playerLayer.frame = bounds
        layer.addSublayer(playerLayer)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onAttach?() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
#else
import AppKit
public typealias PlatformView = NSView

final class PlayerSurfaceView: NSView {
    private(set) var playerLayer = AVPlayerLayer()
    var onAttach: (() -> Void)?

    func resetPlayerLayer() {
        playerLayer = AVPlayerLayer()
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer = playerLayer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onAttach?() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer = playerLayer
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
#endif

/// Wait for a refresh with the video surface in a window. A decoder can become ready
/// offscreen, and SwiftUI can attach the view before giving it its final size.
@MainActor
final class FirstFrameDisplay: NSObject {
    private weak var view: PlatformView?
    private var link: CADisplayLink?
    private var action: (() -> Void)?

    func schedule(in view: PlatformView, action: @escaping () -> Void) {
        guard link == nil, view.window != nil else { return }
        self.view = view
        self.action = action
        #if os(tvOS)
        let link = CADisplayLink(target: self, selector: #selector(refresh))
        #else
        let link = view.displayLink(target: self, selector: #selector(refresh))
        #endif
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    func cancel() {
        link?.invalidate()
        link = nil
        action = nil
    }

    @objc private func refresh() {
        guard let view, view.window != nil else { cancel(); return }
        guard !view.bounds.isEmpty, !view.isHidden else { return }
        let deliver = action
        cancel()
        deliver?()
    }
}

@MainActor
enum PlaybackPlatform {
    #if os(tvOS)
    nonisolated static let deviceName = "Apple TV"
    #else
    nonisolated static let deviceName = "Mac"
    #endif

    nonisolated static func setPlaybackCategory() {
        #if os(tvOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, policy: .longFormAudio, options: [])
        #endif
    }

    /// Exclusive `.playback` + `.longFormAudio` on tvOS, so AirPods and CEC buttons stay bound here.
    /// macOS has no app audio session.
    static func activateExclusiveAudio() {
        #if os(tvOS)
        setPlaybackCategory()
        try? AVAudioSession.sharedInstance().setActive(true)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
    }

    /// Gives the audio back when no video plays here: leaving the player, or the app leaving the
    /// screen. The session used to stay active from the first video until the app was quit, so the
    /// Apple TV's long-form audio route stayed held for it while other apps played. On the main
    /// actor, in order with `activateExclusiveAudio`, so a video started right after cannot find
    /// its audio taken away. `load` and `play()` take it again.
    static func releaseAudio() {
        #if os(tvOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    /// Match Content on tvOS only.
    static func matchDisplay(to item: AVPlayerItem, in view: PlayerSurfaceView) -> Task<Void, Never>? {
        #if os(tvOS)
        guard let window = view.window,
              window.responds(to: NSSelectorFromString("avDisplayManager")) else { return nil }
        let manager = window.avDisplayManager
        guard manager.isDisplayCriteriaMatchingEnabled else { return nil }
        return Task { [weak view] in
            guard let tracks = try? await item.asset.loadTracks(withMediaType: .video),
                  let track = tracks.first,
                  let fps = try? await track.load(.nominalFrameRate),
                  let descs = try? await track.load(.formatDescriptions),
                  let desc = descs.first,
                  fps > 0, !Task.isCancelled, view?.window === window,
                  view?.playerLayer.player?.currentItem === item,
                  manager.isDisplayCriteriaMatchingEnabled else { return }
            manager.preferredDisplayCriteria = AVDisplayCriteria(refreshRate: fps, formatDescription: desc)
        }
        #else
        return nil
        #endif
    }

    static func clearDisplayMatch(in view: PlatformView) {
        #if os(tvOS)
        guard let window = view.window,
              window.responds(to: NSSelectorFromString("avDisplayManager")) else { return }
        window.avDisplayManager.preferredDisplayCriteria = nil
        #endif
    }
}

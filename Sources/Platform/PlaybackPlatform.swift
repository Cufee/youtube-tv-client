import AVFoundation
import AVKit

// What playback needs from the platform: a view that hosts the AVPlayerLayer, the audio session,
// and matching the TV's display mode to the video. The rest of the engine is shared.
#if canImport(UIKit)
import UIKit
public typealias PlatformView = UIView

final class PlayerSurfaceView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
#else
import AppKit
public typealias PlatformView = NSView

final class PlayerSurfaceView: NSView {
    let playerLayer = AVPlayerLayer()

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

@MainActor
enum PlaybackPlatform {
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

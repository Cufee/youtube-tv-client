import CoreGraphics
import QuartzCore

#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// MoltenVK briefly reports a 1x1 drawable while layout settles. Ignoring it keeps the last
/// real drawable instead of flashing or getting stuck at a tiny surface.
final class MPVProtectedMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            guard Int(newValue.width) > 1, Int(newValue.height) > 1 else { return }
            super.drawableSize = newValue
        }
    }

    #if os(macOS)
    /// SwiftUI adds the view with no size at first. mpv reads the size once, and would keep to one black pixel.
    override var bounds: CGRect {
        get { super.bounds }
        set {
            guard newValue.width > 1, newValue.height > 1 else { return }
            super.bounds = newValue
        }
    }

    /// mpv asks for a BT.709 that macOS shows darker than AVPlayer shows the same picture.
    override var colorspace: CGColorSpace? {
        get { super.colorspace }
        set { super.colorspace = newValue?.name == CGColorSpace.itur_709 ? CGColorSpace(name: CGColorSpace.coreMedia709) : newValue }
    }
    #endif
}

#if canImport(UIKit)
@MainActor
final class MPVSurfaceView: UIView {
    override class var layerClass: AnyClass { MPVProtectedMetalLayer.self }

    var onAttach: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onAttach?() }
    }

    var metalLayer: MPVProtectedMetalLayer { layer as! MPVProtectedMetalLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        metalLayer.contentsScale = contentScaleFactor
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}
#else
@MainActor
final class MPVSurfaceView: NSView {
    let metalLayer = MPVProtectedMetalLayer()
    var onAttach: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onAttach?() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        // A prepared video has no window yet to take the scale from.
        metalLayer.contentsScale = 2
        updateDrawableSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = metalLayer.contentsScale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }
}
#endif

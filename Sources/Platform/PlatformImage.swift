import SwiftUI

// The image type the artwork cache keeps: UIImage on tvOS, NSImage on the Mac.
#if canImport(UIKit)
import UIKit
public typealias PlatformImage = UIImage

extension Image {
    init(platformImage: PlatformImage) { self.init(uiImage: platformImage) }
}
#else
import AppKit
public typealias PlatformImage = NSImage

extension NSImage {
    /// Pixel-sized, as `UIImage(cgImage:)` is at scale 1.
    convenience init(cgImage: CGImage) {
        self.init(cgImage: cgImage, size: .zero)
    }
}

extension Image {
    init(platformImage: PlatformImage) { self.init(nsImage: platformImage) }
}
#endif

extension PlatformImage {
    /// The decoded bitmap, as `UIImage.cgImage` gives it.
    var bitmap: CGImage? {
        #if canImport(UIKit)
        cgImage
        #else
        cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }

    /// Bytes the cache charges for the image.
    var cacheCost: Int {
        #if canImport(UIKit)
        Int(size.width * size.height * scale * scale * 4)
        #else
        bitmap.map { $0.width * $0.height * 4 } ?? Int(size.width * size.height * 4)
        #endif
    }
}

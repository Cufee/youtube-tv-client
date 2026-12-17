// Renders the "Scanline Play" brand mark into the tvOS asset catalog (layered Home Screen + App
// Store icons and the Top Shelf images) and the Mac app icon, the same layers flattened onto the
// macOS icon grid, into the Mac-only asset catalog.
//
//   swift Scripts/render_brand_assets.swift
//
// The mark is a rounded play triangle sliced into five horizontal "scanline" bands, stepping
// from amber at the top to crimson at the bottom. `BrandMark` in Sources/Views/BrandMark.swift
// draws the same geometry in SwiftUI; keep the two in sync.

import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Mark geometry (shared spec with BrandMark.swift)

enum Mark {
    /// Width of the triangle relative to its height.
    static let aspect: CGFloat = 0.92
    static let cornerRadius: CGFloat = 0.11
    static let bandCount = 5
    static let slit: CGFloat = 0.055
    /// Amber → crimson, top to bottom.
    static let bandColors: [(CGFloat, CGFloat, CGFloat)] = [
        (1.000, 0.640, 0.250),
        (1.000, 0.470, 0.235),
        (0.985, 0.310, 0.230),
        (0.925, 0.180, 0.235),
        (0.820, 0.095, 0.255),
    ]

    static func triangle(in r: CGRect) -> CGPath {
        // y-down coordinates: tip points right.
        let a = CGPoint(x: r.minX, y: r.minY)
        let b = CGPoint(x: r.maxX, y: r.midY)
        let c = CGPoint(x: r.minX, y: r.maxY)
        let radius = cornerRadius * r.height
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX, y: r.midY))
        p.addArc(tangent1End: a, tangent2End: b, radius: radius)
        p.addArc(tangent1End: b, tangent2End: c, radius: radius)
        p.addArc(tangent1End: c, tangent2End: a, radius: radius)
        p.closeSubpath()
        return p
    }

    static func bands(in r: CGRect) -> [CGRect] {
        let slitH = slit * r.height
        let bandH = (r.height - slitH * CGFloat(bandCount - 1)) / CGFloat(bandCount)
        return (0..<bandCount).map { i in
            CGRect(x: r.minX - 1, y: r.minY + CGFloat(i) * (bandH + slitH), width: r.width + 2, height: bandH)
        }
    }

    /// Frame for a mark of the given height, optically centred on `center`
    /// (a play triangle's mass sits left of its bounding box, so nudge it right).
    static func frame(height: CGFloat, center: CGPoint) -> CGRect {
        let w = height * aspect
        return CGRect(x: center.x - w / 2 + w * 0.07, y: center.y - height / 2, width: w, height: height)
    }

    static func draw(in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        ctx.addPath(triangle(in: rect))
        ctx.clip()
        for (band, color) in zip(bands(in: rect), bandColors) {
            ctx.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
            ctx.fill(band)
        }
        ctx.restoreGState()
    }
}

// MARK: - Canvas

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a)
}

/// Draws in a y-down point space of `size`, rendered at `scale`, and writes a PNG.
func render(_ url: URL, size: CGSize, scale: CGFloat, opaque: Bool, draw: (CGContext, CGSize) -> Void) {
    let w = Int(size.width * scale), h = Int(size.height * scale)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    // Draw at 16 bits per channel, then quantise to 8 with a 4×4 ordered dither so the dark
    // gradients and glow don't band on large TVs (and the PNGs still compress well).
    let ctx16 = CGContext(data: nil, width: w, height: h, bitsPerComponent: 16, bytesPerRow: 0, space: space,
                          bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
    ctx16.translateBy(x: 0, y: CGFloat(h))
    ctx16.scaleBy(x: scale, y: -scale)
    ctx16.interpolationQuality = .high
    draw(ctx16, size)
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: alpha.rawValue)!
    let bayer: [Int] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]
    let src = ctx16.data!.assumingMemoryBound(to: UInt16.self)
    let dst = ctx.data!.assumingMemoryBound(to: UInt8.self)
    for y in 0..<h {
        let inLine = src + y * ctx16.bytesPerRow / 2, outLine = dst + y * ctx.bytesPerRow
        for x in 0..<w {
            let threshold = (bayer[(y & 3) * 4 + (x & 3)] * 2 + 1) * 257 / 32  // centred in one 8-bit step
            let a = opaque ? 255 : (Int(inLine[x * 4 + 3]) + 128) / 257
            outLine[x * 4 + 3] = UInt8(a)
            for c in 0..<3 {  // premultiplied colour may not exceed alpha
                outLine[x * 4 + c] = UInt8(min(a, (Int(inLine[x * 4 + c]) + threshold) / 257))
            }
        }
    }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest), "failed to write \(url.path)")
}

// MARK: - Layers

/// Warm near-black canvas with a soft ember glow behind the mark.
func drawBackground(_ ctx: CGContext, _ size: CGSize, glowCenter: CGPoint, glowRadius: CGFloat) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let base = CGGradient(colorsSpace: space, colors: [srgb(0.105, 0.040, 0.055), srgb(0.035, 0.016, 0.024)] as CFArray,
                          locations: [0, 1])!
    ctx.drawLinearGradient(base, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
    let glow = CGGradient(colorsSpace: space, colors: [srgb(0.86, 0.16, 0.20, 0.42), srgb(0.86, 0.16, 0.20, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: glowCenter, startRadius: 0, endCenter: glowCenter, endRadius: glowRadius,
                           options: [])
}

/// A blurred silhouette of the mark that separates from the background as the icon tilts.
func drawHalo(_ ctx: CGContext, markRect: CGRect) {
    let offset = 10_000.0
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: offset * ctx.ctm.a, height: 0), blur: markRect.height * 0.32 * ctx.ctm.a,
                  color: srgb(1.0, 0.33, 0.20, 0.85))
    ctx.addPath(Mark.triangle(in: markRect.offsetBy(dx: -offset, dy: 0)))
    ctx.setFillColor(srgb(1, 1, 1))
    ctx.fillPath()
    ctx.restoreGState()
}

func drawFront(_ ctx: CGContext, markRect: CGRect) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -markRect.height * 0.03 * ctx.ctm.a),
                  blur: markRect.height * 0.08 * ctx.ctm.a, color: srgb(0, 0, 0, 0.45))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    Mark.draw(in: ctx, rect: markRect)
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

func wordmark(fontSize: CGFloat) -> NSAttributedString {
    let text = NSMutableAttributedString(string: "Scanline", attributes: [
        .font: NSFont.systemFont(ofSize: fontSize, weight: .heavy),
        .foregroundColor: NSColor.white,
        .kern: -fontSize * 0.02,
    ])
    text.append(NSAttributedString(string: " TV", attributes: [
        .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
        .foregroundColor: NSColor(white: 1, alpha: 0.62),
    ]))
    return text
}

// MARK: - Asset catalog

let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let catalog = repo.appendingPathComponent("Sources/Resources/Assets.xcassets")
let brand = catalog.appendingPathComponent("App Icon & Top Shelf Image.brandassets")
let info = #""info" : { "author" : "xcode", "version" : 1 }"#

func writeJSON(_ dir: URL, _ body: String) {
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try! "{\n  \(body)\n}\n".write(to: dir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
}

func imageset(_ dir: URL, base: String, scales: [CGFloat], size: CGSize, opaque: Bool,
              draw: (CGContext, CGSize) -> Void) {
    var entries: [String] = []
    for scale in scales {
        let name = "\(base)@\(Int(scale))x.png"
        render(dir.appendingPathComponent(name), size: size, scale: scale, opaque: opaque, draw: draw)
        entries.append(#"{ "filename" : "\#(name)", "idiom" : "tv", "scale" : "\#(Int(scale))x" }"#)
    }
    writeJSON(dir, "\"images\" : [\n    \(entries.joined(separator: ",\n    "))\n  ],\n  \(info)")
}

func iconStack(_ name: String, size: CGSize, scales: [CGFloat]) {
    let stack = brand.appendingPathComponent("\(name).imagestack")
    let center = CGPoint(x: size.width / 2, y: size.height / 2)
    let markRect = Mark.frame(height: size.height * 0.62, center: center)
    let layers: [(String, Bool, (CGContext, CGSize) -> Void)] = [
        ("Front", false, { ctx, _ in drawFront(ctx, markRect: markRect) }),
        ("Middle", false, { ctx, _ in drawHalo(ctx, markRect: markRect) }),
        ("Back", true, { ctx, s in drawBackground(ctx, s, glowCenter: center, glowRadius: s.width * 0.5) }),
    ]
    for (layer, opaque, draw) in layers {
        let dir = stack.appendingPathComponent("\(layer).imagestacklayer")
        writeJSON(dir, info)
        imageset(dir.appendingPathComponent("Content.imageset"), base: layer.lowercased(), scales: scales,
                 size: size, opaque: opaque, draw: draw)
    }
    let refs = layers.map { #"{ "filename" : "\#($0.0).imagestacklayer" }"# }.joined(separator: ",\n    ")
    writeJSON(stack, "\(info),\n  \"layers\" : [\n    \(refs)\n  ]")
}

func topShelf(_ name: String, size: CGSize) {
    imageset(brand.appendingPathComponent("\(name).imageset"), base: "top-shelf", scales: [1, 2], size: size,
             opaque: true) { ctx, s in
        let markH = s.height * 0.34
        let text = wordmark(fontSize: markH * 0.62)
        let bounds = text.size()
        // Mark + wordmark lockup, centred as one unit.
        let lockupW = markH * Mark.aspect + markH * 0.42 + bounds.width
        let left = (s.width - lockupW) / 2
        let markRect = CGRect(x: left, y: (s.height - markH) / 2, width: markH * Mark.aspect, height: markH)
        drawBackground(ctx, s, glowCenter: CGPoint(x: markRect.midX, y: markRect.midY), glowRadius: s.height * 0.9)
        drawHalo(ctx, markRect: markRect)
        drawFront(ctx, markRect: markRect)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        text.draw(at: CGPoint(x: markRect.maxX + markH * 0.42, y: (s.height - bounds.height) / 2))
        NSGraphicsContext.restoreGraphicsState()
    }
}

try? FileManager.default.removeItem(at: brand)
writeJSON(catalog, info)
iconStack("App Icon", size: CGSize(width: 400, height: 240), scales: [1, 2])
iconStack("App Icon - App Store", size: CGSize(width: 1280, height: 768), scales: [1])
topShelf("Top Shelf Image", size: CGSize(width: 1920, height: 720))
topShelf("Top Shelf Image Wide", size: CGSize(width: 2320, height: 720))
writeJSON(brand, """
"assets" : [
    { "filename" : "App Icon - App Store.imagestack", "idiom" : "tv", "role" : "primary-app-icon", "size" : "1280x768" },
    { "filename" : "App Icon.imagestack", "idiom" : "tv", "role" : "primary-app-icon", "size" : "400x240" },
    { "filename" : "Top Shelf Image Wide.imageset", "idiom" : "tv", "role" : "top-shelf-image-wide", "size" : "2320x720" },
    { "filename" : "Top Shelf Image.imageset", "idiom" : "tv", "role" : "top-shelf-image", "size" : "1920x720" }
  ],
  \(info)
""")

// MARK: - Mac app icon

/// The tvOS icon's layers, flattened into the macOS icon shape: an 824 pt rounded square centred
/// in a 1024 pt canvas, with the system icon shadow below it. Each size is drawn from the
/// geometry, so the small ones stay sharp.
func macIcon() {
    let macCatalog = repo.appendingPathComponent("Sources/MacResources/MacAssets.xcassets")
    let iconSet = macCatalog.appendingPathComponent("AppIcon.appiconset")
    try? FileManager.default.removeItem(at: iconSet)
    writeJSON(macCatalog, info)
    let canvas = CGSize(width: 1024, height: 1024)
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    let center = CGPoint(x: body.midX, y: body.midY)
    let markRect = Mark.frame(height: body.height * 0.52, center: center)
    var entries: [String] = []
    for points in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
            render(iconSet.appendingPathComponent(name), size: canvas,
                   scale: CGFloat(points * scale) / canvas.width, opaque: false) { ctx, _ in
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -10 * ctx.ctm.a), blur: 20 * ctx.ctm.a,
                              color: srgb(0, 0, 0, 0.3))
                ctx.addPath(shape)
                ctx.setFillColor(srgb(0.035, 0.016, 0.024))
                ctx.fillPath()
                ctx.restoreGState()
                ctx.saveGState()
                ctx.addPath(shape)
                ctx.clip()
                ctx.translateBy(x: body.minX, y: body.minY)
                drawBackground(ctx, body.size, glowCenter: CGPoint(x: body.width / 2, y: body.height / 2),
                               glowRadius: body.width * 0.62)
                ctx.translateBy(x: -body.minX, y: -body.minY)
                drawHalo(ctx, markRect: markRect)
                drawFront(ctx, markRect: markRect)
                ctx.restoreGState()
            }
            entries.append(#"{ "filename" : "\#(name)", "idiom" : "mac", "scale" : "\#(scale)x", "size" : "\#(points)x\#(points)" }"#)
        }
    }
    writeJSON(iconSet, "\"images\" : [\n    \(entries.joined(separator: ",\n    "))\n  ],\n  \(info)")
    print("Wrote \(macCatalog.path)")
}
macIcon()
print("Wrote \(catalog.path)")

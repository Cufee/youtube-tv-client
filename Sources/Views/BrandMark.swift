import SwiftUI

/// The app's "Scanline Play" mark: a rounded play triangle sliced into five horizontal bands,
/// amber at the top to crimson at the bottom. Scripts/render_brand_assets.swift draws the same
/// geometry for the Home Screen icon and Top Shelf; keep the two in sync.
struct BrandMark: View {
    static let aspect: CGFloat = 0.92
    // Read by the Canvas renderer, which runs off the main actor.
    nonisolated private static let cornerRadius: CGFloat = 0.11
    nonisolated private static let slit: CGFloat = 0.055
    nonisolated private static let bandColors: [Color] = [
        Color(red: 1.000, green: 0.640, blue: 0.250),
        Color(red: 1.000, green: 0.470, blue: 0.235),
        Color(red: 0.985, green: 0.310, blue: 0.230),
        Color(red: 0.925, green: 0.180, blue: 0.235),
        Color(red: 0.820, green: 0.095, blue: 0.255),
    ]

    var body: some View {
        Canvas { @Sendable (context: inout GraphicsContext, size: CGSize) in
            let rect = CGRect(origin: .zero, size: size)
            context.clip(to: Self.triangle(in: rect))
            let slitHeight = Self.slit * rect.height
            let count = CGFloat(Self.bandColors.count)
            let bandHeight = (rect.height - slitHeight * (count - 1)) / count
            for (index, color) in Self.bandColors.enumerated() {
                let y = CGFloat(index) * (bandHeight + slitHeight)
                context.fill(Path(CGRect(x: 0, y: y, width: rect.width, height: bandHeight)), with: .color(color))
            }
        }
        .aspectRatio(Self.aspect, contentMode: .fit)
        .accessibilityHidden(true)
    }

    nonisolated private static func triangle(in r: CGRect) -> Path {
        let radius = cornerRadius * r.height
        let top = CGPoint(x: r.minX, y: r.minY)
        let tip = CGPoint(x: r.maxX, y: r.midY)
        let bottom = CGPoint(x: r.minX, y: r.maxY)
        var path = Path()
        path.move(to: CGPoint(x: r.minX, y: r.midY))
        path.addArc(tangent1End: top, tangent2End: tip, radius: radius)
        path.addArc(tangent1End: tip, tangent2End: bottom, radius: radius)
        path.addArc(tangent1End: bottom, tangent2End: top, radius: radius)
        path.closeSubpath()
        return path
    }
}

/// Scanline's wordmark: heavy name, lighter "TV".
struct BrandWordmark: View {
    var size: CGFloat = 28

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: size * 0.24) {
            Text("Scanline")
                .font(.system(size: size, weight: .heavy))
                .kerning(-size * 0.02)
                .foregroundStyle(.white)
            Text("TV")
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(Theme.textSecondary)
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Scanline TV")
    }
}

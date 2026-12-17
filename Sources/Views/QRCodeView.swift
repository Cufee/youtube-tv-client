import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Crisp, dependency-free QR code for tvOS, rendered with Core Image's `CIQRCodeGenerator`.
/// Modules are scaled by an integer factor with nearest-neighbor sampling and drawn with
/// interpolation disabled, then placed on a white rounded card that provides the quiet zone.
struct QRCodeView: View {
    let payload: String
    var size: CGFloat = 280

    var body: some View {
        Group {
            if let image = Self.makeImage(for: payload) {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "qrcode")
                    .font(.system(size: size * 0.4))
                    .foregroundStyle(.black.opacity(0.4))
            }
        }
        .frame(width: size, height: size)
        .padding(size * 0.08)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .accessibilityLabel("QR code for \(payload)")
    }

    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    /// Black-on-white QR image whose side is the module count times `scale` pixels.
    static func makeImage(for payload: String, scale: Int = 12) -> CGImage? {
        guard !payload.isEmpty, scale > 0 else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
        return context.createCGImage(scaled, from: scaled.extent.integral)
    }
}

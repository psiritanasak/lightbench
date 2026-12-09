import CoreGraphics
import Foundation
import ImageIO

/// Whether the running OS can WRITE AVIF through ImageIO. macOS 14 (the deployment target) cannot; newer systems can (checked on
/// macOS 27 with a real write, IMPROVEMENTS.md D109). The Export sheet offers AVIF only when this is true, so the answer is a
/// real round trip (a tiny image is encoded and decoded again), not just "the type is listed". Computed once per launch.
enum AVIFSupport {
    static let typeIdentifier = "public.avif"

    /// The system encoder REFUSES quality 1.0 (measured on macOS 27 at 32 x 32, 400 x 300 and 2000 x 1500: every size fails at exactly
    /// 1.0, while 0.1 ... 0.999 encode), so the writer clamps to this. 0.98 (not 0.99) because at 0.99 and above the encoder changed
    /// behaviour in the same measurement (a much smaller file than 0.98 for the same picture), which has not been examined.
    static let maximumQuality: CGFloat = 0.98

    /// The answer for this machine.
    static let isWritable: Bool = probe()

    /// `identifiers` / `roundTrip` are injectable so tests can force every outcome without depending on the OS.
    static func probe(
        identifiers: [String] = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [],
        roundTrip: () -> Bool = { realRoundTrip() }
    ) -> Bool {
        guard identifiers.contains(typeIdentifier) else { return false }
        return roundTrip()
    }

    /// Encodes a 64 x 64 image to AVIF in memory and decodes it again.
    static func realRoundTrip() -> Bool {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        context.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        guard let image = context.makeImage() else { return false }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, typeIdentifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let back = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        return back.width == 64 && back.height == 64
    }
}

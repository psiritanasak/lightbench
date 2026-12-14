import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Whether this machine can WRITE a 10-bit HDR HEIC. `CIContext.heif10Representation` compiles against the macOS 14 deployment target
/// but was only ever run on macOS 27 (`HDRProbeTests`), so the answer is a real round trip like `AVIFSupport`'s: a tiny ramp is encoded
/// as PQ and decoded again, and the file must read back 10 bits deep with an ITU-R 2100 transfer. Computed once per launch.
enum HDRExportSupport {
    /// The answer for this machine.
    static let isWritable: Bool = probe()

    /// `roundTrip` is injectable so tests can force every outcome without depending on the OS.
    static func probe(roundTrip: () -> Bool = { realRoundTrip() }) -> Bool { roundTrip() }

    static func realRoundTrip() -> Bool {
        guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB), let pq = ExportDynamicRange.hdrPQ.cgColorSpace else { return false }
        let width = 32, height = 8
        var pixels = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let v = 4 * Float(x) / Float(width - 1), i = (y * width + x) * 4
            pixels[i] = v; pixels[i + 1] = v; pixels[i + 2] = v
        } }
        let image = CIImage(
            bitmapData: Data(bytes: pixels, count: pixels.count * 4), bytesPerRow: width * 16,
            size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
        let context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAh])
        guard let data = try? context.heif10Representation(of: image, colorSpace: pq, options: [:]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let depth = properties[kCGImagePropertyDepth] as? Int, depth == 10,
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = decoded.colorSpace else { return false }
        return CGColorSpaceUsesITUR_2100TF(space)
    }
}

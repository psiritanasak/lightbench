import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Whether this machine can WRITE a 10-bit HDR HEIC. `CIContext.heif10Representation` compiles against the macOS 14 deployment target
/// but was only ever measured on macOS 27 (`HDRProbeTests`, `HDRExportProbeTests`), so the answer is a real round trip like `AVIFSupport`'s:
/// for PQ and for HLG a flat linear 1.0 image is encoded and decoded again, and the file must read back 10 bits deep with the matching
/// transfer function (`CGColorSpaceIsPQBased` / `IsHLGBased`) AND SDR white must land where macOS 27 puts it: PQ code 0.5806 (202.9 nits),
/// HLG code 0.7498 (75%), each within `codeTolerance`. An older OS that maps 1.0 elsewhere would make `ExportDynamicRange.referenceWhiteScale`
/// (1) wrong, so it reports "not writable" and the option is hidden. Computed once per launch; a real encode, so callers warm it up off the
/// main thread (`ExportModel.init`) and read it only when the format is HEIC.
enum HDRExportSupport {
    /// The answer for this machine.
    static let isWritable: Bool = probe()

    /// How far (in code value, 0...1) white may sit from its macOS 27 placement. A by-eye bound: the measured run-to-run difference is
    /// below 0.001, and 0.02 is about 20 ten-bit codes.
    static let codeTolerance: Float = 0.02
    static let expectedPQWhiteCode: Float = 0.5806
    static let expectedHLGWhiteCode: Float = 0.7498

    /// `roundTrip` is injectable so tests can force every outcome without depending on the OS.
    static func probe(roundTrip: () -> Bool = { realRoundTrip() }) -> Bool { roundTrip() }

    /// `expectedPQ` / `expectedHLG` / `tolerance` are parameters so a test can show the white-placement check really rejects.
    static func realRoundTrip(expectedPQ: Float = expectedPQWhiteCode, expectedHLG: Float = expectedHLGWhiteCode, tolerance: Float = codeTolerance) -> Bool {
        guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return false }
        let context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAh])
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1, colorSpace: linear) ?? .white).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        for (range, isRightTransfer, expected) in [
            (ExportDynamicRange.hdrPQ, { (space: CGColorSpace) in CGColorSpaceIsPQBased(space) }, expectedPQ),
            (ExportDynamicRange.hdrHLG, { (space: CGColorSpace) in CGColorSpaceIsHLGBased(space) }, expectedHLG),
        ] {
            guard let space = range.cgColorSpace,
                  let data = try? context.heif10Representation(of: white, colorSpace: space, options: [:]),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let depth = properties[kCGImagePropertyDepth] as? Int, depth == 10,
                  let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let decodedSpace = decoded.colorSpace,
                  CGColorSpaceUsesITUR_2100TF(decodedSpace), isRightTransfer(decodedSpace) else { return false }
            var pixel = [Float](repeating: 0, count: 4)
            let image = CIImage(cgImage: decoded)
            context.render(image, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: image.extent.midX, y: image.extent.midY, width: 1, height: 1),
                           format: .RGBAf, colorSpace: space)
            guard abs(pixel[0] - expected) <= tolerance else { return false }
        }
        return true
    }
}

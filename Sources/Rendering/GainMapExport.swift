import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import os

/// "HDR gain map (SDR compatible)": the ordinary 8-bit SDR file plus an ISO 21496-1 gain map (an auxiliary image holding, per pixel, how
/// much brighter the HDR rendition is). SDR readers ignore it and show the normal picture; HDR-aware ones (Photos, Quick Look) apply it up
/// to the display's headroom.
///
/// How (SPIKE, `GainMapProbeTests`, macOS 27, 2026-12-18; PROBE GM / GM2 lines): `CIContext.heifRepresentation` / `jpegRepresentation` with
/// `CIImageRepresentationOption.hdrImage` (macOS 15+) computes the gain map itself from the ratio of the HDR image to the SDR image handed
/// in as the primary, and writes it as `kCGImageAuxiliaryDataTypeISOGainMap` (NOT the older `HDRGainMap` type, which read back as absent) with
/// Apple's `HDRToneMap` metadata. Nothing is computed here: the headroom comes from the HDR image's own content (a `contentHeadroom` of 4
/// gave AlternateHeadroom 2.0 stops, no property gave 1.585 = log2(3.0) for a 3.0 highlight; both recovered the highlight at full headroom
/// to within 0.07% at headroom 4 (2.998 for 3.0; HEIC only: JPEG recovery was not measured in the spike, the probe and
/// `GainMapExportTests` check both formats), and at headroom 1 to 1.0000004). The gain map is the SAME size as the image (256x192 for a
/// 256x192 image) and 8-bit (luminance by default). The base image read back BIT-IDENTICAL to the plain SDR export (max difference 0 of 255;
/// the spike's SDR base was a `CIColorClamp`, not the production flatten; `testWriteThroughPhotoExporter...` repeats it with the real writer).
/// `contentHeadroom` is not set because its setter is macOS 26+ only.
///
/// The HDR rendition is `hdrRendition`: `ExportDynamicRange.prepared` of the image already flattened ONCE in the output-encoded space (the same
/// flatten as the SDR primary; `prepared`'s own flatten then has nothing to do; negatives clamped in BT.2020, hue-preserving cap at
/// the user's HDR ceiling, 4.0 times SDR white by default, the same ceiling the 10-bit PQ/HLG export uses), blended with the SDR picture's own output-gamut-clipped
/// colour by `GainMapGate.cikernel` so that a colour that is merely outside the output gamut (largest BT.2020 channel below SDR white) gets gain 1. The primary is exactly what the plain SDR
/// export would have written, so the SDR path (`ExportDynamicRange.sdr`) is untouched and a gain-map file's base looks like it.
enum GainMapExport {
    /// The formats a gain map can be added to (both written and read back in the spike).
    static let supportedFormats: [ExportFormat] = [.heic, .jpeg]

    /// The encoded file, or nil when the OS cannot (macOS 14) or the encoder fails. `context` must use the extended-linear working space.
    static func encode(_ image: CIImage, format: ExportFormat, quality: CGFloat, outputColorSpace: CGColorSpace, context: CIContext,
                       ceiling: Float = ExportDynamicRange.headroomCeiling) -> Data? {
        guard #available(macOS 15, *), supportedFormats.contains(format) else { return nil }
        guard !image.extent.isInfinite else { return nil }
        // ONE flatten for both renditions (the SDR rule: over black on the OUTPUT-ENCODED values, so a 50% red is (126) as in the plain
        // export). The HDR image is made from that flattened image, so a partly transparent edge has the same colour in both and the gain
        // there is 1. (`prepared` flattens in linear light, which gave 187 vs 126 for that red and a gain above 1 on every anti-aliased edge.)
        let sdr = PhotoExporter.flattenedOverBlack(image, outputColorSpace: outputColorSpace).settingProperties(image.properties)
        let hdr = hdrRendition(sdr: sdr, outputColorSpace: outputColorSpace, ceiling: ceiling)
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let options: [CIImageRepresentationOption: Any] = [key: quality, .hdrImage: hdr]
        switch format {
        case .heic: return try? context.heifRepresentation(of: sdr, format: .RGBA8, colorSpace: outputColorSpace, options: options)
        case .jpeg: return try? context.jpegRepresentation(of: sdr, colorSpace: outputColorSpace, options: options)
        case .png, .tiff, .avif, .webp: return nil
        }
    }

    /// Largest linear BT.2020 channel at which the HDR rendition starts to differ from the SDR picture, and the width of the smoothstep to the
    /// full HDR value. BY-EYE conventions.
    static let highlightStart: Float = 1.0
    static let highlightRamp: Float = 0.1

    /// The HDR image handed to the encoder: `ExportDynamicRange.prepared(sdr, ceiling:)` (hue-preserving cap at the chosen ceiling, 4.0 by default) where the pixel's largest linear
    /// BT.2020 channel is above SDR white, and the SDR picture's own colour (clipped per channel to the OUTPUT gamut, as the 8-bit file stores
    /// it) where it is not, blended by w = smoothstep(`highlightStart`, `highlightStart + highlightRamp`, max BT.2020 channel). Without the
    /// gate a saturated colour outside the output gamut but far below white (Display P3 red (1, 0, 0.2) written as sRGB: linear (1.225, -0.042,
    /// 0.2)) kept its out-of-range channel in the HDR image while the file clips it: gain 1.225 on a picture with no highlight, applied to
    /// every channel. BT.2020 (not luminance, not the output gamut) so a saturated bright colour such as (3, 0.2, 0.2) keeps its boost.
    /// Colours outside BT.2020 itself can still leak a gain (rare). Side effect: a bright saturated colour that stays inside BT.2020 with its
    /// largest channel below 1, e.g. linear sRGB (1.3, 0.2, 0.2) (BT.2020 red about 0.89), gets gain 1 too: a P3 red and an over-exposed sRGB red
    /// are the same numbers in the working space, so this is inherent. Falls back to `prepared` alone (LOUD: error log + `assertionFailure` in a
    /// debug build, the `HDRPrepare` pattern; the export still succeeds, with the old gain on out-of-gamut colours) when the kernel or a conversion fails.
    static func hdrRendition(sdr: CIImage, outputColorSpace: CGColorSpace, ceiling: Float = ExportDynamicRange.headroomCeiling) -> CIImage {
        let hdr = ExportDynamicRange.prepared(sdr, ceiling: ceiling)
        let extent = sdr.extent
        if extent.isInfinite { return hdr }
        guard let kernel = gateKernel, let rec2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020),
              let in2020 = sdr.matchedFromWorkingSpace(to: rec2020), let encoded = sdr.matchedFromWorkingSpace(to: outputColorSpace) else { return gateFailed(hdr) }
        let clipped = encoded.applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
        ])
        guard let sdrLinear = clipped.matchedToWorkingSpace(from: outputColorSpace),
              let out = kernel.apply(extent: extent, arguments: [hdr, sdrLinear, in2020, highlightStart, highlightRamp]) else { return gateFailed(hdr) }
        return out.cropped(to: extent).settingProperties(sdr.properties)
    }

    private static func gateFailed(_ hdr: CIImage) -> CIImage {
        Logger(subsystem: "com.photoapp.PhotoApp", category: "HDRExport").error("GainMapGate.cikernel failed to load or apply: gain-map export falls back to the ungated HDR image")
        if !suppressGateFailureAssertion { assertionFailure("GainMapGate.cikernel failed") }
        return hdr
    }

    /// Test hook: whether the fallback trips `assertionFailure` (a test of the fallback sets it).
    nonisolated(unsafe) static var suppressGateFailureAssertion = false

    /// Test hook: nil simulates a missing kernel (falls back to `prepared`).
    nonisolated(unsafe) static var gateKernel: CIColorKernel? = {
        guard let url = Bundle.main.url(forResource: "GainMapGate", withExtension: "cikernel"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return CIColorKernel(source: source)
    }()

    /// Writes the file; throws `encoderFailed` (naming the photo, not the temp file).
    static func write(_ image: CIImage, format: ExportFormat, quality: CGFloat, outputColorSpace: CGColorSpace, to url: URL, pathForError: String,
                      ceiling: Float = ExportDynamicRange.headroomCeiling) throws {
        guard let data = encode(image, format: format, quality: quality, outputColorSpace: outputColorSpace, context: PhotoExporter.context, ceiling: ceiling), !data.isEmpty else {
            throw PhotoExportError.encoderFailed(pathForError, format)
        }
        try data.write(to: url, options: .atomic)
    }

    /// Whether `data` carries a decodable ISO gain map (auxiliary data present with pixel size and tone-map metadata).
    @available(macOS 15, *)
    static func gainMapSize(in data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [CFString: Any],
              info[kCGImageAuxiliaryDataInfoMetadata] != nil,
              let description = info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any],
              let width = description["Width"] as? Int, let height = description["Height"] as? Int, width > 0, height > 0
        else { return nil }
        return (width, height)
    }
}

/// Whether THIS machine can write a gain-map HEIC / JPEG: a REAL round trip (like `AVIFSupport` / `HDRExportSupport`), per format, cached.
/// A synthetic image (grey gradient 0...0.8 with a 3.0 patch) is encoded with a gain map and read back: the gain map must be present and
/// the full image size, the base image must equal the plain SDR encode within `baseTolerance` codes (measured 0 on macOS 27), and applying
/// the gain map at headroom 1 must give back SDR white (within `sdrWhiteTolerance`) while at headroom 4 it must recover the 3.0 patch within
/// `highlightTolerance` (relative; measured 0.07% for HEIC in the spike). The three tolerances are BY-EYE, GENEROUS bounds, not measured limits. macOS 14 has no `hdrImage` option, so the answer there is false and the choice is hidden.
enum GainMapSupport {
    /// By-eye, generous (measured base difference: 0).
    static let baseTolerance = 2
    static let sdrWhiteTolerance: Float = 0.02
    static let highlightTolerance: Float = 0.15

    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [ExportFormat: Bool] = [:]

    /// The answer once something has computed it, nil before: never runs the probe, so a view body can read it without blocking.
    static func knownAnswer(for format: ExportFormat) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        return answers[format]
    }

    /// Runs the real round trip the first time (a small encode; callers warm it off the main thread, `ExportModel.init`) and caches it.
    static func isWritable(for format: ExportFormat) -> Bool {
        if let known = knownAnswer(for: format) { return known }
        let answer = probe(format)
        lock.lock(); answers[format] = answer; lock.unlock()
        return answer
    }

    /// `roundTrip` is injectable so tests can force every outcome.
    static func probe(_ format: ExportFormat, roundTrip: (ExportFormat) -> Bool = { realRoundTrip($0) }) -> Bool {
        GainMapExport.supportedFormats.contains(format) && roundTrip(format)
    }

    static func realRoundTrip(_ format: ExportFormat, baseTolerance: Int = baseTolerance, highlightTolerance: Float = highlightTolerance) -> Bool {
        guard #available(macOS 15, *), let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        let context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAh])
        let width = 64, height = 48
        var pixels = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let v: Float = (x >= 48 && y < 16) ? 3.0 : 0.8 * Float(x) / Float(width - 1)
            let i = (y * width + x) * 4
            pixels[i] = v; pixels[i + 1] = v; pixels[i + 2] = v
        } }
        let image = CIImage(bitmapData: Data(bytes: pixels, count: pixels.count * 4), bytesPerRow: width * 16,
                            size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let sdr = PhotoExporter.flattenedOverBlack(image, outputColorSpace: sRGB)
        let plain: Data?
        switch format {
        case .heic: plain = try? context.heifRepresentation(of: sdr, format: .RGBA8, colorSpace: sRGB, options: [key: 0.9])
        case .jpeg: plain = try? context.jpegRepresentation(of: sdr, colorSpace: sRGB, options: [key: 0.9])
        case .png, .tiff, .avif, .webp: plain = nil
        }
        guard let plain, let withMap = GainMapExport.encode(image, format: format, quality: 0.9, outputColorSpace: sRGB, context: context),
              let size = GainMapExport.gainMapSize(in: withMap), size.width == width, size.height == height,
              let a = decode(plain, width: width, height: height, space: sRGB), let b = decode(withMap, width: width, height: height, space: sRGB),
              zip(a, b).allSatisfy({ abs(Int($0) - Int($1)) <= baseTolerance }),
              let base = CIImage(data: withMap), let gain = CIImage(data: withMap, options: [.auxiliaryHDRGainMap: true])
        else { return false }
        func sample(headroom: Float, x: Int, y: Int) -> Float {
            var p = [Float](repeating: 0, count: 4)
            context.render(base.applyingGainMap(gain, headroom: headroom), toBitmap: &p, rowBytes: 16,
                           bounds: CGRect(x: x, y: height - 1 - y, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
            return p[0]
        }
        let sdrWhite = sample(headroom: 1, x: 56, y: 4)
        let recovered = sample(headroom: 4, x: 56, y: 4)
        return abs(sdrWhite - 1) <= sdrWhiteTolerance && abs(recovered - 3) <= 3 * highlightTolerance
    }

    private static func decode(_ data: Data, width: Int, height: Int, space: CGColorSpace) -> [UInt8]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        let ok: Bool = out.withUnsafeMutableBytes { raw in
            guard let c = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? out : nil
    }
}

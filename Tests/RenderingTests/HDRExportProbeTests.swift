import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

/// PERMANENT probes behind the HDR export design (batch 1 of the HDR export slice). Every test PRINTS its findings with a `PROBE`
/// prefix and asserts only what holds on any machine; the numbers in `ExportDynamicRange`'s doc comments come from these lines.
final class HDRExportProbeTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!
    private let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG)!
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    private lazy var ctx = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAh])

    private func constant(_ v: CGFloat, size: Int = 32) -> CIImage {
        CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: linear)!).cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
    }

    /// SMPTE ST 2084 EOTF: PQ code (0...1) to absolute nits.
    private func pqNits(_ e: Double) -> Double {
        let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
        let p = pow(max(e, 0), 1 / m2)
        return 10000 * pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
    }

    private func decode(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }

    /// The decoded centre pixel: (code values in the file's own encoding, linear extended sRGB).
    private func centre(_ cg: CGImage, encodedIn space: CGColorSpace) -> (code: Float, lin: Float) {
        let ci = CIImage(cgImage: cg)
        var a = [Float](repeating: 0, count: 4), b = [Float](repeating: 0, count: 4)
        let r = CGRect(x: ci.extent.midX, y: ci.extent.midY, width: 1, height: 1)
        ctx.render(ci, toBitmap: &a, rowBytes: 16, bounds: r, format: .RGBAf, colorSpace: space)
        ctx.render(ci, toBitmap: &b, rowBytes: 16, bounds: r, format: .RGBAf, colorSpace: linear)
        return (a[0], b[0])
    }

    private func linearValue(_ image: CIImage, x: CGFloat, y: CGFloat = 4) -> Float {
        var px = [Float](repeating: 0, count: 4)
        ctx.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
        return px[0]
    }

    // MARK: 1 where does linear 1.0 land
    func testProbeWhiteAndMidGreyPlacement() throws {
        for (name, space) in [("PQ", pq), ("HLG", hlg)] {
            for v: CGFloat in [0.18, 1.0, 2.0, 4.0] {
                let data = try ctx.heif10Representation(of: constant(v), colorSpace: space, options: [:])
                let cg = try XCTUnwrap(decode(data))
                let c = centre(cg, encodedIn: space)
                let nits = name == "PQ" ? String(format: "%.1f nits", pqNits(Double(c.code))) : "n/a"
                print("PROBE W \(name) linear \(v) -> decoded code \(c.code) (10-bit \(c.code * 1023)), decoded linear \(c.lin), \(nits)")
            }
        }
    }

    // MARK: 2 quality + 3 properties
    private func noisy(width: Int = 512, height: Int = 384) -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for i in 0..<(width * height) {
            let base = 0.5 * Float(i % width) / Float(width) * 4
            let v = max(0, base + Float.random(in: -0.3...0.3))
            px[i * 4] = v; px[i * 4 + 1] = v * 0.9; px[i * 4 + 2] = v * 0.8
        }
        return CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
    }

    func testProbeQualityKeyIsHonoured() throws {
        let img = noisy()
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        var sizes: [CGFloat: Int] = [:]
        for q: CGFloat in [0.2, 0.6, 0.95] {
            sizes[q] = try ctx.heif10Representation(of: img, colorSpace: pq, options: [key: q]).count
        }
        let none = try ctx.heif10Representation(of: img, colorSpace: pq, options: [:]).count
        print("PROBE Q heif10 PQ bytes at quality 0.2/0.6/0.95 = \(sizes[0.2] ?? 0)/\(sizes[0.6] ?? 0)/\(sizes[0.95] ?? 0), no option = \(none)")
        XCTAssertGreaterThan(sizes[0.2] ?? 0, 0)
    }

    private func tagged(_ image: CIImage) -> CIImage {
        image.settingProperties([
            kCGImagePropertyTIFFDictionary as String: [kCGImagePropertyTIFFMake as String: "TestMake"],
            kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifDateTimeOriginal as String: "2024:05:06 07:08:09"],
            kCGImagePropertyGPSDictionary as String: [kCGImagePropertyGPSLatitude as String: 13.7, kCGImagePropertyGPSLatitudeRef as String: "N",
                                                      kCGImagePropertyGPSLongitude as String: 100.5, kCGImagePropertyGPSLongitudeRef as String: "E"],
            kCGImagePropertyIPTCDictionary as String: [kCGImagePropertyIPTCCaptionAbstract as String: "a caption", kCGImagePropertyIPTCKeywords as String: ["alpha", "beta"]],
        ])
    }

    private func summary(_ data: Data) -> String {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else { return "unreadable" }
        let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let gps = props[kCGImagePropertyGPSDictionary as String] as? [String: Any]
        let iptc = props[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
        var xmp: [String] = []
        if let md = CGImageSourceCopyMetadataAtIndex(src, 0, nil), let tag = CGImageMetadataCopyTagWithPath(md, nil, "dc:subject" as CFString),
           let values = CGImageMetadataTagCopyValue(tag) as? [CGImageMetadataTag] {
            xmp = values.compactMap { CGImageMetadataTagCopyValue($0) as? String }
        }
        return "TIFF.Make=\(tiff?[kCGImagePropertyTIFFMake as String] ?? "nil") EXIF.DateTimeOriginal=\(exif?[kCGImagePropertyExifDateTimeOriginal as String] ?? "nil") GPS.Lat=\(gps?[kCGImagePropertyGPSLatitude as String] ?? "nil") IPTC.caption=\(iptc?[kCGImagePropertyIPTCCaptionAbstract as String] ?? "nil") IPTC.keywords=\((iptc?[kCGImagePropertyIPTCKeywords as String] as? [String])?.joined(separator: ",") ?? "nil") XMP.dc:subject=\(xmp)"
    }

    func testProbePropertiesSurviveIntoTenBitHEIC() throws {
        let img = tagged(constant(0.5, size: 64))
        let ten = try ctx.heif10Representation(of: img, colorSpace: pq, options: [:])
        let eight = try XCTUnwrap(ctx.heifRepresentation(of: img, format: .RGBA8, colorSpace: srgb, options: [:]))
        print("PROBE P 10-bit PQ HEIC: \(summary(ten))")
        print("PROBE P 8-bit sRGB HEIC: \(summary(eight))")
        XCTAssertGreaterThan(ten.count, 0)
    }

    // MARK: 4 sharpening and watermark above 1.0
    func testProbeSharpenAboveOne() throws {
        let left = constant(3.0, size: 64), right = constant(1.5, size: 64).transformed(by: CGAffineTransform(translationX: 64, y: 0))
        let both = right.composited(over: left)
        for s in [ExportSharpening.screen, .print] {
            let out = OutputSharpen.apply(s, to: both)
            print("PROBE SH \(s) flat 3.0 patch (x=10) -> \(linearValue(out, x: 10)), flat 1.5 patch (x=120) -> \(linearValue(out, x: 120)), bright side of the edge (x=62) -> \(linearValue(out, x: 62)), dark side (x=65) -> \(linearValue(out, x: 65))")
        }
        // A sub-pixel radius does nothing at 64 px, so repeat at a size where the radius is a few pixels (1600 px: print radius 3.0 px, screen 1.9 px).
        let bigL = constant(3.0, size: 1600), bigR = constant(1.5, size: 1600).transformed(by: CGAffineTransform(translationX: 1600, y: 0))
        let big = bigR.composited(over: bigL).cropped(to: CGRect(x: 0, y: 0, width: 3200, height: 1600)).cropped(to: CGRect(x: 800, y: 0, width: 1600, height: 1600))
        let bigOut = OutputSharpen.apply(.print, to: big)
        var edge = (0..<8).map { linearValue(bigOut, x: CGFloat(1593 + $0), y: 800) }
        edge.append(linearValue(bigOut, x: 1000, y: 800)); edge.append(linearValue(bigOut, x: 2200, y: 800))
        print("PROBE SH print at 1600 px, edge 3.0|1.5 at x=1600, values x=1593...1600 then far-left (x=1000) and far-right (x=2200): \(edge)")
        let ramp = noisy(width: 128, height: 8)
        let out = OutputSharpen.apply(.screen, to: ramp)
        var maxIn: Float = 0, maxOut: Float = 0
        for x in 0..<128 { maxIn = max(maxIn, linearValue(ramp, x: CGFloat(x))); maxOut = max(maxOut, linearValue(out, x: CGFloat(x))) }
        print("PROBE SH noisy ramp: max in \(maxIn), max out \(maxOut)")
    }

    func testProbeWatermarkAboveOne() throws {
        var wm = ExportWatermark()
        wm.isEnabled = true
        wm.text = "HDR"
        wm.position = .bottomRight
        let out = WatermarkRenderer.apply(wm, to: constant(3.0, size: 400))
        var changed = 0, maxV: Float = 0, minV: Float = 99
        for x in stride(from: 0, to: 400, by: 8) { for y in stride(from: 0, to: 400, by: 8) {
            let v = linearValue(out, x: CGFloat(x), y: CGFloat(y))
            maxV = max(maxV, v); minV = min(minV, v)
            if abs(v - 3.0) > 0.01 { changed += 1 }
        } }
        print("PROBE WM flat 3.0 base: top-left (x=4,y=396) -> \(linearValue(out, x: 4, y: 396)), sampled min \(minV), max \(maxV), samples changed by the mark \(changed)/2500")
    }

    // MARK: 5 flatten
    func testProbeFlattenOverBlackKeepsHeadroom() throws {
        let opaque = constant(3.0)
        for (name, space) in [("PQ", pq), ("HLG", hlg), ("sRGB", srgb)] {
            let flat = PhotoExporter.flattenedOverBlack(opaque, outputColorSpace: space)
            print("PROBE F flattenedOverBlack(opaque 3.0, \(name)) -> \(linearValue(flat, x: 4, y: 4))")
        }
        let half = CIImage(color: CIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.5, colorSpace: linear)!).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        let direct = half.composited(over: CIImage(color: .black).cropped(to: half.extent)).settingAlphaOne(in: half.extent)
        print("PROBE F half-alpha white over black in the working space -> \(linearValue(direct, x: 4, y: 4)); via flattenedOverBlack PQ -> \(linearValue(PhotoExporter.flattenedOverBlack(half, outputColorSpace: pq), x: 4, y: 4)); sRGB -> \(linearValue(PhotoExporter.flattenedOverBlack(half, outputColorSpace: srgb), x: 4, y: 4))")
    }

    // MARK: 6 negative components (wide-gamut colours) through the encoder
    func testProbeNegativeComponentsThroughTheEncoder() throws {
        let p3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let rec2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
        func patch(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CIImage {
            CIImage(color: CIColor(red: r, green: g, blue: b, colorSpace: p3)!).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        func rgb2020(_ image: CIImage) -> [Float] {
            var px = [Float](repeating: 0, count: 4)
            ctx.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 16, y: 16, width: 1, height: 1), format: .RGBAf, colorSpace: rec2020)
            return Array(px[0..<3])
        }
        func workingRGB(_ image: CIImage) -> [Float] {
            var px = [Float](repeating: 0, count: 4)
            ctx.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 16, y: 16, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
            return Array(px[0..<3])
        }
        func fmt(_ v: [Float]) -> String { v.map { String(format: "%.4f", $0) }.joined(separator: ", ") }
        for (name, rgb) in [("P3 red", (1.0, 0.0, 0.0)), ("P3 green", (0.0, 1.0, 0.0)), ("P3 blue", (0.0, 0.0, 1.0))] as [(String, (CGFloat, CGFloat, CGFloat))] {
            let src = patch(rgb.0, rgb.1, rgb.2)
            let truth = rgb2020(src)
            let working = workingRGB(src)
            // A: unclamped, handed to the encoder as is.
            let a = rgb2020(CIImage(cgImage: try XCTUnwrap(decode(try ctx.heif10Representation(of: src, colorSpace: pq, options: [:])))))
            // B: negatives clamped to 0 in the extended-linear sRGB working space (the first version).
            let clampedWorking = src.applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 100, y: 100, z: 100, w: 1)])
            let b = rgb2020(CIImage(cgImage: try XCTUnwrap(decode(try ctx.heif10Representation(of: clampedWorking, colorSpace: pq, options: [:])))))
            // C: converted to linear BT.2020 first, clamped to 0 THERE, converted back to the working space for the encoder.
            let in2020 = try XCTUnwrap(src.matchedFromWorkingSpace(to: rec2020))
            let clamped2020 = in2020.applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 100, y: 100, z: 100, w: 1)])
            let back = try XCTUnwrap(clamped2020.matchedToWorkingSpace(from: rec2020))
            let c = rgb2020(CIImage(cgImage: try XCTUnwrap(decode(try ctx.heif10Representation(of: back, colorSpace: pq, options: [:])))))
            print("PROBE N \(name): working sRGB values \(fmt(working)); true linear BT.2020 \(fmt(truth)); decoded after A (no clamp) \(fmt(a)); B (clamp in sRGB working space) \(fmt(b)); C (clamp in BT.2020) \(fmt(c))")
        }
    }
}

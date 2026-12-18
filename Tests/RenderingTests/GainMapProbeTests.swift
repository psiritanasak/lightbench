import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

/// PERMANENT spike probe for gain-map (Adaptive HDR) export. PRINTS `PROBE GM` lines; asserts only what holds anywhere.
final class GainMapProbeTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Gradient 0...1 left to right with a bright patch (linear 3.0) in the top-right.
    static func syntheticHDR(width: Int = 256, height: Int = 192, space: CGColorSpace) -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            var v = 0.8 * Float(x) / Float(width - 1)
            if x > width * 3 / 4 && y < height / 3 { v = 3.0 }
            let i = (y * width + x) * 4
            px[i] = v; px[i + 1] = v * 0.9; px[i + 2] = v * 0.8
        } }
        return CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: width * 16,
                       size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: space)
    }

    func testSpikeHDRImageOption() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let ctx = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAh])
        var hdr = Self.syntheticHDR(space: linear)
        if #available(macOS 26, *), ProcessInfo.processInfo.environment["GM_NOHEADROOM"] == nil { hdr = hdr.settingContentHeadroom(4.0) }
        print("PROBE GM contentHeadroom=\(hdr.contentHeadroom)")
        // SDR base = clamp to 0...1
        let sdr = hdr.applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
        let q = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let plain = try XCTUnwrap(try? ctx.heifRepresentation(of: sdr, format: .RGBA8, colorSpace: sRGB, options: [q: 0.8]))
        print("PROBE GM plain SDR HEIC bytes=\(plain.count)")
        for asRGB in [false, true] {
            var opts: [CIImageRepresentationOption: Any] = [q: 0.8, .hdrImage: hdr]
            if asRGB { opts[.hdrGainMapAsRGB] = true }
            do {
                let data = try XCTUnwrap(try ctx.heifRepresentation(of: sdr, format: .RGBA8, colorSpace: sRGB, options: opts))
                print("PROBE GM heif hdrImage asRGB=\(asRGB) bytes=\(data.count)")
                inspect(data, label: "heif asRGB=\(asRGB)")
            } catch { print("PROBE GM heif hdrImage asRGB=\(asRGB) THROWS \(error)") }
        }
        do {
            let data = try XCTUnwrap(try ctx.jpegRepresentation(of: sdr, colorSpace: sRGB, options: [q: 0.8, .hdrImage: hdr]))
            print("PROBE GM jpeg hdrImage bytes=\(data.count)")
            if let base = CIImage(data: data), let gain = CIImage(data: data, options: [.auxiliaryHDRGainMap: true]) {
                var p = [Float](repeating: 0, count: 4)
                ctx.render(base.applyingGainMap(gain, headroom: 4), toBitmap: &p, rowBytes: 16, bounds: CGRect(x: 240, y: 150, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
                print("PROBE GM jpeg recovered@headroom 4 highlight linear R=\(p[0]) (source 3.0)")
            }
            inspect(data, label: "jpeg")
        } catch { print("PROBE GM jpeg THROWS \(error)") }
    }

    @available(macOS 15, *)
    func inspect(_ data: Data, label: String) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { print("PROBE GM \(label): unreadable"); return }
        print("PROBE GM \(label) type=\(CGImageSourceGetType(src) as String? ?? "?")")
        for key in [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap] {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, key) as? [CFString: Any] {
                let desc = info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any] ?? [:]
                let meta = info[kCGImageAuxiliaryDataInfoMetadata]
                print("PROBE GM \(label) aux \(key as String): desc=\(desc) metadata=\(meta != nil)")
                if let m = meta {
                    let md = m as! CGImageMetadata
                    if let tags = CGImageMetadataCopyTags(md) as? [CGImageMetadataTag] {
                        for t in tags { print("PROBE GM   tag \(CGImageMetadataTagCopyNamespace(t) as String? ?? "")/\(CGImageMetadataTagCopyName(t) as String? ?? "") = \(String(describing: CGImageMetadataTagCopyValue(t)))") }
                    }
                }
            } else { print("PROBE GM \(label) aux \(key as String): none") }
        }
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            print("PROBE GM \(label) size=\(props[kCGImagePropertyPixelWidth] ?? "?")x\(props[kCGImagePropertyPixelHeight] ?? "?") depth=\(props[kCGImagePropertyDepth] ?? "?")")
        }
        let ctx = CIContext()
        if let hdrImg = CIImage(data: data, options: [.expandToHDR: true]) {
            print("PROBE GM \(label) expandToHDR headroom=\(hdrImg.contentHeadroom)")
        }
    }
}

extension GainMapProbeTests {
    /// Base-vs-plain equality and recovered highlight; headroom variants. PRINTS `PROBE GM2`.
    func testSpikeBaseAndRecovery() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let ctx = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAh])
        let q = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        for withHeadroom in [true, false] {
            var hdr = Self.syntheticHDR(width: 512, height: 384, space: linear)
            if withHeadroom, #available(macOS 26, *) { hdr = hdr.settingContentHeadroom(4.0) }
            let sdr = hdr.applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            let plain = try XCTUnwrap(try ctx.heifRepresentation(of: sdr, format: .RGBA8, colorSpace: sRGB, options: [q: 0.9]))
            let gm = try XCTUnwrap(try ctx.heifRepresentation(of: sdr, format: .RGBA8, colorSpace: sRGB, options: [q: 0.9, .hdrImage: hdr]))
            func px(_ d: Data) -> [UInt8] {
                let img = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(d as CFData, nil)!, 0, nil)!
                var out = [UInt8](repeating: 0, count: 512 * 384 * 4)
                let c = CGContext(data: &out, width: 512, height: 384, bitsPerComponent: 8, bytesPerRow: 2048, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                c.draw(img, in: CGRect(x: 0, y: 0, width: 512, height: 384)); return out
            }
            let a = px(plain), b = px(gm)
            let maxDiff = zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? -1
            print("PROBE GM2 headroomProp=\(withHeadroom) plainBytes=\(plain.count) gainMapBytes=\(gm.count) baseVsPlainMaxDiff=\(maxDiff)")
            let src = CGImageSourceCreateWithData(gm as CFData, nil)!
            let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [CFString: Any]
            if let md = info?[kCGImageAuxiliaryDataInfoMetadata] {
                for t in (CGImageMetadataCopyTags(md as! CGImageMetadata) as? [CGImageMetadataTag]) ?? [] where (CGImageMetadataTagCopyName(t) as String?) == "AlternateHeadroom" {
                    print("PROBE GM2 headroomProp=\(withHeadroom) AlternateHeadroom(log2)=\(String(describing: CGImageMetadataTagCopyValue(t)))")
                }
            }
            let base = try XCTUnwrap(CIImage(data: gm))
            let gain = try XCTUnwrap(CIImage(data: gm, options: [.auxiliaryHDRGainMap: true]))
            for h: Float in [1, 2, 4] {
                let rec = base.applyingGainMap(gain, headroom: h)
                var p = [Float](repeating: 0, count: 4)
                ctx.render(rec, toBitmap: &p, rowBytes: 16, bounds: CGRect(x: 480, y: 340, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
                print("PROBE GM2 headroomProp=\(withHeadroom) recovered@headroom \(h) highlight linear R=\(p[0]) (source 3.0)")
            }
        }
    }
}

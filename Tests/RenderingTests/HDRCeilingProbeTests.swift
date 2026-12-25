import CoreImage
import ImageIO
import XCTest
@testable import PhotoApp

/// MEASUREMENT for the HDR ceiling setting (plan 2026-12-25): how a ramp that peaks AT each candidate ceiling reads back from the 10-bit PQ and
/// HLG files, and whether the gain map still recovers a highlight at the candidate ceiling. The PROBE lines are printed, and the assertions only pin the facts the offered limits rest on (PQ and the gain map carry 8x; HLG clips from ~5.6x).
final class HDRCeilingProbeTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    private func ramp(peak: Float, width: Int = 256, height: Int = 16) -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let v = peak * Float(x) / Float(width - 1), i = (y * width + x) * 4
            px[i] = v; px[i + 1] = v; px[i + 2] = v
        } }
        return CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
    }

    private func readBack(_ data: Data, atX xs: [Int]) -> [Float] {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return [] }
        let ci = CIImage(cgImage: cg)
        return xs.map { x in
            var px = [Float](repeating: 0, count: 4)
            PhotoExporter.context.render(ci, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: ci.extent.minX + CGFloat(x), y: ci.extent.midY, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
            return px[0]
        }
    }

    func testPQAndHLGRampReadBackAtEachCandidateCeiling() throws {
        guard HDRExportSupport.isWritable else { throw XCTSkip("this machine cannot write a 10-bit HDR HEIC") }
        for ceiling: Float in [2, 2.83, 4, 5.66, 8, 16] {
            for (name, range) in [("PQ", ExportDynamicRange.hdrPQ), ("HLG", .hdrHLG)] {
                let prepared = ExportDynamicRange.prepared(ramp(peak: ceiling), ceiling: ceiling)
                let space = try XCTUnwrap(range.cgColorSpace)
                let data = try XCTUnwrap(try? PhotoExporter.context.heif10Representation(of: prepared, colorSpace: space, options: [:]))
                let v = readBack(data, atX: [255, 191, 127, 63])
                let want = [ceiling, ceiling * 0.75, ceiling * 0.5, ceiling * 0.25]
                let err = zip(v, want).map { abs($0 - $1) / $1 * 100 }
                if range == .hdrPQ, ceiling <= 8 { XCTAssertEqual(v[0], ceiling, accuracy: ceiling * 0.03, "PQ carries a ramp peaking at \(ceiling)") }
                if range == .hdrHLG, ceiling <= 4 { XCTAssertEqual(v[0], ceiling, accuracy: ceiling * 0.03, "HLG carries a ramp peaking at \(ceiling)") }
                if range == .hdrHLG, ceiling >= 5.6 { XCTAssertLessThan(v[0], ceiling * 0.92, "HLG clips a ramp peaking at \(ceiling): this is why it stops at +2 stops") }
                print("PROBE C \(name) ceiling \(ceiling): read \(v.map { String(format: "%.3f", $0) }) want \(want.map { String(format: "%.3f", $0) }) err% \(err.map { String(format: "%.2f", $0) })")
            }
        }
    }

    func testGainMapRecoveryAtEachCandidateCeiling() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain map needs macOS 15") }
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAh])
        for ceiling: Float in [2, 4, 8, 16] {
            for highlight: Float in [3, 6] {
                let width = 64, height = 48
                var pixels = [Float](repeating: 1, count: width * height * 4)
                for y in 0..<height { for x in 0..<width {
                    let v: Float = (x >= 48 && y < 16) ? highlight : 0.8 * Float(x) / Float(width - 1)
                    let i = (y * width + x) * 4
                    pixels[i] = v; pixels[i + 1] = v; pixels[i + 2] = v
                } }
                let image = CIImage(bitmapData: Data(bytes: pixels, count: pixels.count * 4), bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
                guard let data = GainMapExport.encode(image, format: .heic, quality: 0.9, outputColorSpace: sRGB, context: context, ceiling: ceiling),
                      let base = CIImage(data: data), let gain = CIImage(data: data, options: [.auxiliaryHDRGainMap: true]) else { print("PROBE C gain map ceiling \(ceiling) highlight \(highlight): encode/read FAILED"); continue }
                func sample(_ headroom: Float) -> Float {
                    var p = [Float](repeating: 0, count: 4)
                    context.render(base.applyingGainMap(gain, headroom: headroom), toBitmap: &p, rowBytes: 16, bounds: CGRect(x: 56, y: height - 1 - 4, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
                    return p[0]
                }
                let want = min(highlight, ceiling)
                if ceiling <= 8 { XCTAssertEqual(sample(ceiling), want, accuracy: want * 0.04, "gain map at ceiling \(ceiling), highlight \(highlight)") }
                print("PROBE C gain map ceiling \(ceiling) highlight \(highlight): want \(want) recovered at headroom=ceiling \(String(format: "%.3f", sample(ceiling))), at headroom 1 \(String(format: "%.3f", sample(1)))")
            }
        }
    }
}

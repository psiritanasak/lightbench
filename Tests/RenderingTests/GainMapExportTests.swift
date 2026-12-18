import CoreImage
import ImageIO
import XCTest
@testable import PhotoApp

/// Gain-map export (`GainMapExport`, `GainMapSupport`): the pure rules, the real encode on this machine, and the pins that keep the SDR path unchanged.
final class GainMapExportTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private func settings(_ format: ExportFormat, _ range: ExportDynamicRange = .sdr, kind: ExportKind = .rendered) -> ExportSettings {
        var s = ExportSettings(format: format); s.dynamicRange = range; s.kind = kind; return s
    }

    // MARK: pure rules

    func testSettingsPredicates() {
        XCTAssertTrue(settings(.heic, .gainMap).usesGainMap)
        XCTAssertTrue(settings(.jpeg, .gainMap).usesGainMap)
        for f in [ExportFormat.png, .tiff, .avif, .webp] { XCTAssertFalse(settings(f, .gainMap).usesGainMap, "\(f)") }
        XCTAssertFalse(settings(.heic, .gainMap, kind: .original).usesGainMap)
        XCTAssertFalse(settings(.heic, .gainMap).usesHDR, "the gain map is not the 10-bit file")
        XCTAssertFalse(ExportDynamicRange.gainMap.isHDR)
        XCTAssertNil(ExportDynamicRange.gainMap.cgColorSpace)
        XCTAssertFalse(settings(.heic, .sdr).usesGainMap)
        XCTAssertEqual(ExportSettings().dynamicRange, .sdr)
    }

    func testSizeLimitAndColourSpaceRules() {
        XCTAssertFalse(ExportSheetRules.sizeLimitAvailable(settings(.jpeg, .gainMap)))
        XCTAssertFalse(ExportSheetRules.sizeLimitAvailable(settings(.heic, .gainMap)))
        XCTAssertTrue(ExportSheetRules.sizeLimitAvailable(settings(.jpeg)))
        XCTAssertTrue(ExportSheetRules.colorSpacePickerVisible(settings(.jpeg, .gainMap)), "the SDR base keeps the chosen colour space")
        var s = settings(.jpeg, .gainMap); s.maxFileSizeKB = 500
        XCTAssertNil(s.sizeLimitBytes)
    }

    func testOptionsOnlyWhereProbesPass() {
        let all = ExportSheetRules.dynamicRangeOptions(settings(.heic), hdrWritable: true, gainMapWritable: { _ in true })
        XCTAssertEqual(all, [.sdr, .hdrPQ, .hdrHLG, .gainMap])
        XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(settings(.jpeg), hdrWritable: true, gainMapWritable: { _ in true }), [.sdr, .gainMap])
        XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(settings(.heic), hdrWritable: false, gainMapWritable: { _ in true }), [.sdr, .gainMap])
        XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(settings(.heic), hdrWritable: true, gainMapWritable: { _ in false }), [.sdr, .hdrPQ, .hdrHLG])
        XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(settings(.jpeg), hdrWritable: true, gainMapWritable: { $0 == .heic }), [.sdr], "per-format probe")
        for f in [ExportFormat.png, .tiff, .avif, .webp] {
            XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(settings(f), hdrWritable: true, gainMapWritable: { _ in true }), [.sdr], "\(f)")
        }
        XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(settings(.heic, kind: .original), hdrWritable: true, gainMapWritable: { _ in true }), [])
    }

    func testProbesAreLazy() {
        var hdrAsked = false, gainAsked = false
        _ = ExportSheetRules.dynamicRangeOptions(settings(.png), hdrWritable: { hdrAsked = true; return true }(), gainMapWritable: { _ in gainAsked = true; return true })
        XCTAssertFalse(hdrAsked); XCTAssertFalse(gainAsked)
        _ = ExportSheetRules.dynamicRangeOptions(settings(.jpeg), hdrWritable: { hdrAsked = true; return true }(), gainMapWritable: { _ in gainAsked = true; return true })
        XCTAssertFalse(hdrAsked, "JPEG never asks the 10-bit probe"); XCTAssertTrue(gainAsked)
    }

    func testResolvingGainMap() {
        XCTAssertEqual(settings(.heic, .gainMap).resolvingGainMap(writable: { _ in false }).dynamicRange, .sdr)
        XCTAssertEqual(settings(.heic, .gainMap).resolvingGainMap(writable: { _ in true }).dynamicRange, .gainMap)
        XCTAssertEqual(settings(.jpeg, .gainMap).resolvingGainMap(writable: { $0 == .heic }).dynamicRange, .sdr)
        var asked = false
        _ = settings(.heic, .sdr).resolvingGainMap(writable: { _ in asked = true; return true })
        XCTAssertFalse(asked, "an SDR export never runs the probe")
        XCTAssertEqual(settings(.heic, .hdrPQ).resolvingGainMap(writable: { _ in false }).dynamicRange, .hdrPQ, "PQ is the 10-bit probe's business")
    }

    func testStoredChoiceIsResetWhereUnsupported() throws {
        let defaults = UserDefaults(suiteName: "GainMapExportTests-\(UUID().uuidString)")!
        let store = ExportSettingsStore(defaults: defaults)
        store.save(settings(.jpeg, .gainMap))
        XCTAssertEqual(store.load(gainMapWritable: { _ in true }).dynamicRange, .gainMap)
        XCTAssertEqual(store.load(gainMapWritable: { _ in false }).dynamicRange, .sdr)
        store.save(settings(.png, .gainMap))
        XCTAssertEqual(store.load(gainMapWritable: { _ in true }).dynamicRange, .sdr, "not a gain-map format")
        store.save(settings(.heic, .hdrPQ))
        XCTAssertEqual(store.load(hdrWritable: true, gainMapWritable: { _ in false }).dynamicRange, .hdrPQ)
    }

    func testOldSettingsAndUnknownValuesReadSDR() throws {
        XCTAssertEqual(try JSONDecoder().decode(ExportSettings.self, from: Data(#"{"format":"jpeg"}"#.utf8)).dynamicRange, .sdr)
        let s = settings(.jpeg, .gainMap)
        XCTAssertEqual(try JSONDecoder().decode(ExportSettings.self, from: JSONEncoder().encode(s)).dynamicRange, .gainMap)
    }

    func testProbeInjection() {
        XCTAssertTrue(GainMapSupport.probe(.heic, roundTrip: { _ in true }))
        XCTAssertFalse(GainMapSupport.probe(.heic, roundTrip: { _ in false }))
        XCTAssertFalse(GainMapSupport.probe(.png, roundTrip: { _ in true }), "never for a format without support")
    }

    func testSourcePins() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let exporter = try String(contentsOf: root.appendingPathComponent("Sources/Rendering/PhotoExporter.swift"), encoding: .utf8)
        XCTAssertTrue(exporter.contains("if dynamicRange == .gainMap, GainMapExport.supportedFormats.contains(format) {"))
        let gain = try String(contentsOf: root.appendingPathComponent("Sources/Rendering/GainMapExport.swift"), encoding: .utf8)
        XCTAssertTrue(gain.contains("guard #available(macOS 15, *)"), "the hdrImage option is macOS 15+")
        XCTAssertFalse(gain.contains("settingContentHeadroom"), "macOS 26+ only")
        let model = try String(contentsOf: root.appendingPathComponent("Sources/UI/ExportModel.swift"), encoding: .utf8)
        XCTAssertTrue(model.contains(".resolvingGainMap(writable: gainMapProbe)"))
    }

    // MARK: real encode (this machine; macOS 15+)

    private func image(width: Int = 96, height: Int = 64, peak: Float, alpha: Float = 1) -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let v: Float = (x >= width * 3 / 4 && y < height / 3) ? peak : 0.8 * Float(x) / Float(width - 1)
            let i = (y * width + x) * 4
            let a: Float = x < width / 2 ? alpha : 1   // only the left half is partly transparent; the highlight patch stays opaque
            px[i] = v * a; px[i + 1] = v * 0.9 * a; px[i + 2] = v * 0.8 * a; px[i + 3] = a
        } }
        return CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
    }

    func testRealRoundTripForBothFormats() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        for format in GainMapExport.supportedFormats {
            let start = Date()
            let ok = GainMapSupport.realRoundTrip(format)
            print("PROBE GM3 real gain-map round trip \(format) = \(ok) in \(Date().timeIntervalSince(start)) s")
            XCTAssertTrue(ok, "\(format): macOS 15+ must pass on this machine")
            XCTAssertEqual(GainMapSupport.isWritable(for: format), ok)
        }
        XCTAssertFalse(GainMapSupport.realRoundTrip(.heic, baseTolerance: -1), "a tolerance nothing can meet must reject")
        XCTAssertFalse(GainMapSupport.realRoundTrip(.heic, highlightTolerance: -1), "a negative highlight tolerance must reject")
        XCTAssertFalse(GainMapSupport.realRoundTrip(.png))
    }

    /// Writes through the REAL `PhotoExporter.write`, and compares the gain-map file's base to the SDR file written by the same function.
    func testWriteThroughPhotoExporterKeepsTheSDRBaseAndAddsTheMap() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let img = image(peak: 3.0)
        for format in GainMapExport.supportedFormats {
            for space in ExportColorSpace.allCases {
                let plainURL = dir.appendingPathComponent("plain-\(space.rawValue).\(format.fileExtension)"), mapURL = dir.appendingPathComponent("map-\(space.rawValue).\(format.fileExtension)")
                try PhotoExporter.write(img, format: format, quality: 0.9, colorSpace: space, to: plainURL)
                try PhotoExporter.write(img, format: format, quality: 0.9, colorSpace: space, to: mapURL, dynamicRange: .gainMap)
                let plain = try Data(contentsOf: plainURL), map = try Data(contentsOf: mapURL)
                print("PROBE GM3 \(format) \(space) plain \(plain.count) B, with gain map \(map.count) B")
                XCTAssertNil(GainMapExport.gainMapSize(in: plain), "\(format) \(space): the SDR file has no gain map")
                let size = try XCTUnwrap(GainMapExport.gainMapSize(in: map), "\(format) \(space)")
                XCTAssertEqual(size.width, 96); XCTAssertEqual(size.height, 64)
                let a = try rgba(plain), b = try rgba(map)
                XCTAssertEqual(zip(a, b).map { abs(Int($0) - Int($1)) }.max(), 0, "\(format) \(space): base pixels equal the SDR export")
                // The opaque 3.0 patch (peak 3.0 in R) must come back at full headroom, in EVERY output colour space (a clamp above 1.0 in the
                // P3 / Adobe RGB conversion would leave the map at 1 everywhere while the sRGB-only probe still showed the option).
                let recovered = try recoveredPatch(map)
                print("PROBE GM3 \(format) \(space) recovered patch R at headroom 4 = \(recovered) (source 3.0)")
                XCTAssertEqual(recovered, 3.0, accuracy: 3.0 * GainMapSupport.highlightTolerance, "\(format) \(space): highlight recovery")
            }
        }
    }

    /// The patch's R (source 3.0) after applying the file's gain map at headroom 4, in the linear working space.
    @available(macOS 15, *)
    private func recoveredPatch(_ data: Data) throws -> Float {
        let base = try XCTUnwrap(CIImage(data: data)), gain = try XCTUnwrap(CIImage(data: data, options: [.auxiliaryHDRGainMap: true]))
        var p = [Float](repeating: 0, count: 4)
        PhotoExporter.context.render(base.applyingGainMap(gain, headroom: 4), toBitmap: &p, rowBytes: 16, bounds: CGRect(x: 84, y: 55, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
        return p[0]
    }

    func testPendingProbeKeepsARememberedGainMapOffered() {
        let remembered = settings(.jpeg, .gainMap)
        XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(remembered, hdrWritable: true, gainMapWritable: { _ in false }, gainMapProbeAnswered: false), [.sdr, .gainMap])
        XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(remembered, hdrWritable: true, gainMapWritable: { _ in false }, gainMapProbeAnswered: true), [.sdr], "answered and failing: gone")
        XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(settings(.jpeg), hdrWritable: true, gainMapWritable: { _ in true }, gainMapProbeAnswered: false), [.sdr], "nothing remembered: hidden until known")
        XCTAssertEqual(ExportSheetRules.dynamicRangeOptions(settings(.png, .gainMap), hdrWritable: true, gainMapWritable: { _ in true }, gainMapProbeAnswered: false), [.sdr])
    }

    /// A half-transparent edge: the SDR base flattens on encoded values, so the HDR image must match it there (gain ~ 1), not be brighter.
    func testSemiTransparentPixelsGetNoGain() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let img = image(peak: 3.0, alpha: 0.5)
        for format in GainMapExport.supportedFormats {
            let data = try XCTUnwrap(GainMapExport.encode(img, format: format, quality: 0.95, outputColorSpace: sRGB, context: PhotoExporter.context), "\(format)")
            let base = try XCTUnwrap(CIImage(data: data)), gain = try XCTUnwrap(CIImage(data: data, options: [.auxiliaryHDRGainMap: true]))
            // A mid-gradient pixel (x = 20 of 96, in the half-transparent left half): SDR value v. At full headroom it must stay within 5% of the base.
            func px(_ i: CIImage) -> Float {
                var p = [Float](repeating: 0, count: 4)
                PhotoExporter.context.render(i, toBitmap: &p, rowBytes: 16, bounds: CGRect(x: 20, y: 10, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
                return p[0]
            }
            let sdr = px(base), hdr = px(base.applyingGainMap(gain, headroom: 8))
            print("PROBE GM3 \(format) half-transparent mid pixel: SDR \(sdr), HDR at full headroom \(hdr)")
            XCTAssertGreaterThan(sdr, 0.01)
            XCTAssertEqual(hdr / sdr, 1, accuracy: 0.05, "\(format): gain on a half-transparent pixel")
        }
    }

    /// A photo with nothing above white still writes a valid file (recorded outcome printed).
    func testAnSDROnlyImageStillWrites() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let img = image(peak: 0.8)
        for format in GainMapExport.supportedFormats {
            let data = try XCTUnwrap(GainMapExport.encode(img, format: format, quality: 0.9, outputColorSpace: sRGB, context: PhotoExporter.context), "\(format)")
            print("PROBE GM3 \(format) SDR-only image: bytes \(data.count), gain map present = \(GainMapExport.gainMapSize(in: data) != nil)")
            XCTAssertNotNil(CGImageSourceCreateWithData(data as CFData, nil))
        }
    }

    func testEncodeRefusesUnsupportedFormats() {
        let img = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        XCTAssertNil(GainMapExport.encode(img, format: .png, quality: 0.9, outputColorSpace: sRGB, context: PhotoExporter.context))
    }

    private func rgba(_ data: Data) throws -> [UInt8] {
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil)), 0, nil))
        var out = [UInt8](repeating: 0, count: 96 * 64 * 4)
        let ok: Bool = out.withUnsafeMutableBytes { raw in
            guard let c = CGContext(data: raw.baseAddress, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 384, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 64)); return true
        }
        XCTAssertTrue(ok)
        return out
    }
}

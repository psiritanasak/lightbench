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

    // MARK: gamut / highlight gate (D123 follow-up; numbers measured 2026-12-24, HEIC and JPEG alike, macOS 27)

    /// Patches left to right (equal widths), each (r, g, b, alpha) in `source` (default: the linear working space).
    @available(macOS 15, *)
    private func patchImage(_ patches: [(Float, Float, Float, Float)], source: CGColorSpace? = nil) -> CIImage {
        let w = 96, h = 64
        var px = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let c = patches[min(x / (w / patches.count), patches.count - 1)]
            let i = (y * w + x) * 4
            px[i] = c.0 * c.3; px[i + 1] = c.1 * c.3; px[i + 2] = c.2 * c.3; px[i + 3] = c.3
        } }
        return CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: source ?? linear)
    }

    /// (base, base with the file's gain map applied at headroom 4) at the centre of patch `index`; the gain-map-less file returns base twice (gain 1).
    @available(macOS 15, *)
    private func readBack(_ img: CIImage, patches: Int, index: Int, format: ExportFormat, space: ExportColorSpace) throws -> (base: [Float], hdr: [Float]) {
        let data = try XCTUnwrap(GainMapExport.encode(img, format: format, quality: 0.95, outputColorSpace: space.cgColorSpace, context: PhotoExporter.context))
        let base = try XCTUnwrap(CIImage(data: data))
        let hdr = CIImage(data: data, options: [.auxiliaryHDRGainMap: true]).map { base.applyingGainMap($0, headroom: 4) } ?? base
        let r = CGRect(x: index * (96 / patches) + 96 / patches / 2, y: 32, width: 1, height: 1)
        func px(_ i: CIImage) -> [Float] {
            var p = [Float](repeating: 0, count: 4)
            PhotoExporter.context.render(i, toBitmap: &p, rowBytes: 16, bounds: r, format: .RGBAf, colorSpace: linear)
            return p
        }
        return (px(base), px(hdr))
    }

    /// MEASURED (D123 follow-up, mixed frame so a map exists): Display P3 red (1, 0, 0.2) written as sRGB (linear (1.225, -0.042, 0.2)) used to
    /// recover at (1.221, 0, 0.246) from base (0.997, 0, 0.201), gain 1.225 with no highlight; with the BT.2020 gate 1.000 in sRGB / P3 / Adobe RGB.
    /// Two-sided: a gain BELOW 1 would darken on an HDR display. The 3.0 neutral highlight next to it still recovers 2.998 in all three.
    func testOutOfGamutColourGetsNoGainAndTheHighlightBesideItKeepsIt() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let img = patchImage([(3, 3, 3, 1), (1, 0, 0.2, 1), (0.3, 0.3, 0.3, 1)], source: p3)
        for format in GainMapExport.supportedFormats { for space in ExportColorSpace.allCases {
            let hi = try readBack(img, patches: 3, index: 0, format: format, space: space)
            XCTAssertEqual(hi.hdr[0], 3.0, accuracy: 3.0 * GainMapSupport.highlightTolerance, "\(format) \(space) highlight")
            let red = try readBack(img, patches: 3, index: 1, format: format, space: space)
            for c in 0..<3 where red.base[c] > 0.05 {
                let gain = red.hdr[c] / red.base[c]
                XCTAssertGreaterThanOrEqual(gain, 0.95, "\(format) \(space) ch\(c)"); XCTAssertLessThanOrEqual(gain, 1.05, "\(format) \(space) ch\(c)")   // by-eye bound; measured 1.000
            }
        } }
    }

    /// MEASURED: saturated bright colours keep the hue-preserving boost master gave them (sRGB output: (3,0.2,0.2) base (0.995,0.202,0.201) -> (2.984,0.604,0.603);
    /// (3,1.5,0.4) -> (2.994,2.994,1.182); Adobe RGB (3,0.2,0.2) -> (2.902,0.437,0.442)). A luminance gate (Y ~ 0.80) lost the first one.
    func testSaturatedBrightColoursKeepTheirBoost() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let img = patchImage([(3, 0.2, 0.2, 1), (3, 1.5, 0.4, 1), (0.3, 0.3, 0.3, 1)])
        for format in GainMapExport.supportedFormats {
            let red = try readBack(img, patches: 3, index: 0, format: format, space: .sRGB)
            XCTAssertGreaterThan(red.hdr[0] / red.base[0], 2.5, "\(format) (3,0.2,0.2) boost")   // measured 2.99
            XCTAssertEqual(red.hdr[1] / red.hdr[0], 0.2, accuracy: 0.02, "\(format) hue kept (G/R)")   // measured 0.202; NOTE this pins the SDR base's own ratio and passes under any gate; the boost asserts above are what discriminate
            let orange = try readBack(img, patches: 3, index: 1, format: format, space: .sRGB)
            XCTAssertGreaterThan(orange.hdr[0] / orange.base[0], 2.5, "\(format) (3,1.5,0.4) boost")
            XCTAssertEqual(orange.hdr[2] / orange.hdr[0], 0.395, accuracy: 0.03, "\(format) hue kept (B/R)")   // measured 0.395 (base ratio, as above)
            let adobe = try readBack(img, patches: 3, index: 0, format: format, space: .adobeRGB)
            XCTAssertGreaterThan(adobe.hdr[0] / adobe.base[0], 1.8, "\(format) Adobe RGB (3,0.2,0.2) boost")   // measured 2.20
        }
    }

    /// MEASURED ramp (neutral v, sRGB, mixed frame): recovered = 1 + smoothstep(1, 1.1, v) * (v - 1): v 1.0 -> 1.000, 1.05 -> 1.026 (formula 1.025),
    /// 1.1 -> 1.099, 1.2 -> 1.198. Tolerance 0.01 is by eye.
    func testRampZoneFollowsTheSmoothstepFormula() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let vs: [Float] = [1.0, 1.05, 1.1, 1.2]
        let img = patchImage([(3, 3, 3, 1)] + vs.map { ($0, $0, $0, 1) } + [(0.3, 0.3, 0.3, 1)])
        for format in GainMapExport.supportedFormats {
            for (i, v) in vs.enumerated() {
                let t = min(max((v - GainMapExport.highlightStart) / GainMapExport.highlightRamp, 0), 1)
                let expected = 1 + t * t * (3 - 2 * t) * (v - 1)
                let r = try readBack(img, patches: 6, index: i + 1, format: format, space: .sRGB)
                XCTAssertEqual(r.hdr[0], expected, accuracy: 0.01, "\(format) v=\(v)")
            }
        }
    }

    /// MEASURED: a 3.0 neutral at alpha 0.5 (flattened over black in the output-encoded values, base 0.617) has gain 1, with or without the gate (a REGRESSION check of the flatten identity, not a test of the gate).
    func testBrightSemiTransparentEdgeGetsNoGain() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let img = patchImage([(3, 3, 3, 0.5), (3, 3, 3, 1)])
        for format in GainMapExport.supportedFormats {
            let r = try readBack(img, patches: 2, index: 0, format: format, space: .sRGB)
            XCTAssertEqual(r.hdr[0] / r.base[0], 1, accuracy: 0.05, "\(format)")
        }
    }

    /// A missing gate kernel falls back (loudly in a debug build; here suppressed) to the plain HDR image: the export still works and the
    /// out-of-gamut P3 red in sRGB gets the master-style gain (~1.225) again, which proves the gate is what removes it.
    func testMissingGateKernelFallsBack() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        let saved = GainMapExport.gateKernel, savedSuppress = GainMapExport.suppressGateFailureAssertion
        defer { GainMapExport.gateKernel = saved; GainMapExport.suppressGateFailureAssertion = savedSuppress }
        GainMapExport.gateKernel = nil; GainMapExport.suppressGateFailureAssertion = true
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let img = patchImage([(3, 3, 3, 1), (1, 0, 0.2, 1), (0.3, 0.3, 0.3, 1)], source: p3)
        let hi = try readBack(img, patches: 3, index: 0, format: .heic, space: .sRGB)
        XCTAssertEqual(hi.hdr[0], 3.0, accuracy: 0.45)
        let red = try readBack(img, patches: 3, index: 1, format: .heic, space: .sRGB)
        XCTAssertEqual(red.hdr[0] / red.base[0], 1.225, accuracy: 0.05, "fallback = ungated gain")   // measured 1.225 on master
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

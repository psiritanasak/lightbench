import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

/// HDR HEIC export (`ExportDynamicRange`, `HDRExportSupport`, `PhotoExporter.writeHDRHEIC`). The file tests skip on a machine whose
/// ImageIO cannot write a 10-bit HEIC. The placement numbers (SDR white at 203 nits, 4.0 reading back about 3.97 / 3.99) are the
/// `HDRExportProbeTests` measurements on macOS 27.
final class HDRExportTests: XCTestCase {
    private var dir: URL!
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("HDRExportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func requireHDR() throws {
        guard HDRExportSupport.isWritable else { throw XCTSkip("this machine cannot write a 10-bit HDR HEIC") }
    }

    private func ramp(peak: Float, width: Int = 256, height: Int = 16) -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let v = peak * Float(x) / Float(width - 1), i = (y * width + x) * 4
            px[i] = v; px[i + 1] = v; px[i + 2] = v
        } }
        return CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
    }

    private func constant(_ v: CGFloat) -> CIImage {
        CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: linear)!).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
    }

    private func writeHDR(_ image: CIImage, _ range: ExportDynamicRange, name: String = UUID().uuidString) throws -> URL {
        let url = dir.appendingPathComponent("\(name).heic")
        try PhotoExporter.write(image, format: .heic, quality: 0.9, to: url, dynamicRange: range)
        return url
    }

    private func decoded(_ url: URL) throws -> (cg: CGImage, depth: Int?) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return (try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)), props?[kCGImagePropertyDepth] as? Int)
    }

    private func linearValues(_ cg: CGImage, atX xs: [Int]) -> [Float] {
        let ci = CIImage(cgImage: cg)
        return xs.map { x in
            var px = [Float](repeating: 0, count: 4)
            PhotoExporter.context.render(ci, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: ci.extent.minX + CGFloat(x), y: ci.extent.midY, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
            return px[0]
        }
    }

    // MARK: Pure rules

    func testTheEnumAndItsConstants() {
        XCTAssertEqual(ExportDynamicRange.allCases, [.sdr, .hdrPQ, .hdrHLG, .gainMap])
        XCTAssertEqual(ExportSettings().dynamicRange, .sdr, "SDR is the default")
        XCTAssertNil(ExportDynamicRange.sdr.cgColorSpace)
        XCTAssertEqual(ExportDynamicRange.hdrPQ.cgColorSpace?.name as String?, CGColorSpace.itur_2100_PQ as String)
        XCTAssertEqual(ExportDynamicRange.hdrHLG.cgColorSpace?.name as String?, CGColorSpace.itur_2100_HLG as String)
        XCTAssertEqual(ExportDynamicRange.referenceWhiteScale, 1, "measured: linear 1.0 already lands at 203 nits (PQ) / 75% (HLG)")
        XCTAssertEqual(ExportDynamicRange.headroomCeiling, 4)
        XCTAssertEqual(ExportDynamicRange.allCases.map(\.label), ["SDR", "HDR (PQ)", "HDR (HLG)", "HDR gain map (SDR compatible)"])
    }

    func testOnlyARenderedHEICUsesHDRAndItIsNeverSizeLimited() {
        var s = ExportSettings(format: .heic)
        s.dynamicRange = .hdrPQ
        s.maxFileSizeKB = 500
        XCTAssertTrue(s.usesHDR)
        XCTAssertNil(s.sizeLimitBytes, "the quality search is 8-bit only")
        s.dynamicRange = .sdr
        XCTAssertFalse(s.usesHDR)
        XCTAssertNotNil(s.sizeLimitBytes)
        s.dynamicRange = .hdrHLG
        s.format = .jpeg
        XCTAssertFalse(s.usesHDR, "a stale HDR value on another format does nothing")
        s.format = .heic
        s.kind = .original
        XCTAssertFalse(s.usesHDR)
    }

    func testOldSettingsDecodeToSDRAndTheChoiceRoundTrips() throws {
        let old = Data(#"{"format":"heic","quality":0.8}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ExportSettings.self, from: old).dynamicRange, .sdr)
        let unknown = Data(#"{"format":"heic","dynamicRange":"hdrFuture"}"#.utf8)
        let decoded = try JSONDecoder().decode(ExportSettings.self, from: unknown)
        XCTAssertEqual(decoded.dynamicRange, .sdr)
        XCTAssertEqual(decoded.format, .heic, "an unknown value resets that field only")
        for range in ExportDynamicRange.allCases {
            var s = ExportSettings(format: .heic)
            s.dynamicRange = range
            XCTAssertEqual(try JSONDecoder().decode(ExportSettings.self, from: JSONEncoder().encode(s)).dynamicRange, range)
        }
    }

    func testTheRealProbePassesOnThisMachineWithWhiteWhereMeasured() {
        // macOS 27 (measured): both encodings pass; on a machine where they do not, the option is simply hidden.
        let start = Date()
        let answer = HDRExportSupport.realRoundTrip()
        print("PROBE R real HDR probe (PQ + HLG encode and decode) = \(answer) in \(Date().timeIntervalSince(start)) s")
        XCTAssertEqual(HDRExportSupport.isWritable, answer)
    }

    func testProbeIsInjectable() {
        XCTAssertTrue(HDRExportSupport.probe(roundTrip: { true }))
        XCTAssertFalse(HDRExportSupport.probe(roundTrip: { false }))
    }

    // MARK: Store coercion

    private func store() -> (ExportSettingsStore, () -> Void) {
        let suite = "HDRExportTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        return (ExportSettingsStore(defaults: defaults), { defaults.removePersistentDomain(forName: suite) })
    }

    func testStoreResetsAStoredHDRChoiceWhenTheMachineCannotWriteIt() {
        let (store, cleanup) = store()
        defer { cleanup() }
        var s = ExportSettings(format: .heic)
        s.dynamicRange = .hdrHLG
        store.save(s)
        XCTAssertEqual(store.load(hdrWritable: false).dynamicRange, .sdr)
        XCTAssertEqual(store.load(hdrWritable: false).format, .heic, "only the dynamic range resets")
        XCTAssertEqual(store.load(hdrWritable: true).dynamicRange, .hdrHLG)
    }

    func testStoreResetsAnHDRChoiceOnAnotherFormatAndNeverRunsTheProbeForSDR() {
        let (store, cleanup) = store()
        defer { cleanup() }
        var s = ExportSettings(format: .jpeg)
        s.dynamicRange = .hdrPQ
        store.save(s)
        XCTAssertEqual(store.load(hdrWritable: true).dynamicRange, .sdr)
        store.save(ExportSettings(format: .heic))
        var probed = false
        XCTAssertEqual(store.load(hdrWritable: { probed = true; return true }()).dynamicRange, .sdr)
        XCTAssertFalse(probed, "the real encode probe runs only when an HDR choice is stored")
    }

    // MARK: Decode round trips

    func testPQRoundTripOfARampTo4() throws {
        try requireHDR()
        let url = try writeHDR(ramp(peak: 4), .hdrPQ)
        let (cg, depth) = try decoded(url)
        XCTAssertEqual(depth, 10)
        XCTAssertTrue(CGColorSpaceUsesITUR_2100TF(try XCTUnwrap(cg.colorSpace)))
        XCTAssertTrue(CGColorSpaceIsPQBased(try XCTUnwrap(cg.colorSpace)), "the file is tagged PQ, not HLG")
        XCTAssertFalse(CGColorSpaceIsHLGBased(try XCTUnwrap(cg.colorSpace)))
        let values = linearValues(cg, atX: [255, 63])
        // Measured on macOS 27: the ramp's end decodes at 3.967 (PQ); the stated tolerance is 5%.
        XCTAssertEqual(values[0], 4, accuracy: 0.2)
        XCTAssertEqual(values[1], 1, accuracy: 0.05, "a quarter of the ramp is linear 1.0 (SDR white)")
    }

    func testHLGRoundTripOfARampTo4() throws {
        try requireHDR()
        let url = try writeHDR(ramp(peak: 4), .hdrHLG)
        let (cg, depth) = try decoded(url)
        XCTAssertEqual(depth, 10)
        XCTAssertTrue(CGColorSpaceUsesITUR_2100TF(try XCTUnwrap(cg.colorSpace)))
        XCTAssertTrue(CGColorSpaceIsHLGBased(try XCTUnwrap(cg.colorSpace)), "the file is tagged HLG, not PQ")
        XCTAssertFalse(CGColorSpaceIsPQBased(try XCTUnwrap(cg.colorSpace)))
        XCTAssertEqual(linearValues(cg, atX: [255])[0], 4, accuracy: 0.2)
    }

    func testSDRWhiteStaysAtItsPreScalePlacement() throws {
        try requireHDR()
        for range in [ExportDynamicRange.hdrPQ, .hdrHLG] {
            let (cg, _) = try decoded(try writeHDR(constant(1), range))
            // Measured: PQ 0.9996, HLG 0.9993 for linear 1.0; the tolerance is 2%.
            XCTAssertEqual(linearValues(cg, atX: [16])[0], 1, accuracy: 0.02, "\(range): a literal 1, not the constant")
        }
    }

    func testAValueAboveTheCeilingIsCapped() throws {
        try requireHDR()
        let (cg, _) = try decoded(try writeHDR(ramp(peak: 8), .hdrPQ))
        let top = linearValues(cg, atX: [255])[0]
        XCTAssertLessThan(top, ExportDynamicRange.headroomCeiling * 1.05, "an 8.0 highlight must not stay 8.0")
        XCTAssertGreaterThan(top, ExportDynamicRange.headroomCeiling * 0.95)
    }

    // MARK: Wide gamut and the cap

    private let rec2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
    private let displayP3Linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

    private func patch(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, in space: CGColorSpace) -> CIImage {
        CIImage(color: CIColor(red: r, green: g, blue: b, colorSpace: space)!).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
    }

    private func rgb(_ image: CIImage, in space: CGColorSpace) -> [Float] {
        var px = [Float](repeating: 0, count: 4)
        PhotoExporter.context.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 16, y: 16, width: 1, height: 1), format: .RGBAf, colorSpace: space)
        return Array(px[0..<3])
    }

    /// Display P3 red is (1.225, -0.042, -0.020) in extended sRGB. Its linear BT.2020 value from the colour-space matrices is
    /// (0.7538, 0.0458, -0.0012) (PROBE N): clamping the sRGB negatives first would give (0.767, 0.085, 0.020), an orange-shifted red.
    func testWideGamutColoursKeepTheirBT2020ValueThroughPrepare() {
        let red = ExportDynamicRange.prepared(patch(1, 0, 0, in: displayP3Linear))
        let r = rgb(red, in: rec2020)
        XCTAssertEqual(r[0], 0.7538, accuracy: 0.015)
        XCTAssertEqual(r[1], 0.0458, accuracy: 0.015, "an sRGB-space clamp gives 0.085 here")
        XCTAssertGreaterThanOrEqual(r[2], -0.0005, "the BT.2020 negative (-0.0012) is clamped to 0 in BT.2020")
        // Display P3 green: matrices give (0.1986, 0.9418, 0.0176); an sRGB-space clamp gives (0.343, 0.960, 0.093).
        let g = rgb(ExportDynamicRange.prepared(patch(0, 1, 0, in: displayP3Linear)), in: rec2020)
        XCTAssertEqual(g[0], 0.1986, accuracy: 0.015)
        XCTAssertEqual(g[1], 0.9418, accuracy: 0.015)
        XCTAssertEqual(g[2], 0.0176, accuracy: 0.015)
    }

    func testWideGamutRedAndGreenRoundTripThroughTheFile() throws {
        try requireHDR()
        for (name, source, expected) in [("P3 red", (1.0, 0.0, 0.0), [0.7538, 0.0458, 0.0] as [Float]), ("P3 green", (0.0, 1.0, 0.0), [0.1986, 0.9418, 0.0176])] as [(String, (CGFloat, CGFloat, CGFloat), [Float])] {
            let (cg, _) = try decoded(try writeHDR(patch(source.0, source.1, source.2, in: displayP3Linear), .hdrPQ))
            let got = rgb(CIImage(cgImage: cg), in: rec2020)
            for c in 0..<3 { XCTAssertEqual(got[c], expected[c], accuracy: 0.015, "\(name) channel \(c): \(got)") }
        }
    }

    /// The cap scales the pixel by cap / max channel, keeping hue: (8, 4, 1) stays in the ratio 8 : 4 : 1 (the SDR-style per-channel clip
    /// would give 4 : 4 : 1, a yellow).
    func testTheCapKeepsHue() {
        let source = patch(8, 4, 1, in: linear)
        let truth = rgb(source, in: rec2020)
        let capped = rgb(ExportDynamicRange.prepared(source), in: rec2020)
        let k = ExportDynamicRange.headroomCeiling / (truth.max() ?? 1)
        XCTAssertEqual(capped.max() ?? 0, ExportDynamicRange.headroomCeiling, accuracy: 0.02)
        for c in 0..<3 { XCTAssertEqual(capped[c], truth[c] * k, accuracy: 0.02, "channel \(c): \(capped) vs scaled truth \(truth.map { $0 * k })") }
        // Under the cap nothing changes.
        let small = patch(2, 1, 0.5, in: linear)
        let before = rgb(small, in: rec2020), after = rgb(ExportDynamicRange.prepared(small), in: rec2020)
        for c in 0..<3 { XCTAssertEqual(after[c], before[c], accuracy: 0.005) }
    }

    // MARK: Probe white check, model reset, kernel edges, fallback

    /// Calibrated on macOS 27 (the only OS measured). On macOS 15 or newer a probe that fails is a REGRESSION, not a skip: `requireHDR`
    /// would otherwise hide it behind seven skipped round-trip tests.
    func testTheProbePassesOnAModernMachine() {
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)) else { return }
        XCTAssertTrue(HDRExportSupport.isWritable)
    }

    func testTheWhitePlacementCheckRejectsAWrongExpectation() throws {
        try requireHDR()
        XCTAssertTrue(HDRExportSupport.realRoundTrip())
        XCTAssertFalse(HDRExportSupport.realRoundTrip(expectedPQ: 0.40), "PQ white decodes at 0.5806, not 0.40")
        XCTAssertFalse(HDRExportSupport.realRoundTrip(expectedHLG: 0.40), "HLG white decodes at 0.7498, not 0.40")
        XCTAssertTrue(HDRExportSupport.realRoundTrip(expectedPQ: 0.40, tolerance: 10), "only a huge tolerance would accept it")
    }

    @MainActor
    private func model(stored: ExportDynamicRange, format: ExportFormat = .heic, probe: @escaping @Sendable () -> Bool) -> (ExportModel, () -> Void) {
        let suite = "HDRExportModel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        var saved = ExportSettings(format: format)
        saved.dynamicRange = stored
        ExportSettingsStore(defaults: defaults).save(saved)
        return (ExportModel(store: ExportSettingsStore(defaults: defaults), hdrProbe: probe), { defaults.removePersistentDomain(forName: suite) })
    }

    @MainActor
    private func waitForProbe(_ model: ExportModel) async {
        for _ in 0..<200 where !model.hdrProbeApplied { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    @MainActor
    func testAFailedProbeResetsARememberedHDRChoice() async {
        let (model, cleanup) = model(stored: .hdrPQ, probe: { false })
        defer { cleanup() }
        await waitForProbe(model)
        XCTAssertTrue(model.hdrProbeApplied)
        XCTAssertEqual(model.settings.dynamicRange, .sdr)
        XCTAssertEqual(model.settings.format, .heic, "only the dynamic range resets")
    }

    @MainActor
    func testAPassingProbeKeepsARememberedHDRChoice() async {
        let (model, cleanup) = model(stored: .hdrHLG, probe: { true })
        defer { cleanup() }
        await waitForProbe(model)
        XCTAssertTrue(model.hdrProbeApplied)
        XCTAssertEqual(model.settings.dynamicRange, .hdrHLG)
    }

    @MainActor
    func testAFailedProbeLeavesSDRAlone() async {
        let (model, cleanup) = model(stored: .sdr, probe: { false })
        defer { cleanup() }
        await waitForProbe(model)
        XCTAssertEqual(model.settings.dynamicRange, .sdr)
    }

    /// The window before the background probe answers: a run re-checks the remembered choice itself, and an SDR run never asks.
    @MainActor
    func testARunUsesSDRWhenTheProbeFailsEvenBeforeTheBackgroundAnswer() {
        let (model, cleanup) = model(stored: .hdrPQ, probe: { false })
        defer { cleanup() }
        model.settings.dynamicRange = .hdrPQ
        XCTAssertEqual(model.settingsForRun().dynamicRange, .sdr)
        model.settings.dynamicRange = .sdr
        XCTAssertEqual(model.settingsForRun().dynamicRange, .sdr)
        let (capable, cleanup2) = self.model(stored: .hdrPQ, probe: { true })
        defer { cleanup2() }
        capable.settings.dynamicRange = .hdrPQ
        XCTAssertEqual(capable.settingsForRun().dynamicRange, .hdrPQ)
    }

    func testSDRSettingsNeverEvaluateTheProbe() {
        var asked = false
        XCTAssertEqual(ExportSettings(format: .heic).resolvingHDR(writable: { asked = true; return false }()).dynamicRange, .sdr)
        XCTAssertFalse(asked)
        var jpeg = ExportSettings(format: .jpeg)
        jpeg.dynamicRange = .hdrPQ
        _ = jpeg.resolvingHDR(writable: { asked = true; return false }())
        XCTAssertFalse(asked, "a stale HDR value on another format does not need the probe either")
    }

    /// BT.2020 values are fed through a bitmap tagged BT.2020, so `prepared` sees exactly those numbers in that space.
    private func prepared2020(_ r: Float, _ g: Float, _ b: Float) -> [Float] {
        let px: [Float] = Array(repeating: [r, g, b, 1], count: 32 * 32).flatMap { $0 }
        let image = CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: 32 * 16, size: CGSize(width: 32, height: 32), format: .RGBAf, colorSpace: rec2020)
        return rgb(ExportDynamicRange.prepared(image), in: rec2020)
    }

    func testAnInfiniteOrHugeChannelIsCappedNotBlack() {
        for huge in [Float.infinity, 1e5] {
            let out = prepared2020(huge, 1, 1)
            XCTAssertEqual(out[0], 4, accuracy: 0.05, "(\(huge), 1, 1): \(out) must stay the brightest channel at the cap, not NaN -> black")
            XCTAssertLessThan(out[1], 0.001)
            XCTAssertLessThan(out[2], 0.001)
        }
        let mixed = prepared2020(8, -0.5, 2)
        XCTAssertEqual(mixed[0], 4, accuracy: 0.02)
        XCTAssertEqual(mixed[1], 0, accuracy: 0.001)
        XCTAssertEqual(mixed[2], 1, accuracy: 0.02)
    }

    /// The kernel's own 65504 clamp (the working-space clamp in `prepared` normally removes infinities first): an infinite BT.2020 channel
    /// fed straight to the kernel must give the cap, not NaN -> black.
    func testTheKernelItselfCapsAnInfiniteChannel() throws {
        let px: [Float] = Array(repeating: [Float.infinity, 1, 1, 1], count: 32 * 32).flatMap { $0 }
        let image = CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: 32 * 16, size: CGSize(width: 32, height: 32), format: .RGBAf, colorSpace: linear)
        let kernel = try XCTUnwrap(ExportDynamicRange.kernelProvider())
        let out = try XCTUnwrap(kernel.apply(extent: image.extent, arguments: [image, ExportDynamicRange.headroomCeiling]))
        let v = rgb(out, in: linear)
        XCTAssertEqual(v[0], 4, accuracy: 0.05, "\(v)")
        XCTAssertLessThan(v[1], 0.001)
    }

    /// With the kernel missing the cap falls back to a per-channel clamp (hue lost above the cap): still capped, still not an error.
    func testTheFallbackStillCapsPerChannel() {
        let savedProvider = ExportDynamicRange.kernelProvider, savedFlag = ExportDynamicRange.suppressKernelFailureAssertion
        defer { ExportDynamicRange.kernelProvider = savedProvider; ExportDynamicRange.suppressKernelFailureAssertion = savedFlag }
        ExportDynamicRange.kernelProvider = { nil }
        ExportDynamicRange.suppressKernelFailureAssertion = true
        let out = prepared2020(8, 4, 1)
        XCTAssertEqual(out[0], 4, accuracy: 0.02)
        XCTAssertEqual(out[1], 4, accuracy: 0.02, "per-channel: 8:4:1 became 4:4:1 (the documented fallback hue shift)")
        XCTAssertEqual(out[2], 1, accuracy: 0.02)
    }

    func testTransparencyIsFlattenedInLinearLight() {
        let half = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 0.5, colorSpace: linear)!).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        var px = [Float](repeating: 0, count: 4)
        PhotoExporter.context.render(ExportDynamicRange.prepared(half), toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 4, y: 4, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
        // Measured (PROBE F): a linear blend gives 0.5; blending in PQ-encoded values (`flattenedOverBlack`) gave 0.044.
        XCTAssertEqual(px[0], 0.5, accuracy: 0.01)
        XCTAssertEqual(px[3], 1, accuracy: 0.001)
    }

    // MARK: Pipeline: sharpening and watermark keep values above 1.0

    func testSharpeningAndWatermarkDoNotClipAboveOne() throws {
        // Measured (PROBE SH, PROBE WM): a flat 3.0 stays 3.0 through print sharpening (edge overshoot reaches 3.33) and outside the mark.
        let sharp = OutputSharpen.apply(.print, to: constant(3))
        var px = [Float](repeating: 0, count: 4)
        PhotoExporter.context.render(sharp, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 16, y: 16, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
        XCTAssertEqual(px[0], 3, accuracy: 0.01)
        var wm = ExportWatermark()
        wm.isEnabled = true
        wm.text = "HDR"
        let marked = WatermarkRenderer.apply(wm, to: CIImage(color: CIColor(red: 3, green: 3, blue: 3, colorSpace: linear)!).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 400)))
        PhotoExporter.context.render(marked, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 4, y: 396, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
        XCTAssertEqual(px[0], 3, accuracy: 0.01)
    }

    // MARK: SDR untouched

    func testSDRHEICBytesAreIdenticalToTheEightBitPath() throws {
        let image = ramp(peak: 1, width: 128, height: 32)
        let a = dir.appendingPathComponent("a.heic"), b = dir.appendingPathComponent("b.heic")
        try PhotoExporter.write(image, format: .heic, quality: 0.8, to: a)
        try PhotoExporter.write(image, format: .heic, quality: 0.8, to: b, dynamicRange: .sdr)
        // The pre-change code path, called directly.
        let space = ExportColorSpace.sRGB.cgColorSpace
        let flattened = PhotoExporter.flattenedOverBlack(image, outputColorSpace: space)
        let c = dir.appendingPathComponent("c.heic")
        try PhotoExporter.context.writeHEIFRepresentation(
            of: flattened, to: c, format: .RGBA8, colorSpace: space,
            options: [.init(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8])
        let bytesA = try Data(contentsOf: a)
        XCTAssertEqual(bytesA, try Data(contentsOf: b))
        XCTAssertEqual(bytesA, try Data(contentsOf: c))
        XCTAssertEqual(try decoded(a).depth, 8)
    }

    // MARK: End to end through the exporter (metadata, naming)

    private func makeSource(keywords: Bool = false) throws -> Photo {
        let base = CIImage(color: CIColor(red: 0.6, green: 0.3, blue: 0.2)).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 32))
        let cg = try XCTUnwrap(CIContext().createCGImage(base, from: base.extent))
        let url = dir.appendingPathComponent("src.jpg")
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "TestMake"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2024:05:06 07:08:09"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 13.7, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 100.5, kCGImagePropertyGPSLongitudeRef: "E"],
        ]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return Photo(id: 1, path: url.path, filename: "src.jpg", fileSize: nil, importedAt: Date())
    }

    private func export(_ photo: Photo, policy: ExportMetadataPolicy, keywords: [String] = [], info: PhotoInfo = PhotoInfo(), includeInfo: Bool = false) async throws -> URL {
        var settings = ExportSettings(format: .heic, namingTemplate: "hdr-\(policy.rawValue)", metadata: policy)
        settings.dynamicRange = .hdrPQ
        settings.includeInfo = includeInfo
        return try await PhotoExporter.export(photo, editState: .identity, to: dir, settings: settings, keywords: keywords, info: info)
    }

    private func props(_ url: URL) throws -> [String: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
    }

    func testMetadataPoliciesApplyToTheHDRFileAndTheNameStaysHEIC() async throws {
        try requireHDR()
        let photo = try makeSource()
        let all = try await export(photo, policy: .all)
        XCTAssertEqual(all.pathExtension, "heic")
        XCTAssertEqual(all.deletingPathExtension().lastPathComponent, "hdr-all")
        XCTAssertEqual(try decoded(all).depth, 10)
        XCTAssertNotNil(try props(all)[kCGImagePropertyGPSDictionary as String], "All keeps the location")
        let noLoc = try props(try await export(photo, policy: .withoutLocation))
        XCTAssertNil(noLoc[kCGImagePropertyGPSDictionary as String])
        XCTAssertNotNil((noLoc[kCGImagePropertyExifDictionary as String] as? [String: Any])?[kCGImagePropertyExifDateTimeOriginal as String])
        let none = try props(try await export(photo, policy: .none))
        XCTAssertNil(none[kCGImagePropertyGPSDictionary as String])
        XCTAssertNil((none[kCGImagePropertyExifDictionary as String] as? [String: Any])?[kCGImagePropertyExifDateTimeOriginal as String])
        XCTAssertNil((none[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[kCGImagePropertyTIFFMake as String])
    }

    func testKeywordsAndInfoAreEmbeddedInTheHDRFile() async throws {
        try requireHDR()
        let photo = try makeSource()
        let info = PhotoInfo(title: "A title", caption: "A caption", creator: "Jane", copyright: "(c) 2026")
        let url = try await export(photo, policy: .withoutLocation, keywords: ["alpha", "beta"], info: info, includeInfo: true)
        let p = try props(url)
        let iptc = p[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCKeywords as String] as? [String], ["alpha", "beta"])
        XCTAssertEqual(iptc?[kCGImagePropertyIPTCCaptionAbstract as String] as? String, "A caption")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let md = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        let tag = try XCTUnwrap(CGImageMetadataCopyTagWithPath(md, nil, "dc:subject" as CFString))
        let values = (CGImageMetadataTagCopyValue(tag) as? [CGImageMetadataTag])?.compactMap { CGImageMetadataTagCopyValue($0) as? String }
        XCTAssertEqual(values, ["alpha", "beta"])
        let none = try await export(photo, policy: .none, keywords: ["alpha"], info: info, includeInfo: true)
        XCTAssertNil((try props(none)[kCGImagePropertyIPTCDictionary as String] as? [String: Any])?[kCGImagePropertyIPTCKeywords as String])
    }

    // MARK: Source pins

    func testSourcePins() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let exporter = try String(contentsOf: root.appendingPathComponent("Sources/Rendering/PhotoExporter.swift"), encoding: .utf8)
        XCTAssertTrue(exporter.contains("context.heif10Representation("))
        XCTAssertTrue(exporter.contains("if format == .heic, let hdrSpace = dynamicRange.cgColorSpace"))
        XCTAssertTrue(exporter.contains("dynamicRange: settings.dynamicRange"))
        XCTAssertTrue(exporter.contains("hdrWritable: @autoclosure () -> Bool = HDRExportSupport.isWritable"))
        XCTAssertTrue(exporter.contains("guard kind == .rendered, format.supportsSizeLimit, !usesHDR"))
        let range = try String(contentsOf: root.appendingPathComponent("Sources/Rendering/ExportDynamicRange.swift"), encoding: .utf8)
        XCTAssertTrue(range.contains("static let headroomCeiling: Float = 4"))
        XCTAssertTrue(range.contains("static let referenceWhiteScale: Float = 1"))
        XCTAssertTrue(range.contains("static let halfFloatMaximum: Float = 65504"))
        XCTAssertTrue(range.contains("CGColorSpace.itur_2100_PQ") && range.contains("CGColorSpace.itur_2100_HLG"))
        let support = try String(contentsOf: root.appendingPathComponent("Sources/Rendering/HDRExportSupport.swift"), encoding: .utf8)
        XCTAssertTrue(support.contains("depth == 10") && support.contains("CGColorSpaceUsesITUR_2100TF"))
        XCTAssertTrue(support.contains("CGColorSpaceIsPQBased") && support.contains("CGColorSpaceIsHLGBased") && support.contains("codeTolerance"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/Rendering/Shaders/HDRPrepare.cikernel").path))
    }
}

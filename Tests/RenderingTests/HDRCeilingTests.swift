import CoreImage
import XCTest
@testable import PhotoApp

/// The HDR ceiling setting: the steps and their per-encoding limits, tolerant decoding, coercion, the render cap, and the sheet's options. The
/// limits themselves rest on `HDRCeilingProbeTests` (measured, not assumed).
final class HDRCeilingTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    private func decode(_ json: String) throws -> ExportSettings {
        try JSONDecoder().decode(ExportSettings.self, from: Data(json.utf8))
    }

    /// The largest channel of a flat grey patch of `value` after `prepared` (grey keeps its value in BT.2020: the matrix rows sum to 1).
    private func cappedGrey(_ value: CGFloat, ceiling: Float?) -> Float {
        let patch = CIImage(color: CIColor(red: value, green: value, blue: value, colorSpace: linear)!).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        let out = ceiling.map { ExportDynamicRange.prepared(patch, ceiling: $0) } ?? ExportDynamicRange.prepared(patch)
        var px = [Float](repeating: 0, count: 4)
        PhotoExporter.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 1, y: 1, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
        return px[0]
    }

    // MARK: steps and limits

    func testTheDefaultIsTodaysFourTimesWhiteExactly() {
        XCTAssertEqual(ExportDynamicRange.defaultCeilingStops, 2)
        XCTAssertEqual(ExportDynamicRange.ceiling(forStops: ExportDynamicRange.defaultCeilingStops), ExportDynamicRange.headroomCeiling)
        XCTAssertEqual(ExportSettings().effectiveHDRCeiling, 4)
    }

    func testTheStepsAndTheirPerEncodingLimits() {
        XCTAssertEqual(ExportDynamicRange.ceilingStopOptions(for: .hdrPQ), [1, 1.5, 2, 2.5, 3])
        XCTAssertEqual(ExportDynamicRange.ceilingStopOptions(for: .gainMap), [1, 1.5, 2, 2.5, 3])
        XCTAssertEqual(ExportDynamicRange.ceilingStopOptions(for: .hdrHLG), [1, 1.5, 2], "HLG clips above ~4.9x (measured)")
        XCTAssertEqual(ExportDynamicRange.ceilingStopOptions(for: .sdr), [])
        XCTAssertEqual(ExportDynamicRange.ceiling(forStops: 3), 8)
        XCTAssertEqual(ExportDynamicRange.ceiling(forStops: 1), 2)
    }

    func testSnappingNeverEscapesTheOfferedSteps() {
        XCTAssertEqual(ExportDynamicRange.snappedCeilingStops(2.3), 2.5)
        XCTAssertEqual(ExportDynamicRange.snappedCeilingStops(99), 3)
        XCTAssertEqual(ExportDynamicRange.snappedCeilingStops(-4), 1)
        XCTAssertEqual(ExportDynamicRange.snappedCeilingStops(.nan), 2)
        XCTAssertEqual(ExportDynamicRange.snappedCeilingStops(.infinity), 2)
        XCTAssertEqual(ExportDynamicRange.snappedCeilingStops(3, for: .hdrHLG), 2)
        XCTAssertEqual(ExportDynamicRange.snappedCeilingStops(2.5, for: .hdrPQ), 2.5)
    }

    func testTheLabels() {
        XCTAssertEqual(ExportDynamicRange.ceilingLabel(2), "+2 stops (4x white) (default)")
        XCTAssertEqual(ExportDynamicRange.ceilingLabel(3), "+3 stops (8x white)")
        XCTAssertEqual(ExportDynamicRange.ceilingLabel(1.5), "+1.5 stops (2.8x white)")
    }

    // MARK: settings

    func testAnOldStoredSettingHasTheDefaultCeilingAndABadOneIsSnapped() throws {
        XCTAssertEqual(try decode("{\"format\":\"heic\",\"dynamicRange\":\"hdrPQ\"}").hdrCeilingStops, 2, "no key: today's 4x")
        XCTAssertEqual(try decode("{\"hdrCeilingStops\":2.3}").hdrCeilingStops, 2.5)
        XCTAssertEqual(try decode("{\"hdrCeilingStops\":99}").hdrCeilingStops, 3)
        XCTAssertEqual(try decode("{\"hdrCeilingStops\":\"wide\"}").hdrCeilingStops, 2, "a wrong type resets this field only")
        XCTAssertEqual(try decode("{\"quality\":0.5,\"hdrCeilingStops\":\"wide\"}").quality, 0.5)
    }

    func testTheChoiceRoundTrips() throws {
        var s = ExportSettings()
        s.hdrCeilingStops = 3
        let back = try JSONDecoder().decode(ExportSettings.self, from: try JSONEncoder().encode(s))
        XCTAssertEqual(back.hdrCeilingStops, 3)
        XCTAssertEqual(back, s)
    }

    func testTheEffectiveCeilingFollowsTheEncoding() {
        var s = ExportSettings()
        s.format = .heic
        s.hdrCeilingStops = 3
        s.dynamicRange = .hdrPQ
        XCTAssertEqual(s.effectiveHDRCeiling, 8)
        s.dynamicRange = .hdrHLG
        XCTAssertEqual(s.effectiveHDRCeiling, 4, "switching to HLG limits the cap without losing the choice")
        XCTAssertEqual(s.hdrCeilingStops, 3)
        s.dynamicRange = .hdrPQ
        XCTAssertEqual(s.effectiveHDRCeiling, 8, "and PQ gets it back")
    }

    func testCoercionKeepsTheChoiceAndTheCapIsLimitedWhereItIsUsed() {
        var s = ExportSettings()
        s.format = .heic
        s.dynamicRange = .hdrHLG
        s.hdrCeilingStops = 3
        let hlg = ExportSettingsStore.coerced(s, avifWritable: true, webpWritable: true, hdrWritable: true, gainMapWritable: { _ in true })
        XCTAssertEqual(hlg.hdrCeilingStops, 3, "coercion keeps the choice; only the cap actually used is limited")
        XCTAssertEqual(hlg.effectiveHDRCeiling, 4)
        let cannot = ExportSettingsStore.coerced(s, avifWritable: true, webpWritable: true, hdrWritable: false, gainMapWritable: { _ in true })
        XCTAssertEqual(cannot.dynamicRange, .sdr)
        XCTAssertEqual(cannot.hdrCeilingStops, 3, "an SDR setting keeps the user's choice for when HDR comes back")
    }

    @MainActor
    func testAPresetWithAHiddenOrLimitedCeilingStillMatchesItself() {
        let suite = "HDRCeilingTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let model = ExportModel(store: ExportSettingsStore(defaults: defaults), hdrProbe: { true }, gainMapProbe: { _ in true },
                                presetStore: ExportPresetStore(defaults: defaults), avifProbe: { true }, webpProbe: { true })
        // HLG with +3 (the sheet keeps it; the cap used is 4x): save, change away, apply, and the sheet must say it IS that preset.
        model.settings.format = .heic; model.settings.dynamicRange = .hdrHLG; model.settings.hdrCeilingStops = 3
        model.savePreset(named: "HLG bright")
        let saved = model.presets[0]
        model.settings.quality = 0.3
        model.applyPreset(saved)
        XCTAssertEqual(model.matchingPreset(for: model.settings)?.name, "HLG bright", "applying a preset must leave it selected")
        // The same export with a different (limited) choice is the same preset: HLG carries at most 4x either way.
        var other = model.settings
        other.hdrCeilingStops = 2
        XCTAssertEqual(model.matchingPreset(for: other)?.name, "HLG bright")
        // A hidden leftover +3 on an SDR JPEG does not make it differ from a saved SDR JPEG preset.
        var sdr = ExportSettings()
        sdr.format = .jpeg
        model.settings = sdr
        model.savePreset(named: "Plain JPEG")
        var leftover = sdr
        leftover.hdrCeilingStops = 3
        XCTAssertEqual(model.matchingPreset(for: leftover)?.name, "Plain JPEG")
        // ... while a real difference still shows.
        var different = model.settings
        different.format = .heic; different.dynamicRange = .hdrPQ; different.hdrCeilingStops = 3
        XCTAssertNil(model.matchingPreset(for: different))
    }

    func testSheetOptionsAppearOnlyForAnHDRFileOrAGainMap() {
        var s = ExportSettings()
        XCTAssertEqual(ExportSheetRules.hdrCeilingOptions(s), [])
        s.format = .heic; s.dynamicRange = .hdrPQ
        XCTAssertEqual(ExportSheetRules.hdrCeilingOptions(s).count, 5)
        s.dynamicRange = .hdrHLG
        XCTAssertEqual(ExportSheetRules.hdrCeilingOptions(s), [1, 1.5, 2])
        s.format = .jpeg; s.dynamicRange = .gainMap
        XCTAssertEqual(ExportSheetRules.hdrCeilingOptions(s).count, 5)
        s.format = .png
        XCTAssertEqual(ExportSheetRules.hdrCeilingOptions(s), [], "a gain map is not written for PNG")
        s.format = .heic; s.kind = .original
        XCTAssertEqual(ExportSheetRules.hdrCeilingOptions(s), [])
    }

    // MARK: render

    func testTheDefaultCapIsExactlyWhatItWasBefore() {
        XCTAssertEqual(cappedGrey(8, ceiling: nil), 4, accuracy: 0.01)
        XCTAssertEqual(cappedGrey(3, ceiling: nil), 3, accuracy: 0.01, "below the cap nothing changes")
    }

    func testAChosenCeilingIsTheCap() {
        XCTAssertEqual(cappedGrey(20, ceiling: 8), 8, accuracy: 0.02)
        XCTAssertEqual(cappedGrey(20, ceiling: 5.656854), 5.6569, accuracy: 0.02)
        XCTAssertEqual(cappedGrey(20, ceiling: 2), 2, accuracy: 0.01)
        XCTAssertEqual(cappedGrey(6, ceiling: 8), 6, accuracy: 0.02, "a highlight under the ceiling is untouched")
    }

    func testAnOrangeHighlightKeepsItsHueAtEachCeiling() {
        for ceiling: Float in [2, 4, 8] {
            let patch = CIImage(color: CIColor(red: 16, green: 8, blue: 2, colorSpace: linear)!).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
            let out = ExportDynamicRange.prepared(patch, ceiling: ceiling)
            // The cap acts on the largest channel in linear BT.2020, so read the result back in that space.
            let rec2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
            var px = [Float](repeating: 0, count: 4), before = [Float](repeating: 0, count: 4)
            PhotoExporter.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 1, y: 1, width: 1, height: 1), format: .RGBAf, colorSpace: rec2020)
            PhotoExporter.context.render(patch, toBitmap: &before, rowBytes: 16, bounds: CGRect(x: 1, y: 1, width: 1, height: 1), format: .RGBAf, colorSpace: rec2020)
            XCTAssertEqual(max(px[0], px[1], px[2]), ceiling, accuracy: ceiling * 0.03, "the largest BT.2020 channel is the ceiling")
            let k = ceiling / max(before[0], before[1], before[2])
            XCTAssertEqual(px[0], before[0] * k, accuracy: ceiling * 0.03, "the whole pixel is scaled, so hue and saturation survive")
            XCTAssertEqual(px[1], before[1] * k, accuracy: ceiling * 0.03)
            XCTAssertEqual(px[2], before[2] * k, accuracy: ceiling * 0.03)
        }
    }

    func testAPQFileCarriesTheChosenCeiling() throws {
        guard HDRExportSupport.isWritable else { throw XCTSkip("this machine cannot write a 10-bit HDR HEIC") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HDRCeilingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var px = [Float](repeating: 1, count: 256 * 16 * 4)
        for y in 0..<16 { for x in 0..<256 {
            let v = 8 * Float(x) / 255, i = (y * 256 + x) * 4
            px[i] = v; px[i + 1] = v; px[i + 2] = v
        } }
        let ramp = CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: 256 * 16, size: CGSize(width: 256, height: 16), format: .RGBAf, colorSpace: linear)
        func peak(_ ceiling: Float) throws -> Float {
            let url = dir.appendingPathComponent("\(ceiling).heic")
            try PhotoExporter.write(ramp, format: .heic, quality: 0.9, to: url, dynamicRange: .hdrPQ, hdrCeiling: ceiling)
            let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let ci = CIImage(cgImage: try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil)))
            var out = [Float](repeating: 0, count: 4)
            PhotoExporter.context.render(ci, toBitmap: &out, rowBytes: 16, bounds: CGRect(x: ci.extent.minX + 255, y: ci.extent.midY, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
            return out[0]
        }
        XCTAssertEqual(try peak(2), 2, accuracy: 0.1)
        XCTAssertEqual(try peak(8), 8, accuracy: 0.25)
    }

    // MARK: wiring pins

    private func text(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    func testTheExportRunPassesTheChosenCeilingToBothWriters() throws {
        let exporter = try text("Sources/Rendering/PhotoExporter.swift")
        XCTAssertTrue(exporter.contains("hdrCeiling: settings.effectiveHDRCeiling"), "the run must pass the setting, or the picker does nothing")
        XCTAssertTrue(exporter.contains("ceiling: hdrCeiling)"), "both the gain-map and the 10-bit writer receive it")
        XCTAssertEqual(exporter.components(separatedBy: "ceiling: hdrCeiling)").count - 1, 2)
        XCTAssertTrue(try text("Sources/UI/ExportOptionsView.swift").contains("Picker(\"HDR ceiling\""))
    }
}

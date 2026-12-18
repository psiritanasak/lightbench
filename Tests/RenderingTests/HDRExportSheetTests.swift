import XCTest
@testable import PhotoApp

/// The Export sheet's HDR rules (`ExportSheetRules`) and the wiring that uses them.
final class HDRExportSheetTests: XCTestCase {
    private func settings(_ format: ExportFormat, _ range: ExportDynamicRange = .sdr, kind: ExportKind = .rendered) -> ExportSettings {
        var s = ExportSettings(format: format)
        s.dynamicRange = range
        s.kind = kind
        return s
    }

    /// The 10-bit row only (gain-map probe forced off): more than the SDR entry on offer.
    private func rowVisible(_ s: ExportSettings, hdrWritable: @autoclosure () -> Bool) -> Bool {
        ExportSheetRules.dynamicRangeOptions(s, hdrWritable: hdrWritable(), gainMapWritable: { _ in false }).count > 1
    }

    func testTheDynamicRangeRowNeedsARenderedHEICAndAWorkingProbe() {
        XCTAssertTrue(rowVisible(settings(.heic), hdrWritable: true))
        XCTAssertFalse(rowVisible(settings(.heic), hdrWritable: false), "probe failed")
        for format in [ExportFormat.jpeg, .png, .tiff, .avif, .webp] {
            XCTAssertFalse(rowVisible(settings(format), hdrWritable: true), "\(format)")
        }
        XCTAssertFalse(rowVisible(settings(.heic, kind: .original), hdrWritable: true))
    }

    func testHDRHidesTheColourSpacePickerAndTheSizeLimit() {
        XCTAssertTrue(ExportSheetRules.colorSpacePickerVisible(settings(.heic)))
        XCTAssertTrue(ExportSheetRules.colorSpacePickerVisible(settings(.heic, .hdrPQ, kind: .original)), "an original has no HDR; the picker is merely disabled")
        XCTAssertFalse(ExportSheetRules.colorSpacePickerVisible(settings(.heic, .hdrPQ)))
        XCTAssertFalse(ExportSheetRules.colorSpacePickerVisible(settings(.heic, .hdrHLG)))
        XCTAssertTrue(ExportSheetRules.colorSpacePickerVisible(settings(.jpeg, .hdrPQ)), "a stale HDR value on another format changes nothing")
        XCTAssertTrue(ExportSheetRules.sizeLimitAvailable(settings(.heic)))
        XCTAssertFalse(ExportSheetRules.sizeLimitAvailable(settings(.heic, .hdrPQ)))
        XCTAssertFalse(ExportSheetRules.sizeLimitAvailable(settings(.heic, .hdrHLG)))
    }

    func testTheProbeIsNotEvaluatedForAnotherFormat() {
        var asked = false
        XCTAssertFalse(rowVisible(settings(.jpeg), hdrWritable: { asked = true; return true }()))
        XCTAssertFalse(asked, "reading the probe is a real encode: only a HEIC sheet may trigger it")
        XCTAssertTrue(rowVisible(settings(.heic), hdrWritable: { asked = true; return true }()))
        XCTAssertTrue(asked)
    }

    func testTheModelWarmsTheProbeInTheBackground() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let model = try String(contentsOf: root.appendingPathComponent("Sources/UI/ExportModel.swift"), encoding: .utf8)
        XCTAssertTrue(model.contains("store.load(hdrWritable: true, gainMapWritable: { _ in true })"))
        XCTAssertTrue(model.contains("Task.detached(priority: .utility) { [weak self, hdrProbe] in\n            let writable = hdrProbe()"))
        XCTAssertTrue(model.contains("let settingsSnapshot = settingsForRun()"))
    }

    func testTheTexts() {
        XCTAssertTrue(ExportSheetRules.hdrNotice.hasPrefix("Apps that support HDR, such as Apple Photos, should show highlights above white on HDR displays."))
        XCTAssertTrue(ExportSheetRules.hdrNotice.contains("10-bit"))
        XCTAssertEqual(ExportSheetRules.hdrColorSpaceNote, "HDR uses Rec.2100 (BT.2020 colours, PQ or HLG)")
        XCTAssertTrue(ExportSheetRules.originalNotice.contains("dynamic range"))
    }

    func testTheSheetUsesTheRules() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("Sources/UI/ExportOptionsView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("ExportSheetRules.dynamicRangeOptions(exportModel.settings, hdrWritable: HDRExportSupport.isWritable"))
        XCTAssertTrue(view.contains("Picker(\"Dynamic range\", selection: Binding("))
        XCTAssertTrue(view.contains(".accessibilityLabel(\"Dynamic range\")"))
        XCTAssertTrue(view.contains(".accessibilityHint(exportModel.settings.usesGainMap ? ExportSheetRules.gainMapNotice : exportModel.settings.usesHDR ? ExportSheetRules.hdrNotice : \"\")"))
        XCTAssertTrue(view.contains("ExportSheetRules.colorSpacePickerVisible(exportModel.settings)"))
        XCTAssertTrue(view.contains("ExportSheetRules.hdrColorSpaceNote"))
        XCTAssertTrue(view.contains("ForEach(dynamicRangeOptions)"))
        // The Sharpening picker stays enabled for HDR: measured not to clip above 1.0 (HDRExportProbeTests).
        XCTAssertTrue(view.contains("Picker(\"Sharpening\", selection: $exportModel.settings.sharpening)"))
    }
}

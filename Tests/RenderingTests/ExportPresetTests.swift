import XCTest
@testable import PhotoApp

/// Export presets: the store, the naming rule, applying one (with this Mac's coercion) and the sheet rules they rely on. Every UserDefaults
/// use is an isolated suite: the test host is the real app, so `.standard` here would be the real app's preferences.
@MainActor
final class ExportPresetTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        suites = []
        super.tearDown()
    }

    private func isolatedDefaults() -> UserDefaults {
        let suite = "ExportPresetTests-\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite) ?? .standard
    }

    private func preset(_ name: String, _ edit: (inout ExportSettings) -> Void = { _ in }) -> ExportPreset {
        var settings = ExportSettings()
        edit(&settings)
        return ExportPreset(id: UUID(), name: name, settings: settings)
    }

    private func model(
        defaults: UserDefaults? = nil, avif: Bool = true, webp: Bool = true, hdr: Bool = true, gainMap: Bool = true
    ) -> ExportModel {
        let d = defaults ?? isolatedDefaults()
        return ExportModel(
            store: ExportSettingsStore(defaults: d), hdrProbe: { hdr }, gainMapProbe: { _ in gainMap },
            presetStore: ExportPresetStore(defaults: d), avifProbe: { avif }, webpProbe: { webp })
    }

    // MARK: store

    func testRoundTripKeepsOrderAndEverySetting() {
        let store = ExportPresetStore(defaults: isolatedDefaults())
        let web = preset("Web") { $0.format = .jpeg; $0.quality = 0.7; $0.resize = .maxLongEdge(2048); $0.namingTemplate = "web_{name}"; $0.maxFileSizeKB = 400 }
        let print = preset("Print") { $0.format = .tiff; $0.colorSpace = .adobeRGB; $0.metadata = .all; $0.includeInfo = true }
        store.save([web, print])
        XCTAssertEqual(store.load(), [web, print])
    }

    func testAPresetKeepsItsHDRCeilingAndAnOldOneGetsTheDefault() throws {
        let defaults = isolatedDefaults()
        let store = ExportPresetStore(defaults: defaults)
        store.save([preset("Bright") { $0.format = .heic; $0.dynamicRange = .hdrPQ; $0.hdrCeilingStops = 3 }])
        XCTAssertEqual(store.load().first?.settings.hdrCeilingStops, 3)
        let json = "[{\"id\":\"\(UUID().uuidString)\",\"name\":\"Old\",\"settings\":{\"format\":\"heic\",\"dynamicRange\":\"hdrPQ\"}}]"
        defaults.set(Data(json.utf8), forKey: ExportPresetStore.key)
        XCTAssertEqual(store.load().first?.settings.hdrCeilingStops, 2, "a preset saved before the setting existed exports at today's 4x")
    }

    func testNothingStoredOrGarbageIsAnEmptyList() {
        let defaults = isolatedDefaults()
        XCTAssertEqual(ExportPresetStore(defaults: defaults).load(), [])
        defaults.set(Data("not json".utf8), forKey: ExportPresetStore.key)
        XCTAssertEqual(ExportPresetStore(defaults: defaults).load(), [])
        defaults.set(Data("{\"a\":1}".utf8), forKey: ExportPresetStore.key)
        XCTAssertEqual(ExportPresetStore(defaults: defaults).load(), [])
    }

    func testOneMalformedEntryIsDroppedAndTheRestStillLoad() throws {
        let defaults = isolatedDefaults()
        let good = preset("Good")
        let goodJSON = try String(data: JSONEncoder().encode(good), encoding: .utf8) ?? ""
        let json = "[{\"id\":\"not-a-uuid\",\"name\":1}, \(goodJSON), 42]"
        defaults.set(Data(json.utf8), forKey: ExportPresetStore.key)
        XCTAssertEqual(ExportPresetStore(defaults: defaults).load(), [good])
    }

    func testAPresetFromAnOlderOrNewerBuildKeepsEveryFieldItCan() throws {
        let defaults = isolatedDefaults()
        let id = UUID().uuidString
        // Missing keys (an older build) and an unknown enum value (a newer build): that field resets, the rest are kept.
        let json = "[{\"id\":\"\(id)\",\"name\":\"Old\",\"settings\":{\"format\":\"png\",\"colorSpace\":\"hologram\",\"quality\":0.5}}]"
        defaults.set(Data(json.utf8), forKey: ExportPresetStore.key)
        let loaded = try XCTUnwrap(ExportPresetStore(defaults: defaults).load().first)
        XCTAssertEqual(loaded.settings.format, .png)
        XCTAssertEqual(loaded.settings.quality, 0.5)
        XCTAssertEqual(loaded.settings.colorSpace, ExportSettings().colorSpace)
        XCTAssertEqual(loaded.settings.metadata, ExportSettings().metadata, "a missing key takes the privacy-preserving default")
    }

    func testKindIsNeverStoredSoAPresetCanNeverArmOriginal() throws {
        let defaults = isolatedDefaults()
        var original = ExportSettings()
        original.kind = .original
        let store = ExportPresetStore(defaults: defaults)
        store.save([ExportPreset(id: UUID(), name: "Orig", settings: original)])
        let raw = try XCTUnwrap(defaults.data(forKey: ExportPresetStore.key))
        // The watermark has its own nested "kind"; what must be absent is the top-level settings key.
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [[String: Any]])
        let storedSettings = try XCTUnwrap(entries.first?["settings"] as? [String: Any])
        XCTAssertNil(storedSettings["kind"])
        XCTAssertEqual(store.load().first?.settings.kind, .rendered)
    }

    func testTheStoreKeepsAtMostFiftyAndDropsBlankOrRepeatedNames() {
        let defaults = isolatedDefaults()
        let store = ExportPresetStore(defaults: defaults)
        store.save((0..<60).map { preset("P\($0)") })
        XCTAssertEqual(store.load().count, ExportPresetNaming.maximumCount)
        let list = [preset("Web"), preset("web "), preset("   "), preset("Other")]
        defaults.set(try? JSONEncoder().encode(list), forKey: ExportPresetStore.key)
        XCTAssertEqual(store.load().map(\.name), ["Web", "Other"])
    }

    // MARK: naming

    func testNamingVerdicts() {
        let web = preset("Web")
        XCTAssertEqual(ExportPresetNaming.verdict(for: "  ", existing: []), .empty)
        XCTAssertEqual(ExportPresetNaming.verdict(for: "  New   one ", existing: []), .ok("New one"))
        XCTAssertEqual(ExportPresetNaming.verdict(for: "WEB", existing: [web]), .duplicate)
        // NFC: a decomposed "é" is the same name as a composed one.
        XCTAssertEqual(ExportPresetNaming.verdict(for: "Cafe\u{301}", existing: [preset("Caf\u{E9}")]), .duplicate)
        XCTAssertEqual(ExportPresetNaming.verdict(for: "Web", existing: [web], renaming: web.id), .ok("Web"), "a preset is not a duplicate of itself")
        XCTAssertEqual(ExportPresetNaming.verdict(for: "Web", existing: [web, preset("Other")], renaming: UUID()), .duplicate)
        let full = (0..<ExportPresetNaming.maximumCount).map { preset("P\($0)") }
        XCTAssertEqual(ExportPresetNaming.verdict(for: "One more", existing: full), .tooMany)
        XCTAssertNil(ExportPresetNaming.message(for: .ok("x")))
        XCTAssertNotNil(ExportPresetNaming.message(for: .duplicate))
    }

    // MARK: the model

    func testSaveRenameDeleteAndPersistence() {
        let defaults = isolatedDefaults()
        let m = model(defaults: defaults)
        m.settings.format = .png
        XCTAssertEqual(m.savePreset(named: " Press "), .ok("Press"))
        XCTAssertEqual(m.savePreset(named: "press"), .duplicate)
        XCTAssertEqual(m.presets.map(\.name), ["Press"])
        let id = m.presets[0].id
        XCTAssertEqual(m.renamePreset(id: id, to: "Print"), .ok("Print"))
        // A second model on the same defaults (the next launch) sees the same list.
        XCTAssertEqual(model(defaults: defaults).presets.map(\.name), ["Print"])
        m.deletePreset(id: id)
        XCTAssertTrue(model(defaults: defaults).presets.isEmpty)
    }

    func testASavedPresetIsNeverOriginalEvenIfTheSheetWasInOriginalMode() {
        let m = model()
        m.settings.kind = .original
        m.savePreset(named: "X")
        XCTAssertEqual(m.presets.first?.settings.kind, .rendered)
    }

    func testApplyingAPresetSetsTheSettingsAndTheSheetMatchesIt() {
        let m = model()
        let web = preset("Web") { $0.format = .jpeg; $0.quality = 0.6; $0.resize = .maxLongEdge(1600); $0.namingTemplate = "w_{name}" }
        m.settings.format = .tiff
        m.settings.kind = .original
        m.applyPreset(web)
        XCTAssertEqual(m.settings, web.settings)
        XCTAssertEqual(m.settings.kind, .rendered)
        m.savePreset(named: "Web")
        XCTAssertEqual(m.matchingPreset(for: m.settings)?.name, "Web")
        // The sheet compares what it SHOWS: the sheet-local resize can differ from the model's until Export.
        var shown = m.settings
        shown.resize = .original
        XCTAssertNil(m.matchingPreset(for: shown), "a Resize toggle switched off on screen is Custom even though the model still holds the long edge")
        m.settings.quality = 0.61
        XCTAssertNil(m.matchingPreset(for: m.settings), "any single change makes it Custom")
    }

    func testApplyingCoercesWhatThisMacCannotWriteAndKeepsEverythingElse() {
        let heicHDR = preset("HDR") { $0.format = .heic; $0.dynamicRange = .hdrPQ; $0.quality = 0.5; $0.colorSpace = .displayP3 }
        let noHDR = model(hdr: false)
        noHDR.applyPreset(heicHDR)
        XCTAssertEqual(noHDR.settings.dynamicRange, .sdr)
        XCTAssertEqual(noHDR.settings.format, .heic)
        XCTAssertEqual(noHDR.settings.quality, 0.5)
        XCTAssertEqual(noHDR.settings.colorSpace, .displayP3)
        let withHDR = model(hdr: true)
        withHDR.applyPreset(heicHDR)
        XCTAssertEqual(withHDR.settings.dynamicRange, .hdrPQ)

        let avif = preset("AVIF") { $0.format = .avif; $0.quality = 0.4 }
        let noAVIF = model(avif: false)
        noAVIF.applyPreset(avif)
        XCTAssertEqual(noAVIF.settings.format, ExportSettings().format)
        XCTAssertEqual(noAVIF.settings.quality, 0.4)
        let webp = preset("WebP") { $0.format = .webp }
        let noWebP = model(webp: false)
        noWebP.applyPreset(webp)
        XCTAssertEqual(noWebP.settings.format, ExportSettings().format)
    }

    func testCoercionIsTheSameFunctionTheLaunchPathUses() throws {
        let source = try text("Sources/Rendering/PhotoExporter.swift")
        XCTAssertTrue(source.contains("Self.coerced(stored,"), "load() must go through coerced(_:) so a preset and a launch cannot drift")
        XCTAssertTrue(try text("Sources/UI/ExportModel.swift").contains("ExportSettingsStore.coerced("))
    }

    // MARK: sheet rules

    func testResizeRuleMatchesWhatExportWrites() {
        XCTAssertEqual(ExportSheetRules.resize(useCustom: false, longEdgeText: "1234"), .original)
        XCTAssertEqual(ExportSheetRules.resize(useCustom: true, longEdgeText: "1234"), ExportResize.maxLongEdge(1234).sanitized)
        XCTAssertEqual(ExportSheetRules.resize(useCustom: true, longEdgeText: "abc"), ExportResize.maxLongEdge(2048).sanitized, "an invalid field falls back to 2048")
    }

    func testAFractionalLongEdgeRoundTripsThroughAPreset() {
        let rule = ExportSheetRules.resize(useCustom: true, longEdgeText: "1600.5")
        XCTAssertEqual(rule, ExportResize.maxLongEdge(1601).sanitized)
        var s = ExportSettings()
        s.resize = rule
        let controls = ExportSheetRules.localControls(for: s)
        XCTAssertEqual(ExportSheetRules.resize(useCustom: controls.useCustomResize, longEdgeText: controls.longEdgeText ?? ""), rule,
                       "what the sheet shows after applying a preset resolves to the same resize, so it still matches")
    }

    func testLocalControlsAreDerivedFromTheSettings() {
        var s = ExportSettings()
        XCTAssertEqual(ExportSheetRules.localControls(for: s), .init(useCustomResize: false, longEdgeText: nil, sizeLimitText: nil))
        s.resize = .maxLongEdge(1600)
        s.maxFileSizeKB = 300
        XCTAssertEqual(ExportSheetRules.localControls(for: s), .init(useCustomResize: true, longEdgeText: "1600", sizeLimitText: "300"))
    }

    // MARK: source pins

    private func text(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    func testTheSheetSeedsItsLocalControlsInOnePlace() throws {
        let view = try text("Sources/UI/ExportOptionsView.swift")
        XCTAssertEqual(view.components(separatedBy: "ExportSheetRules.localControls(").count - 1, 1, "one seeding function")
        XCTAssertTrue(view.contains("private func seedLocalControls()"))
        // Called when the sheet appears and after a preset is applied: a stale Resize toggle would overwrite the preset's resize on Export.
        XCTAssertEqual(view.components(separatedBy: "seedLocalControls()").count - 1, 3, "definition + onAppear + applyPreset")
        XCTAssertFalse(view.contains("if case .maxLongEdge(let edge) = exportModel.settings.resize.sanitized"), "no second copy of the seeding")
    }

    /// The sheet's default (Return) button is Export; while the preset-name row is open Return must belong to its field, or typing a name and
    /// pressing Return would start the export and lose the name.
    func testReturnBelongsToThePresetNameFieldWhileItIsOpen() throws {
        let view = try text("Sources/UI/ExportOptionsView.swift")
        XCTAssertTrue(view.contains("primaryIsDefault: presetNaming == nil"))
        XCTAssertTrue(view.contains(".onSubmit { commitPresetName() }"))
        XCTAssertTrue(view.contains(".onExitCommand { endPresetNaming() }"), "the name field handles Esc itself (whether that beats the footer's Cancel shortcut is a live check, D-entry)")
        XCTAssertFalse(view.contains("var matchingPreset"), "the view uses matchingPreset(for:) with the shown settings")
    }

    func testThePresetPopUpIsLabelledAsAPresetWithTheChoiceAsItsValue() throws {
        let view = try text("Sources/UI/ExportOptionsView.swift")
        XCTAssertTrue(view.contains(".accessibilityLabel(\"Export preset\")"))
        XCTAssertTrue(view.contains(".accessibilityValue(shownPreset?.name ?? \"Custom\")"))
    }

    /// "Update Preset" replaces a preset's settings with what is on screen, but only after asking (no silent overwrite from one stray click).
    func testUpdatingAPresetAsksFirstAndIsOnlyOfferedWhileCustom() throws {
        let view = try text("Sources/UI/ExportOptionsView.swift")
        XCTAssertTrue(view.contains("if shownPreset == nil, !exportModel.presets.isEmpty"), "offered only while the sheet is Custom and a preset exists")
        XCTAssertTrue(view.contains("Button(preset.name) { beginPresetUpdate(preset) }"), "a menu choice only OPENS the question")
        XCTAssertTrue(view.contains("Replace “\\(target.name)” with the current settings?"))
        // overwritePreset has exactly two callers: the duplicate-name Replace button and this confirm's Replace button.
        XCTAssertEqual(view.components(separatedBy: "exportModel.overwritePreset(id:").count - 1, 2)
        XCTAssertTrue(view.contains(".accessibilityHidden(true) // the pop-up is labelled"), "the visible Preset label is not read twice")
        // What is ON SCREEN is what gets stored: the sheet-local resize is committed first, then the preset is overwritten.
        XCTAssertTrue(view.contains("commitShownSettings()\n                        exportModel.overwritePreset(id: target.id)\n                        presetUpdateID = nil"))
        // Return must not start an export while either preset row is open.
        XCTAssertTrue(view.contains("primaryIsDefault: presetNaming == nil && presetUpdateTarget == nil"))
        XCTAssertTrue(view.contains("guard let id = presetUpdateID, shownPreset == nil else { return nil }"), "the question hides once the sheet matches a preset")
        XCTAssertTrue(view.contains("if let target = presetUpdateTarget {"), "the row and the Return gate share ONE visibility rule")
        XCTAssertTrue(view.contains(".onChange(of: shownPreset?.id) { _, now in if now != nil { presetUpdateID = nil } }"), "a match ends the question for good")
    }

    @MainActor
    func testOverwritingKeepsTheNameAndIdAndNeverStoresOriginal() {
        let m = model()
        m.settings.format = .png
        m.savePreset(named: "Keep")
        let id = m.presets[0].id
        m.settings.format = .tiff
        m.settings.kind = .original
        m.overwritePreset(id: id)
        XCTAssertEqual(m.presets.count, 1)
        XCTAssertEqual(m.presets[0].id, id)
        XCTAssertEqual(m.presets[0].name, "Keep")
        XCTAssertEqual(m.presets[0].settings.format, .tiff)
        XCTAssertEqual(m.presets[0].settings.kind, .rendered)
    }

    func testThePresetCodeNeverTouchesFiles() throws {
        for path in ["Sources/Rendering/ExportPreset.swift"] {
            let source = try text(path)
            for banned in ["FileManager", "removeItem", "moveItem", "trashItem", "write(to:"] {
                XCTAssertFalse(source.contains(banned), "\(path) must not use \(banned)")
            }
        }
    }
}

import XCTest
@testable import PhotoApp

final class EditorRailActionRulesTests: XCTestCase {
    func testRevertNeedsAnImageAndARealEdit() {
        XCTAssertTrue(EditorRailActionRules.canRevert(hasImage: true, isEffectivelyIdentity: false, loadInFlight: false))
        XCTAssertFalse(EditorRailActionRules.canRevert(hasImage: true, isEffectivelyIdentity: true, loadInFlight: false))
        XCTAssertFalse(EditorRailActionRules.canRevert(hasImage: false, isEffectivelyIdentity: false, loadInFlight: false))
        XCTAssertFalse(EditorRailActionRules.canRevert(hasImage: true, isEffectivelyIdentity: false, loadInFlight: true), "a load in flight blocks Revert")
        XCTAssertFalse(
            EditorRailActionRules.canRevert(hasImage: true, isEffectivelyIdentity: false, loadInFlight: false, isSwitchingToOriginal: true),
            "the hot swap to the original blocks Revert (the control looks off, like Undo/Redo)")
    }

    func testEnhanceIsBlockedByEachInFlightOperation() {
        XCTAssertTrue(EditorRailActionRules.canEnhance(hasImage: true, isLoadInFlight: false, isEnhancing: false, isRenameWorking: false))
        XCTAssertFalse(EditorRailActionRules.canEnhance(hasImage: false, isLoadInFlight: false, isEnhancing: false, isRenameWorking: false))
        XCTAssertFalse(EditorRailActionRules.canEnhance(hasImage: true, isLoadInFlight: true, isEnhancing: false, isRenameWorking: false))
        XCTAssertFalse(EditorRailActionRules.canEnhance(hasImage: true, isLoadInFlight: false, isEnhancing: true, isRenameWorking: false))
        XCTAssertFalse(EditorRailActionRules.canEnhance(hasImage: true, isLoadInFlight: false, isEnhancing: false, isRenameWorking: true))
    }

    func testCompareNeedsAnImageAndNotCropping() {
        let none = EditorRailActionRules.ArmedModes()
        XCTAssertTrue(EditorRailActionRules.canCompare(hasImage: true, isCropping: false, armed: none))
        XCTAssertFalse(EditorRailActionRules.canCompare(hasImage: false, isCropping: false, armed: none))
        XCTAssertFalse(EditorRailActionRules.canCompare(hasImage: true, isCropping: true, armed: none))
    }

    /// Every armed point mode blocks Compare on its own.
    func testEachArmedModeBlocksCompare() {
        var cases: [(String, EditorRailActionRules.ArmedModes)] = []
        var m = EditorRailActionRules.ArmedModes(); m.whiteBalance = true; cases.append(("whiteBalance", m))
        m = EditorRailActionRules.ArmedModes(); m.redEye = true; cases.append(("redEye", m))
        m = EditorRailActionRules.ArmedModes(); m.colorRange = true; cases.append(("colorRange", m))
        m = EditorRailActionRules.ArmedModes(); m.pointColor = true; cases.append(("pointColor", m))
        m = EditorRailActionRules.ArmedModes(); m.subject = true; cases.append(("subject", m))
        m = EditorRailActionRules.ArmedModes(); m.retouchSpot = true; cases.append(("retouchSpot", m))
        m = EditorRailActionRules.ArmedModes(); m.targeted = true; cases.append(("targeted", m))
        for (name, armed) in cases {
            XCTAssertTrue(armed.any, name)
            XCTAssertFalse(EditorRailActionRules.canCompare(hasImage: true, isCropping: false, armed: armed), name)
        }
        XCTAssertFalse(EditorRailActionRules.ArmedModes().any)
    }

    func testHistoryNeedsAnImage() {
        XCTAssertTrue(EditorRailActionRules.canShowHistory(hasImage: true))
        XCTAssertFalse(EditorRailActionRules.canShowHistory(hasImage: false))
    }

    func testUndoRedoAreBlockedDuringTheHotSwap() {
        XCTAssertTrue(EditorRailActionRules.canStepHistory(available: true, isSwitchingToOriginal: false))
        XCTAssertFalse(EditorRailActionRules.canStepHistory(available: false, isSwitchingToOriginal: false))
        XCTAssertFalse(EditorRailActionRules.canStepHistory(available: true, isSwitchingToOriginal: true), "a switch blocks Undo/Redo")
    }

    func testRailMenuAndHistoryRowsUseTheSwitchRule() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        let rail = try source("Sources/UI/EditorRailActions.swift")
        XCTAssertTrue(rail.contains("canStepHistory(available: document.canUndo, isSwitchingToOriginal: document.isSwitchingToOriginal)"))
        XCTAssertTrue(rail.contains("canStepHistory(available: document.canRedo, isSwitchingToOriginal: document.isSwitchingToOriginal)"))
        let app = try source("Sources/App/PhotoAppApp.swift")
        XCTAssertTrue(app.contains("canStepHistory(available: document.canUndo, isSwitchingToOriginal: document.isSwitchingToOriginal)"))
        XCTAssertTrue(app.contains("canStepHistory(available: document.canRedo, isSwitchingToOriginal: document.isSwitchingToOriginal)"))
        XCTAssertTrue(try source("Sources/UI/HistoryPopoverView.swift").contains(".disabled(document.isSwitchingToOriginal)"))
    }

    /// Revert reads the same switch state on every surface that decides it: the rail button, the View-menu status and the run-time context
    /// behind Photo > Revert to Original and its key.
    func testEveryRevertSurfaceReadsTheSwitchState() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        XCTAssertTrue(try source("Sources/UI/EditorRailActions.swift").contains("isSwitchingToOriginal: document.isSwitchingToOriginal)) {"))
        let content = try source("Sources/UI/ContentView.swift")
        XCTAssertEqual(content.components(separatedBy: "EditorRailActionRules.canRevert(").count - 1, 2, "two call sites in ContentView")
        XCTAssertEqual(content.components(separatedBy: "isSwitchingToOriginal: document.isSwitchingToOriginal").count - 1, 2)
    }
}

import XCTest
@testable import PhotoApp

/// Copy Settings from a Library photo's saved edits: what lands on the clipboard and how it is reported.
final class PasteSettingsCopyOutcomeTests: XCTestCase {
    func testADecodedEditFileIsCopiedWithAToast() {
        var state = EditState.identity
        state.exposureEV = 1.5
        let outcome = PasteSettingsModel.copyOutcome(read: .decoded(state), fileName: "a.jpg")
        XCTAssertEqual(outcome.state, state)
        XCTAssertEqual(outcome.feedback.kind, .done)
        XCTAssertEqual(outcome.feedback.presentation, .toast)
    }

    func testNoEditFileCopiesTheUneditedLookAndSaysSo() {
        let outcome = PasteSettingsModel.copyOutcome(read: .missing, fileName: "a.jpg")
        XCTAssertEqual(outcome.state, .identity)
        XCTAssertEqual(outcome.feedback.kind, .nothingToDo)
        XCTAssertTrue(outcome.feedback.message.contains("no saved edits"))
    }

    func testAnUnreadableEditFileCopiesNothingAndIsAnAlert() {
        let outcome = PasteSettingsModel.copyOutcome(read: .undecodable, fileName: "a.jpg")
        XCTAssertNil(outcome.state, "never silently copied as the unedited look")
        XCTAssertEqual(outcome.feedback.kind, .error)
        XCTAssertEqual(outcome.feedback.presentation, .alert)
    }

    func testThePerformerReadsASavedPhotoOnlyWhenItIsNotTheOpenOne() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let performer = try String(contentsOf: root.appendingPathComponent("Sources/UI/PhotoActionPerformer.swift"), encoding: .utf8)
        XCTAssertTrue(performer.contains("source.editKey != document.currentEditKey"))
        XCTAssertTrue(performer.contains("pasteModel.copySettings(from: source)"))
        XCTAssertTrue(performer.contains("pasteModel.copy(document.editState, fileName: document.currentFileName ?? \"photo\")"), "the open photo keeps its live state")
    }
}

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
        XCTAssertEqual(outcome.feedback.kind, .warning, "the clipboard changed, so it is not 'nothing to do'")
        XCTAssertEqual(outcome.feedback.presentation, .toast)
        XCTAssertTrue(outcome.feedback.message.contains("no saved edits"))
    }

    func testAnUnreadableEditFileCopiesNothingAndIsAnAlert() {
        let outcome = PasteSettingsModel.copyOutcome(read: .undecodable, fileName: "a.jpg")
        XCTAssertNil(outcome.state, "never silently copied as the unedited look")
        XCTAssertEqual(outcome.feedback.kind, .error)
        XCTAssertEqual(outcome.feedback.presentation, .alert)
    }

    func testAnUnreachablePhotoCopiesNothingAndIsAnAlert() {
        let outcome = PasteSettingsModel.copyOutcome(read: nil, fileName: "a.jpg")
        XCTAssertNil(outcome.state, "never copies the unedited look for a photo that cannot be found")
        XCTAssertEqual(outcome.feedback.presentation, .alert)
    }

    func testCopySourceRuleSharedByMenuAndPerformer() {
        let a = Photo(id: nil, path: "/p/a.jpg", filename: "a.jpg", fileSize: nil, importedAt: Date(timeIntervalSince1970: 0))
        let b = Photo(id: nil, path: "/p/b.jpg", filename: "b.jpg", fileSize: nil, importedAt: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(PhotoActionMenu.copySource(clicked: nil, selectedCount: 1, shown: [a], showLibrary: true)?.path, a.path)
        XCTAssertEqual(PhotoActionMenu.copySource(clicked: b, selectedCount: 3, shown: [a], showLibrary: true)?.path, b.path, "a clicked cell wins")
        // Two selected, one hidden by a filter: not a single source, so the open photo's live state is copied.
        XCTAssertNil(PhotoActionMenu.copySource(clicked: nil, selectedCount: 2, shown: [a], showLibrary: true))
        XCTAssertNil(PhotoActionMenu.copySource(clicked: nil, selectedCount: 1, shown: [a], showLibrary: false))
        XCTAssertFalse(PhotoActionMenu.isSingleCopySource(count: 2, visibleCount: 1))
    }

    @MainActor
    func testALiveCopySupersedesAPendingRead() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.jpg")
        try Data([0]).write(to: file)
        var saved = EditState.identity
        saved.exposureEV = 2
        try SidecarStore.write(saved, forPhotoAt: file)
        let model = PasteSettingsModel()
        model.copySettings(from: Photo(id: nil, path: file.path, filename: "a.jpg", fileSize: nil, importedAt: Date(timeIntervalSince1970: 0)))
        var live = EditState.identity
        live.exposureEV = -1
        model.copy(live, fileName: "open.jpg") // right after, before the read completes
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(model.copied?.state, live)
        XCTAssertEqual(model.copied?.sourceFileName, "open.jpg")
        // Without a live copy in between, the read lands.
        model.copySettings(from: Photo(id: nil, path: file.path, filename: "a.jpg", fileSize: nil, importedAt: Date(timeIntervalSince1970: 0)))
        // Poll (up to 10 s) instead of a fixed sleep: under full-suite load the detached read can take longer.
        for _ in 0..<100 where model.copied?.state != saved { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(model.copied?.state, saved)
    }

    func testThePerformerReadsASavedPhotoOnlyWhenItIsNotTheOpenOne() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let performer = try String(contentsOf: root.appendingPathComponent("Sources/UI/PhotoActionPerformer.swift"), encoding: .utf8)
        XCTAssertTrue(performer.contains("source.editKey != document.currentEditKey"))
        XCTAssertTrue(performer.contains("pasteModel.copySettings(from: source)"))
        XCTAssertTrue(performer.contains("pasteModel.copy(document.editState, fileName: document.currentFileName ?? \"photo\")"), "the open photo keeps its live state")
    }
}

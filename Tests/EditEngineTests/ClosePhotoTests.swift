import XCTest
import CoreImage
@testable import PhotoApp

/// D41: `ImageDocumentModel.closePhoto()` lets go of the open photo so a Library rename is not blocked by it. The rule under test is
/// FLUSH BEFORE CLEAR: nothing is cleared unless the edits (and history) are safely on disk.
@MainActor
final class ClosePhotoTests: XCTestCase {
    private final class Access: SidecarFolderAccessing {
        let scoped: URL
        var declinedPaths: Set<String> = []
        init(_ scoped: URL) { self.scoped = scoped }
        func resolvedURL(for folder: URL) -> URL? { nil }
        func resolveOrRequest(for folder: URL, message: String) -> SidecarFolderAccess.Outcome {
            declinedPaths.contains(folder.path) ? .declined : .granted(scoped)
        }
    }

    private var dir: URL!
    private var photoA: URL!
    private var photoB: URL!
    private var access: Access!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ClosePhotoTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        photoA = dir.appendingPathComponent("a.png")
        photoB = dir.appendingPathComponent("b.png")
        for url in [photoA!, photoB!] {
            let image = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
            try CIContext().writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        let bookmark = try dir.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        var stale = false
        let scoped = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
        access = Access(scoped)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func model() -> ImageDocumentModel { ImageDocumentModel(folderAccess: access) }

    func testClosingWithNothingOpenIsANoOp() {
        let m = model()
        XCTAssertEqual(m.closePhoto(), .nothingOpen)
        XCTAssertNil(m.currentURL)
    }

    func testCloseFlushesThePendingEditThenClearsAndRenameProvidersStopSeeingThePhoto() async throws {
        let m = model()
        await m.load(from: photoA)
        m.editState.exposureEV = 1.5 // inside the debounce window: only memory has it
        let providers = RenameProviders(openPhotoPath: { m.currentURL?.path }, busyReason: { nil })
        XCTAssertEqual(providers.openPhotoPath(), photoA.path)

        XCTAssertEqual(m.closePhoto(), .closed)

        guard case .decoded(let saved) = SidecarStore.read(forPhotoAt: photoA) else { return XCTFail("the edit was not flushed to the sidecar") }
        XCTAssertEqual(saved.exposureEV, 1.5)
        XCTAssertNil(m.currentURL)
        XCTAssertNil(m.currentImage)
        XCTAssertNil(m.currentEditKey)
        XCTAssertNil(providers.openPhotoPath())
        XCTAssertEqual(m.editState, EditState())
        XCTAssertFalse(m.canUndo)
        XCTAssertEqual(m.sidecarSaveStatus, .ok)
    }

    func testANeverEditedPhotoClosesWithoutWritingASidecar() async throws {
        let m = model()
        await m.load(from: photoA)
        XCTAssertEqual(m.closePhoto(), .closed)
        XCTAssertNil(m.currentURL)
        if case .missing = SidecarStore.read(forPhotoAt: photoA) {} else { XCTFail("closing an untouched photo must not create a sidecar") }
    }

    func testAFailedFlushKeepsThePhotoOpenWithItsEdits() async throws {
        let m = model()
        await m.load(from: photoA)
        access.declinedPaths = [dir.path]
        m.editState.exposureEV = 2
        let result = m.closePhoto()
        guard case .refused = result else { return XCTFail("expected a refusal, got \(result)") }
        XCTAssertEqual(m.currentURL, photoA)
        XCTAssertNotNil(m.currentImage)
        XCTAssertEqual(m.editState.exposureEV, 2, "the unsaved edit must survive a refused close")
        XCTAssertEqual(m.sidecarSaveStatus, .folderDeclined)
        // Once the folder is reachable again the same close succeeds and writes the edit.
        access.declinedPaths = []
        m.grantAccessAndRetrySidecarSave()
        XCTAssertEqual(m.closePhoto(), .closed)
        guard case .decoded(let saved) = SidecarStore.read(forPhotoAt: photoA) else { return XCTFail("not saved") }
        XCTAssertEqual(saved.exposureEV, 2)
    }

    func testADeclinedFolderDoesNotBlockClosingOnceNoEditIsAtStake() async throws {
        let m = model()
        await m.load(from: photoA)
        access.declinedPaths = [dir.path]
        m.editState.exposureEV = 2
        guard case .refused = m.closePhoto() else { return XCTFail("an unsaved edit must refuse") }
        m.undo() // back to the state the file already holds (nothing): the declined status stays, but nothing is at stake
        XCTAssertEqual(m.sidecarSaveStatus, .folderDeclined)
        XCTAssertEqual(m.closePhoto(), .closed)
    }

    func testCloseRefusesWhileALoadIsInFlight() async {
        let m = model()
        await m.load(from: photoA)
        var duringLoad: ImageDocumentModel.ClosePhotoResult?
        m.loadCommitProbeForTesting = { duringLoad = m.closePhoto() }
        await m.load(from: photoB)
        m.loadCommitProbeForTesting = nil
        guard case .refused? = duringLoad else { return XCTFail("a close during a load must be refused, got \(String(describing: duringLoad))") }
        XCTAssertEqual(m.currentURL, photoB)
    }

    /// Reviewer case A: persisted history restored at index N, folder declined, undo then edit lands back on index N with different state.
    func testUndoThenEditBackToTheSameHistoryIndexWhileDeclinedStillRefuses() async throws {
        let first = model()
        await first.load(from: photoA)
        first.editState.exposureEV = 1
        first.flushPendingSidecarSave()
        first.editState.contrast = 0.5
        XCTAssertEqual(first.closePhoto(), .closed)

        let m = model()
        await m.load(from: photoA) // history restored at its tip
        access.declinedPaths = [dir.path]
        m.undo()
        m.editState.contrast = 0.7 // back at the old index, different state; the save is declined
        m.saveSidecarNowForTesting(suppressErrorMessage: true)
        XCTAssertEqual(m.sidecarSaveStatus, .folderDeclined)
        guard case .refused = m.closePhoto() else { return XCTFail("the 0.7 edit would be lost") }
        XCTAssertEqual(m.editState.contrast, 0.7)
        XCTAssertEqual(m.currentURL, photoA)
    }

    /// Reviewer case B: a history at its cap trims the oldest entry, so the index no longer moves.
    func testEditsAtTheHistoryCapWhileDeclinedStillRefuse() async throws {
        let m = model()
        await m.load(from: photoA)
        for i in 1...110 {
            m.editState.exposureEV = Double(i) / 100
            m.saveSidecarNowForTesting(suppressErrorMessage: true)
        }
        XCTAssertEqual(m.sidecarSaveStatus, .ok)
        access.declinedPaths = [dir.path]
        m.editState.exposureEV = 3
        m.saveSidecarNowForTesting(suppressErrorMessage: true)
        XCTAssertEqual(m.sidecarSaveStatus, .folderDeclined)
        guard case .refused = m.closePhoto() else { return XCTFail("the capped-history edit would be lost") }
        XCTAssertEqual(m.editState.exposureEV, 3)
    }

    func testAD81RefusedSaveKeepsThePhotoOpen() async throws {
        let m = model()
        await m.load(from: photoA)
        var foreign = EditState(); foreign.exposureEV = 3
        try SidecarStore.write(foreign, forPhotoAt: photoA)
        m.editState.exposureEV = 1
        guard case .refused = m.closePhoto() else { return XCTFail("refusedNotLoaded with an edit must refuse") }
        XCTAssertEqual(m.sidecarSaveStatus, .refusedNotLoaded)
        XCTAssertEqual(m.editState.exposureEV, 1)

        try Data("{ not json".utf8).write(to: XCTUnwrap(SidecarStore.versionedSidecarURL(for: photoB, versionKey: nil)))
        await m.load(from: photoB)
        m.editState.exposureEV = 2
        guard case .refused = m.closePhoto() else { return XCTFail("refusedUnreadable with an edit must refuse") }
        XCTAssertEqual(m.sidecarSaveStatus, .refusedUnreadable)
        XCTAssertEqual(m.editState.exposureEV, 2)
    }

    func testARefusedCloseLeavesAnUnfinishedPlaceholderAlone() async throws {
        let m = model()
        await m.load(from: photoA)
        var hookRan = false
        m.willSwitchPhoto = { hookRan = true }
        access.declinedPaths = [dir.path]
        m.editState.exposureEV = 2
        guard case .refused = m.closePhoto() else { return XCTFail("expected refusal") }
        XCTAssertFalse(hookRan, "the D13 cleanup must not run on a photo that stays open")
    }

    func testReopeningRestoresThePersistedHistory() async throws {
        let m = model()
        await m.load(from: photoA)
        m.editState.exposureEV = 1
        m.flushPendingSidecarSave()
        m.editState.contrast = 0.5
        XCTAssertEqual(m.closePhoto(), .closed)
        XCTAssertEqual(m.historyEntries.count, 1, "the closed document starts a fresh, empty history")

        await m.load(from: photoA)
        XCTAssertEqual(m.editState.exposureEV, 1)
        XCTAssertEqual(m.editState.contrast, 0.5)
        XCTAssertGreaterThan(m.historyEntries.count, 1, "the closed photo's undo history comes back")
        XCTAssertTrue(m.canUndo)
    }

    func testClosingTwiceIsHarmless() async {
        let m = model()
        await m.load(from: photoA)
        XCTAssertEqual(m.closePhoto(), .closed)
        XCTAssertEqual(m.closePhoto(), .nothingOpen)
    }

    func testClosingAndThenOpeningAnotherPhotoWorks() async {
        let m = model()
        await m.load(from: photoA)
        m.editState.exposureEV = 1
        XCTAssertEqual(m.closePhoto(), .closed)
        await m.load(from: photoB)
        XCTAssertEqual(m.currentURL, photoB)
        XCTAssertEqual(m.editState, EditState())
    }

    // MARK: - Second flush (after willSwitchPhoto), write failures, false refusals

    func testAnEditMadeByTheSwitchHookIsFlushedBeforeTheClear() async throws {
        let m = model()
        await m.load(from: photoA)
        m.editState.masks = [Mask()]
        m.saveSidecarNowForTesting()
        m.willSwitchPhoto = { m.editState.masks.removeAll() } // what discardUnfinishedPlaceholders does
        XCTAssertEqual(m.closePhoto(), .closed)
        guard case .decoded(let saved) = SidecarStore.read(forPhotoAt: photoA) else { return XCTFail("no sidecar") }
        XCTAssertTrue(saved.masks.isEmpty, "the hook's edit must reach the file before the photo is cleared")
    }

    func testAHookEditThatCannotBeSavedKeepsThePhotoOpen() async throws {
        let m = model()
        await m.load(from: photoA)
        m.editState.masks = [Mask()]
        m.saveSidecarNowForTesting()
        access.declinedPaths = [dir.path]
        m.willSwitchPhoto = { m.editState.masks.removeAll() }
        guard case .refused = m.closePhoto() else { return XCTFail("an unsaved hook edit must refuse") }
        XCTAssertEqual(m.currentURL, photoA)
        XCTAssertEqual(m.sidecarSaveStatus, .folderDeclined)
    }

    func testAWriteFailureRefusesTheClose() async throws {
        let sidecar = try XCTUnwrap(SidecarStore.versionedSidecarURL(for: photoA, versionKey: nil))
        try SidecarStore.write(EditState(), forPhotoAt: photoA)
        let m = model()
        await m.load(from: photoA) // owns the existing file
        try FileManager.default.removeItem(at: sidecar)
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true) // the write must now fail
        m.editState.exposureEV = 2
        guard case .refused = m.closePhoto() else { return XCTFail("a failed write with an edit must refuse") }
        guard case .writeFailed = m.sidecarSaveStatus else { return XCTFail("expected .writeFailed, got \(m.sidecarSaveStatus)") }
        XCTAssertEqual(m.editState.exposureEV, 2)
    }

    func testALaterFailedSaveWithTheStateUnchangedDoesNotBlockTheClose() async throws {
        let m = model()
        await m.load(from: photoA)
        m.editState.exposureEV = 1
        m.saveSidecarNowForTesting() // reached the file
        access.declinedPaths = [dir.path]
        m.saveSidecarNowForTesting(suppressErrorMessage: true) // a later save fails; nothing changed since the good one
        XCTAssertEqual(m.sidecarSaveStatus, .folderDeclined)
        XCTAssertEqual(m.closePhoto(), .closed)
    }

    // MARK: - When ContentView may close (pure rule + wiring pin)

    func testRenameCloseRule() {
        let open = photoA.path
        func go(lib: Bool = true, cull: Bool = false, openPath: String? = nil, batch: [String], start: Bool = true) -> Bool {
            EditorCloseForRename.shouldClose(showLibrary: lib, cullActive: cull, openPath: openPath ?? open, batchPaths: batch, canStart: start)
        }
        XCTAssertTrue(go(batch: [open]))
        XCTAssertFalse(go(batch: [photoB.path]), "a photo outside the batch is never closed")
        XCTAssertFalse(go(lib: false, batch: [open]), "Library only")
        XCTAssertFalse(go(cull: true, batch: [open]), "Cull excluded")
        XCTAssertFalse(go(batch: [open], start: false), "no close when the rename would be refused anyway")
        XCTAssertFalse(EditorCloseForRename.shouldClose(showLibrary: true, cullActive: false, openPath: nil, batchPaths: [open], canStart: true))
    }

    func testContentViewUsesTheRuleOnlyForRenameAndUndo() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: root.appendingPathComponent("Sources/UI/ContentView.swift"), encoding: .utf8)
        XCTAssertEqual(src.components(separatedBy: "document.closePhoto()").count - 1, 1, "one close site only")
        XCTAssertEqual(src.components(separatedBy: "closeEditorPhotoIfInBatch(").count - 1, 3, "definition + rename + undo")
        XCTAssertTrue(src.contains("EditorCloseForRename.shouldClose("))
        XCTAssertTrue(src.contains("renameProviders.busyReason() == nil"))
        XCTAssertEqual(src.components(separatedBy: "closeEditorPhotoIfInBatch(paths:").count - 1, 3)
        XCTAssertTrue(src.contains("guard closeEditorPhotoIfInBatch(paths: photos.map(\\.path)"), "a refused close must skip begin")
        XCTAssertTrue(src.contains("!closeEditorPhotoIfInBatch(paths: log.moves"), "a refused close must skip undo")
        XCTAssertTrue(src.contains("renameModel.isPresentingSheet && renameModel.sheetIsVisible"), "the stale-sheet rule begin uses")
    }
}

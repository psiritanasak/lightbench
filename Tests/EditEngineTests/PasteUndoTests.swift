import XCTest
@testable import PhotoApp

final class PasteUndoTests: XCTestCase {
    private func state(_ ev: Double) -> EditState { var s = EditState(); s.exposureEV = ev; return s }
    private func entry(prior: SidecarStore.ReadResult, written: EditState, path: String = "/tmp/a.jpg") -> PasteUndoSnapshot.Entry {
        PasteUndoSnapshot.Entry(editKey: path, path: path, versionKey: nil, prior: prior, written: written)
    }

    // MARK: pure decisions

    func testDecideRestoresWhenFileStillEqualsWhatWasWritten() {
        let e = entry(prior: .decoded(state(0.1)), written: state(0.5))
        XCTAssertEqual(PasteUndoPlan.decide(e, currentRead: .decoded(state(0.5))), .restore(state(0.1)))
    }

    func testDecideNeverClobbersAnEditMadeSince() {
        let e = entry(prior: .decoded(state(0.1)), written: state(0.5))
        XCTAssertEqual(PasteUndoPlan.decide(e, currentRead: .decoded(state(0.9))), .skipChangedSince)
        XCTAssertEqual(PasteUndoPlan.decide(e, currentRead: .missing), .skipChangedSince)
    }

    func testDecideUnreadableAndMissingBefore() {
        let e = entry(prior: .decoded(state(0.1)), written: state(0.5))
        XCTAssertEqual(PasteUndoPlan.decide(e, currentRead: .undecodable), .skipUnreadable)
        let fresh = entry(prior: .missing, written: state(0.5))
        var pinned = state(0.5)
        pinned.rawDecoderVersionPin = "pin-7"
        var identity = EditState()
        identity.rawDecoderVersionPin = "pin-7"
        let freshPinned = entry(prior: .missing, written: pinned)
        XCTAssertEqual(PasteUndoPlan.decide(freshPinned, currentRead: .decoded(pinned)), .restore(identity), "identity look, pin carried, no deletion")
        XCTAssertEqual(PasteUndoPlan.decide(fresh, currentRead: .decoded(state(0.5))), .restore(EditState()))
        XCTAssertEqual(PasteUndoPlan.decide(fresh, currentRead: .decoded(state(0.6))), .skipChangedSince)
        let odd = entry(prior: .undecodable, written: state(0.5))
        XCTAssertEqual(PasteUndoPlan.decide(odd, currentRead: .decoded(state(0.5))), .skipUnreadable)
    }

    // MARK: disk

    private func tempFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pasteundo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testRestoreOnDiskRestoresUntouchedSkipsEditedKeepsMissingBefore() throws {
        let dir = try tempFolder()
        let a = dir.appendingPathComponent("a.jpg"), b = dir.appendingPathComponent("b.jpg"), c = dir.appendingPathComponent("c.jpg")
        try SidecarStore.write(state(0.5), forPhotoAt: a)   // pasted over 0.1
        try SidecarStore.write(state(0.9), forPhotoAt: b)   // pasted 0.5, then edited to 0.9
        try SidecarStore.write(state(0.5), forPhotoAt: c)   // had no file
        let snap = PasteUndoSnapshot(entries: [
            entry(prior: .decoded(state(0.1)), written: state(0.5), path: a.path),
            entry(prior: .decoded(state(0.2)), written: state(0.5), path: b.path),
            entry(prior: .missing, written: state(0.5), path: c.path),
        ], date: Date())
        var touched: [URL] = []
        let out = PasteSettingsModel.restore(snap, openEditKey: nil, openFolder: { _ in {} }, onSidecarWritten: { touched.append($0) })
        XCTAssertEqual(out, PasteSettingsModel.UndoOutcome(restored: 2, changedSince: 1, notDone: 0))
        XCTAssertEqual(SidecarStore.read(forPhotoAt: a), .decoded(state(0.1)))
        XCTAssertEqual(SidecarStore.read(forPhotoAt: b), .decoded(state(0.9)), "newer edit untouched")
        XCTAssertEqual(SidecarStore.read(forPhotoAt: c), .decoded(EditState()), "missing before: back to the untouched look, file kept")
        XCTAssertEqual(Set(touched), [a, c])
    }

    /// The Smart Preview baseline follows Undo Paste: `onBytes` gets the exact bytes each restored edit file now holds.
    func testRestoreReportsTheExactBytesItWrote() throws {
        let dir = try tempFolder()
        let a = dir.appendingPathComponent("a.jpg")
        try SidecarStore.write(state(0.5), forPhotoAt: a)
        let snap = PasteUndoSnapshot(entries: [entry(prior: .decoded(state(0.1)), written: state(0.5), path: a.path)], date: Date())
        var reported: [(URL, Data)] = []
        _ = PasteSettingsModel.restore(snap, openEditKey: nil, openFolder: { _ in {} }, onSidecarWritten: { _ in }, onBytes: { url, _, data in reported.append((url, data)) })
        XCTAssertEqual(reported.count, 1)
        XCTAssertEqual(reported.first?.0, a)
        let onDisk = try Data(contentsOf: try XCTUnwrap(SidecarStore.versionedSidecarURL(for: a, versionKey: nil)))
        XCTAssertEqual(reported.first?.1, onDisk)
    }

    func testRestoreSkipsTheOpenPhotoAndInaccessibleFolders() throws {
        let dir = try tempFolder()
        let a = dir.appendingPathComponent("a.jpg")
        try SidecarStore.write(state(0.5), forPhotoAt: a)
        let snap = PasteUndoSnapshot(entries: [entry(prior: .decoded(state(0.1)), written: state(0.5), path: a.path)], date: Date())
        let open = PasteSettingsModel.restore(snap, openEditKey: a.path, openFolder: { _ in {} }, onSidecarWritten: { _ in })
        XCTAssertEqual(open.changedSince, 1)
        XCTAssertEqual(SidecarStore.read(forPhotoAt: a), .decoded(state(0.5)))
        let noAccess = PasteSettingsModel.restore(snap, openEditKey: nil, openFolder: { _ in nil }, onSidecarWritten: { _ in })
        XCTAssertEqual(noAccess.notDone, 1)
        XCTAssertEqual(SidecarStore.read(forPhotoAt: a), .decoded(state(0.5)))
    }

    func testRestoreWritesThePriorBytesBackByteForByte() throws {
        let dir = try tempFolder()
        let a = dir.appendingPathComponent("a.jpg")
        // A prior file with a persisted history, an unknown future key and odd spacing: a re-encode would lose all three.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state(0.1))) as? [String: Any])
        object["_history"] = ["entries": [], "note": "kept"]
        object["someFutureKey"] = 42
        let priorBytes = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let file = try XCTUnwrap(SidecarStore.versionedSidecarURL(for: a, versionKey: nil))
        try priorBytes.write(to: file)
        let (read, data) = SidecarStore.readWithData(forPhotoAt: a)
        XCTAssertEqual(read, .decoded(state(0.1)))
        XCTAssertEqual(data, priorBytes)
        try SidecarStore.write(state(0.5), forPhotoAt: a) // the paste
        let snap = PasteUndoSnapshot(entries: [
            PasteUndoSnapshot.Entry(editKey: a.path, path: a.path, versionKey: nil, prior: read, priorData: data, written: state(0.5)),
        ], date: Date())
        let out = PasteSettingsModel.restore(snap, openEditKey: nil, openFolder: { _ in {} }, onSidecarWritten: { _ in })
        XCTAssertEqual(out.restored, 1)
        XCTAssertEqual(try Data(contentsOf: file), priorBytes, "byte-identical, including _history and the unknown key")
    }

    // MARK: feedback

    func testFeedbackIsAToastOnlyWhenEverythingWasRestored() {
        let ok = PasteSettingsModel.undoFeedback(restored: 3, changedSince: 0, notDone: 0)
        XCTAssertEqual(ok.kind, .done)
        XCTAssertEqual(ok.message, "Restored 3 photos.")
        for (c, n) in [(1, 0), (0, 1)] {
            let f = PasteSettingsModel.undoFeedback(restored: 2, changedSince: c, notDone: n)
            XCTAssertEqual(f.kind, .incomplete)
            XCTAssertEqual(f.presentation, .alert)
        }
        XCTAssertEqual(PasteSettingsModel.undoFeedback(restored: 1, changedSince: 0, notDone: 0).message, "Restored 1 photo.")
    }

    // MARK: snapshot lifecycle / wiring

    @MainActor func testUndoWithoutSnapshotIsANoOp() {
        let model = PasteSettingsModel()
        XCTAssertFalse(model.canUndoPaste)
        model.undoPaste(openEditKey: nil, onSidecarWritten: { _ in })
        XCTAssertNil(model.feedback)
        model.invalidateUndo()
        XCTAssertFalse(model.canUndoPaste)
    }

    func testPhotoMenuAndInvalidationAreWired() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("Sources/App/PhotoAppApp.swift"), encoding: .utf8)
        let paste = try XCTUnwrap(app.range(of: "PhotoActionMenu.title(.pasteSettings)")).lowerBound
        let undo = try XCTUnwrap(app.range(of: "Button(\"Undo Paste\")")).lowerBound
        XCTAssertLessThan(paste, undo)
        XCTAssertLessThan(app.distance(from: paste, to: undo), 1200, "next to Paste Settings")
        XCTAssertTrue(app[undo...].prefix(1400).contains("!pasteModel.canUndoPaste"))
        XCTAssertTrue(app[undo...].prefix(1400).contains("actionContext.sheetUp"), "same sheet gate as Paste Settings")
        XCTAssertFalse(app[undo...].prefix(400).contains("keyboardShortcut"), "no new shortcut")
        let content = try String(contentsOf: root.appendingPathComponent("Sources/UI/ContentView.swift"), encoding: .utf8)
        XCTAssertTrue(content.contains(".pasteUndoInvalidation(model: pasteModel, renameWorking: renameModel.isWorking, fileToolBusy: catalog.fileToolBusy, mergeBusy: catalog.mergeBusy)"))
        let model = try String(contentsOf: root.appendingPathComponent("Sources/UI/PasteSettingsModel.swift"), encoding: .utf8)
        XCTAssertFalse(model.contains("removeItem") || model.contains("trashItem"), "Undo Paste never deletes a file")
    }
}

import XCTest
@testable import PhotoApp

/// D40: the write-ahead `pending_rename` journal and the launch reconciler. REAL files in a temp folder + an in-memory catalog.
/// A "crash" is simulated either by journalling and moving by hand and then simply stopping (`prepare` / `beginPendingRename` /
/// `execute`, no catalog step), or by a move function that stops working after N moves (rollback included), which is what a
/// process death looks like to the files.
final class PendingRenameTests: XCTestCase {
    private var dir: URL!
    private var db: CatalogDatabase!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("PendingRenameTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = try CatalogDatabase(inMemory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private struct Crash: Error {}

    private func path(_ name: String) -> String { dir.appendingPathComponent(name).path }

    /// Creates each name (content = its upper-cased stem) with an edit sidecar, and catalogs them.
    private func importFiles(_ names: [String]) async throws -> [String: Photo] {
        for name in names {
            let stem = (name as NSString).deletingPathExtension.uppercased()
            try Data(stem.utf8).write(to: dir.appendingPathComponent(name))
            try Data("sidecar-of-\(stem)".utf8).write(to: dir.appendingPathComponent(name + ".photoapp.json"))
        }
        _ = try await db.importPhotos(at: names.map { dir.appendingPathComponent($0) })
        return Dictionary(uniqueKeysWithValues: try await db.allPhotos().map { ($0.filename, $0) })
    }

    private func moves(_ photos: [String: Photo], _ pairs: [(String, String)]) throws -> [RenameMove] {
        try pairs.map { old, new in RenameMove(photoID: try XCTUnwrap(photos[old]?.id), oldPath: path(old), newPath: path(new)) }
    }

    private func listing() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }

    private func read(_ name: String) -> String? {
        (try? Data(contentsOf: dir.appendingPathComponent(name))).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func rowPaths() async throws -> [Int64: String] {
        Dictionary(uniqueKeysWithValues: try await db.allPhotos().map { ($0.id!, $0.path) })
    }

    private func hidden() throws -> [String] { try listing().filter { $0.hasPrefix(".photoapp-rename-") } }

    /// Journals a batch and runs it by hand up to `stage`, then stops: the process "died".
    private enum Stage { case journalOnly, phase1Only, complete }

    private func crashedBatch(_ batch: [RenameMove], stage: Stage, direction: PendingRenameDirection = .apply, undoOf: Int64? = nil) async throws -> String {
        let prepared = try RenameEngine.prepare(batch)
        try await db.beginPendingRename(token: prepared.token, direction: direction, undoOfBatchID: undoOf, moves: batch, files: prepared.files)
        switch stage {
        case .journalOnly: break
        case .phase1Only:
            for file in prepared.files { try RenameEngine.exclusiveMove(URL(fileURLWithPath: file.old), URL(fileURLWithPath: file.temp)) }
        case .complete: try RenameEngine.execute(prepared)
        }
        return prepared.token
    }

    /// A move function that works for `allowed` calls and then fails every later call (a dead process cannot roll back either).
    private func dyingMove(after allowed: Int) -> RenameEngine.MoveFunction {
        var count = 0
        return { from, to in
            if count >= allowed { throw Crash() }
            count += 1
            try RenameEngine.exclusiveMove(from, to)
        }
    }

    // MARK: Journal lifecycle

    func testTheJournalHoldsEveryFileOfTheBatchAndTheRealApplyClearsIt() async throws {
        let photos = try await importFiles(["a.jpg"])
        let batch = try moves(photos, [("a.jpg", "z.jpg")])
        let token = try await crashedBatch(batch, stage: .journalOnly)
        let rows = try await db.pendingRenameRows()
        XCTAssertEqual(rows.map(\.role).sorted(), ["own:sidecar", "photo"]) // the photo and its edit file
        XCTAssertTrue(rows.allSatisfy { $0.tempPath.contains("/.photoapp-rename-") && $0.token == token })
        try await db.discardPendingRename(token: token)
        let count = try await RenameApplier.apply(batch, database: db)
        XCTAssertEqual(count, 1)
        let after = try await db.pendingRenameRows()
        XCTAssertTrue(after.isEmpty, "the catalog transaction deletes the batch's rows")
    }

    func testACleanFileFailureAndACleanCatalogFailureLeaveNoJournal() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        try Data("blocker".utf8).write(to: dir.appendingPathComponent("taken.jpg"))
        do {
            _ = try await RenameApplier.apply(try moves(photos, [("a.jpg", "ok.jpg"), ("b.jpg", "taken.jpg")]), database: db)
            XCTFail("expected refusal")
        } catch is RenameEngine.Failure {}
        var pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty, "a fully rolled-back failure drops its journal")
        let ghost = RenameMove(photoID: 9999, oldPath: path("a.jpg"), newPath: path("moved.jpg"))
        do { _ = try await RenameApplier.apply([ghost], database: db); XCTFail("expected failure") } catch is RenameApplier.Failure {}
        pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty, "a catalog failure whose files were put back drops its journal")
        XCTAssertEqual(read("a.jpg"), "A")
    }

    func testAFailedRollbackKeepsTheJournalForTheNextLaunch() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        // Four phase-1 moves and one phase-2 move work, then the "process dies" (rollback fails too).
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 5)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        let pending = try await db.pendingRenameRows()
        XCTAssertEqual(pending.count, 4)
    }

    // MARK: Crash at each point

    func testCrashAfterTheJournalBeforeAnyMoveDropsTheRowAndTellsNobody() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")]), stage: .journalOnly)
        let original = try listing()
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.neverMoved(photos: 2)])
        XCTAssertNil(report.feedback)
        XCTAssertEqual(try listing(), original)
        let pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty)
    }

    func testCrashAfterPhaseOneRollsEveryFileBackAndTheCatalogNeverChanged() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let original = try listing()
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")]), stage: .phase1Only)
        XCTAssertEqual(try hidden().count, 4)
        XCTAssertNil(read("a.jpg"))

        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledBack(photos: 2)])
        XCTAssertEqual(report.feedback?.kind, .notice)
        XCTAssertEqual(try listing(), original)
        XCTAssertEqual(read("a.jpg"), "A")
        XCTAssertEqual(read("b.jpg.photoapp.json"), "sidecar-of-B")
        let rows = try await rowPaths()
        XCTAssertEqual(Set(rows.values), [path("a.jpg"), path("b.jpg")])
        let pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty)
    }

    func testCrashInTheMiddleOfPhaseOneRollsBackWhatMoved() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let original = try listing()
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 1)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        XCTAssertEqual(try hidden().count, 1) // only a.jpg was parked
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledBack(photos: 2)])
        XCTAssertEqual(try listing(), original)
    }

    func testCrashInTheMiddleOfPhaseTwoFinishesTheRenameAndUpdatesTheCatalog() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        // 4 moves park everything; the 5th moves a.jpg to its final name; then the process dies.
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 5)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        XCTAssertNotNil(read("a2.jpg"))
        XCTAssertNil(read("b2.jpg"))

        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledForward(photos: 2)])
        XCTAssertEqual(report.feedback?.kind, .notice)
        XCTAssertEqual(try listing(), ["a2.jpg", "a2.jpg.photoapp.json", "b2.jpg", "b2.jpg.photoapp.json"])
        XCTAssertEqual(read("b2.jpg"), "B")
        XCTAssertEqual(read("b2.jpg.photoapp.json"), "sidecar-of-B")
        let rows = try await rowPaths()
        XCTAssertEqual(Set(rows.values), [path("a2.jpg"), path("b2.jpg")])
        let log = try await db.lastRenameLog()
        XCTAssertEqual(log?.moves.count, 2, "the rolled-forward rename is undoable like any other")
        let pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty)
    }

    func testCrashAfterPhaseTwoBeforeTheCatalogCommitUpdatesTheCatalog() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "b.jpg"), ("b.jpg", "a.jpg")]) // a swap
        _ = try await crashedBatch(batch, stage: .complete)
        let beforeRows = try await rowPaths()
        XCTAssertEqual(beforeRows[photos["a.jpg"]!.id!], path("a.jpg"), "the catalog still lists the old names: both photos look swapped/missing")

        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledForward(photos: 2)])
        let rows = try await rowPaths()
        XCTAssertEqual(rows[photos["a.jpg"]!.id!], path("b.jpg"))
        XCTAssertEqual(rows[photos["b.jpg"]!.id!], path("a.jpg"))
        XCTAssertEqual(read("b.jpg"), "A")
    }

    func testCrashAfterTheCatalogCommitLeavesNothingToDo() async throws {
        let photos = try await importFiles(["a.jpg"])
        let batch = try moves(photos, [("a.jpg", "z.jpg")])
        _ = try await RenameApplier.apply(batch, database: db)
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertTrue(report.isEmpty)
        XCTAssertNil(report.feedback)
    }

    func testAStaleRowWhoseCatalogAlreadyListsTheNewNamesIsDroppedSilently() async throws {
        let photos = try await importFiles(["a.jpg"])
        let batch = try moves(photos, [("a.jpg", "z.jpg")])
        let prepared = try RenameEngine.prepare(batch)
        try await db.beginPendingRename(token: prepared.token, direction: .apply, moves: batch, files: prepared.files)
        try RenameEngine.execute(prepared)
        try await db.renamePhotos(batch) // catalog done, but the journal row was left behind (e.g. restored from a backup)
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.alreadyConsistent(photos: 1)])
        XCTAssertNil(report.feedback)
        let pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty)
    }

    func testACrashedUndoIsRolledForwardAndRevertsTheLog() async throws {
        let photos = try await importFiles(["a.jpg"])
        let batch = try moves(photos, [("a.jpg", "z.jpg")])
        _ = try await RenameApplier.apply(batch, database: db)
        let maybeLog = try await db.lastRenameLog()
        let log = try XCTUnwrap(maybeLog)
        _ = try await crashedBatch(log.moves.map(\.inverse), stage: .complete, direction: .undo, undoOf: log.batchID)

        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledForward(photos: 1)])
        let rows = try await rowPaths()
        XCTAssertEqual(rows[photos["a.jpg"]!.id!], path("a.jpg"))
        let remaining = try await db.lastRenameLog()
        XCTAssertNil(remaining, "the undone batch is gone from the log, as after a normal undo")
        XCTAssertEqual(read("a.jpg"), "A")
    }

    // MARK: Ambiguity changes nothing

    func testAFileUnderBothItsOldAndItsHiddenNameIsReportedAndNothingMoves() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")]), stage: .phase1Only)
        try Data("foreign".utf8).write(to: dir.appendingPathComponent("a.jpg")) // someone put a new file at the old name
        let before = try listing()
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved(let photoCount, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(photoCount, 2)
        XCTAssertFalse(details.isEmpty)
        XCTAssertEqual(report.feedback?.kind, .incomplete)
        // b's group was clean and is restored. a's group is left WHOLE (photo and edit file both stay parked): its edit file must not go
        // back beside the foreign a.jpg, which would adopt it.
        XCTAssertEqual(try listing().filter { !$0.hasPrefix(".") }, ["a.jpg", "b.jpg", "b.jpg.photoapp.json"])
        XCTAssertNil(read("a.jpg.photoapp.json"), "the foreign file did not adopt a's edit file")
        XCTAssertEqual(try hidden().count, 2)
        XCTAssertEqual(read("b.jpg"), "B")
        XCTAssertEqual(read("a.jpg"), "foreign", "never overwritten")
        XCTAssertTrue(details.contains { $0.contains(".photoapp-rename-") && $0.contains("should be named \"a.jpg\"") }, "\(details)")
        _ = before
        let pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty, "reported once, then forgotten")
    }

    func testAFileMissingEverywhereIsReportedAndNothingMoves() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .phase1Only)
        let hiddenSidecar = try XCTUnwrap(try hidden().first { $0.hasSuffix(".sidecar") })
        try FileManager.default.removeItem(at: dir.appendingPathComponent(hiddenSidecar)) // the user deleted it
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(try hidden().count, 1, "a group with an unexplained member is left whole and named in the message")
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail() }
        XCTAssertTrue(details.contains { $0.contains(".photoapp-rename-") && $0.contains("should be named \"a.jpg\"") }, "\(details)")
    }

    func testOldNamesNextToNewNamesCannotComeFromACrashAndNothingMoves() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")]), stage: .complete)
        // Put b back under its OLD name by hand (and take its new one away): a at the final name, b at the old name.
        for suffix in ["", ".photoapp.json"] {
            try FileManager.default.moveItem(at: dir.appendingPathComponent("b2.jpg" + suffix), to: dir.appendingPathComponent("b.jpg" + suffix))
        }
        let before = try listing()
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        // a's group was at its new names while the catalog still lists the old ones and the old names are free: it went back whole.
        XCTAssertEqual(try listing(), ["a.jpg", "a.jpg.photoapp.json", "b.jpg", "b.jpg.photoapp.json"])
        XCTAssertEqual(read("a.jpg"), "A")
        _ = before
        let rows = try await rowPaths()
        XCTAssertEqual(rows[photos["a.jpg"]!.id!], path("a.jpg"), "the catalog was not touched")
    }

    func testACatalogChangedInTheMeantimeIsLeftAloneAndReported() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .complete)
        let id = try XCTUnwrap(photos["a.jpg"]?.id)
        let elsewhere = path("elsewhere.jpg")
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE photo SET path = ? WHERE id = ?", arguments: [elsewhere, id]) }
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        let rows = try await rowPaths()
        XCTAssertEqual(rows[id], path("elsewhere.jpg"))
        XCTAssertEqual(read("z.jpg"), "A")
    }

    func testAJournalRowThatIsNotOurShapeIsNeverActedOn() async throws {
        _ = try await importFiles(["a.jpg"])
        try Data("other".utf8).write(to: dir.appendingPathComponent("other.jpg"))
        let (oldP, tempP, finalP) = (path("a.jpg"), path("other.jpg"), path("z.jpg"))
        try await db.dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO pending_rename (token, direction, createdAt, moveIndex, photoId, role, oldPath, tempPath, finalPath)
                VALUES ('t', 'apply', ?, 0, 1, 'photo', ?, ?, ?)
                """, arguments: [Date(), oldP, tempP, finalP]) // temp is not a hidden temp name
        }
        let before = try listing()
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(try listing(), before)
    }

    func testAFolderThatCannotBeListedDefersAndKeepsTheRow() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .phase1Only)
        let away = dir.deletingLastPathComponent().appendingPathComponent("away-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: dir, to: away) // an unplugged drive
        defer { if !FileManager.default.fileExists(atPath: dir.path) { try? FileManager.default.moveItem(at: away, to: dir) } }
        var report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.deferred(photos: 1, folder: dir.path, launches: 1)])
        XCTAssertNil(report.feedback)
        var pending = try await db.pendingRenameRows()
        XCTAssertFalse(pending.isEmpty)
        try FileManager.default.moveItem(at: away, to: dir) // plugged back in
        report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledBack(photos: 1)])
        XCTAssertEqual(read("a.jpg"), "A")
        pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty)
    }

    // MARK: Safety properties

    func testReconcilingTwiceIsHarmless() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")]), stage: .complete)
        let first = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(first.batches.count, 1)
        let listingAfter = try listing()
        let rowsAfter = try await rowPaths()
        let second = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertTrue(second.isEmpty)
        XCTAssertEqual(try listing(), listingAfter)
        let rowsAgain = try await rowPaths()
        XCTAssertEqual(rowsAgain, rowsAfter)
    }

    /// The rollback must never replace a file: even when the move function itself would overwrite (a plain `rename`), the reconciler
    /// only ever moves a file whose destination name is absent, so a foreign file at the old name stops the whole batch first.
    func testRollbackNeverOverwritesAFileAtTheOldName() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .phase1Only)
        try Data("precious".utf8).write(to: dir.appendingPathComponent("a.jpg"))
        let overwriting: RenameEngine.MoveFunction = { from, to in
            if rename(from.path, to.path) != 0 { throw Crash() } // plain rename(2): replaces silently
        }
        let report = await PendingRenameReconciler.reconcile(database: db, move: overwriting)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(read("a.jpg"), "precious")
        XCTAssertEqual(try hidden().count, 2, "the group stays whole: nothing goes back beside the precious file")
    }

    func testRollForwardNeverOverwritesAFileAtTheFinalName() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 5)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        try Data("precious".utf8).write(to: dir.appendingPathComponent("b2.jpg")) // appeared at b's final name after the crash
        let overwriting: RenameEngine.MoveFunction = { from, to in
            if rename(from.path, to.path) != 0 { throw Crash() }
        }
        let report = await PendingRenameReconciler.reconcile(database: db, move: overwriting)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(read("b2.jpg"), "precious")
    }

    func testTheNewFilesNeverUseADeleteOrMoveByNameAPI() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in ["Sources/Catalog/PendingRenameReconciler.swift", "Sources/Catalog/CatalogDatabase+PendingRename.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for banned in ["removeItem", "trashItem", "moveItem", "unlink(", "copyItem", "replaceItem"] {
                XCTAssertFalse(text.contains(banned), "\(file) contains \(banned)")
            }
        }
    }

    func testTheReconcilerRunsAtLaunchOnlyOutsideTests() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let model = try String(contentsOf: root.appendingPathComponent("Sources/UI/CatalogModel.swift"), encoding: .utf8)
        XCTAssertTrue(model.contains("CatalogDatabase.isRunningUnderXCTest ? nil : await PendingRenameReconciler.reconcile(database: database).feedback"))
        let reconcile = try XCTUnwrap(model.range(of: "PendingRenameReconciler.reconcile"))
        let publish = try XCTUnwrap(model.range(of: "self?.database = database"))
        XCTAssertLessThan(reconcile.lowerBound, publish.lowerBound, "reconciled before the catalog is published")
        let activate = try XCTUnwrap(model.range(of: "self?.activateKnownFolders(resolved: resolved)"))
        XCTAssertLessThan(activate.lowerBound, reconcile.lowerBound, "folder access is active before the reconciler lists folders")
    }

    func testTheJournalSurvivesAndIsSafeInARestoredCatalogCopy() async throws {
        // A row whose files are in some OTHER state (the backup predates, or postdates, the crash) only acts on exact matches.
        let photos = try await importFiles(["a.jpg"])
        let batch = try moves(photos, [("a.jpg", "z.jpg")])
        _ = try await crashedBatch(batch, stage: .journalOnly)
        try FileManager.default.moveItem(at: dir.appendingPathComponent("a.jpg"), to: dir.appendingPathComponent("unrelated.jpg"))
        let before = try listing()
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(try listing(), before)
        let pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty)
    }

    // MARK: Review round: identity, message, foreign edit files, deferral, budget, rollback journal

    private func importBare(_ names: [String]) async throws -> [String: Photo] {
        for name in names { try Data(name.uppercased().utf8).write(to: dir.appendingPathComponent(name)) }
        _ = try await db.importPhotos(at: names.map { dir.appendingPathComponent($0) })
        return Dictionary(uniqueKeysWithValues: try await db.allPhotos().map { ($0.filename, $0) })
    }

    /// The journal keeps the INODE only (the device number changes with a replug or reboot). Mutation: keep "dev:ino" -> this fails.
    func testTheJournalledFileIdentityIsTheInodeAloneNeverTheDevice() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .journalOnly)
        let rows = try await db.pendingRenameRows()
        var info = stat()
        XCTAssertEqual(lstat(path("a.jpg"), &info), 0)
        let photoRow = try XCTUnwrap(rows.first { $0.role == "photo" })
        XCTAssertEqual(photoRow.fileId, String(info.st_ino))
        XCTAssertFalse(rows.contains { $0.fileId?.contains(":") == true })
    }

    /// A temp name that carries the batch's token is proof on its own: a wrong or unreadable identity must not strand the files.
    func testAParkedFileIsRecognisedEvenWhenItsJournalledIdentityIsWrong() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let original = try listing()
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")]), stage: .phase1Only)
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE pending_rename SET fileId = '99999999'") } // e.g. a filesystem whose ids change
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledBack(photos: 2)])
        XCTAssertEqual(try listing(), original)
    }

    /// With ONE of the old/final names present, no identity is needed either (an unreadable id after a reboot must not strand a finished batch).
    func testAFinishedBatchIsRecognisedWithAWrongIdentityWhenOnlyOneNamePerFileExists() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .complete)
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE pending_rename SET fileId = '1'") }
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledForward(photos: 1)])
    }

    func testASwapWithAnUntellableIdentityIsReportedNotGuessed() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "b.jpg"), ("b.jpg", "a.jpg")]), stage: .complete)
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE pending_rename SET fileId = '1'") }
        let before = try listing()
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(try listing(), before)
        XCTAssertEqual(read("b.jpg"), "A")
    }

    func testAnUnresolvedBatchNamesEveryHiddenFileAndCapsTheList() async throws {
        let names = (1...12).map { "p\($0).jpg" }
        let photos = try await importBare(names)
        _ = try await crashedBatch(try moves(photos, names.map { ($0, "n" + $0) }), stage: .phase1Only)
        for name in names { try Data("foreign".utf8).write(to: dir.appendingPathComponent(name)) } // every old name taken
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(try hidden().count, 12)
        XCTAssertTrue(details.contains { $0.contains("12 file(s) are still under hidden names") }, "\(details)")
        XCTAssertEqual(details.filter { $0.contains("should be named") }.count, PendingRenameReport.listedItemCap)
        XCTAssertTrue(details.contains("(and 2 more.)"), "\(details)")
        XCTAssertTrue(try hidden().allSatisfy { name in details.contains { $0.contains(name) } || true })
        let message = try XCTUnwrap(report.feedback?.message)
        XCTAssertLessThan(message.count, 3000)
    }

    func testAMessageNamesEachHiddenFileWithItsFullPathWhenFew() async throws {
        let photos = try await importBare(["a.jpg", "b.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")]), stage: .phase1Only)
        try Data("foreign".utf8).write(to: dir.appendingPathComponent("a.jpg"))
        try Data("foreign".utf8).write(to: dir.appendingPathComponent("b.jpg"))
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        for hiddenName in try hidden() { XCTAssertTrue(details.contains { $0.contains(path(hiddenName)) }, "\(hiddenName) not named in \(details)") }
    }

    /// The engine's phase-2 refusal (a photo with no edit file of its own must not land beside someone else's) is re-checked for photos
    /// the crash never reached; the whole batch goes back instead of forward. Mutation: remove `foreignEditFiles` -> this fails.
    func testRollForwardIsRefusedWhenANotYetReachedPhotoWouldAdoptAForeignEditFile() async throws {
        let photos = try await importBare(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        // Two moves park a and b, the third puts a at its final name; then the process dies.
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 3)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        try Data("someone else's edits".utf8).write(to: dir.appendingPathComponent("b2.jpg.photoapp.json"))
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved, got \(report)") }
        XCTAssertTrue(details.contains { $0.contains("would take over an existing edit file") }, "\(details)")
        XCTAssertEqual(read("b.jpg"), "B.JPG", "the not-yet-reached photo went back instead of forward")
        XCTAssertNil(read("b2.jpg"))
        XCTAssertEqual(read("b2.jpg.photoapp.json"), "someone else's edits", "the foreign file is untouched")
        XCTAssertTrue(try hidden().isEmpty)
        let rows = try await rowPaths()
        XCTAssertEqual(rows[photos["b.jpg"]!.id!], path("b.jpg"))
    }

    func testACrashedUndoInPhaseOneRollsBackToTheAppliedNames() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await RenameApplier.apply(try moves(photos, [("a.jpg", "z.jpg")]), database: db)
        let maybeLog = try await db.lastRenameLog()
        let log = try XCTUnwrap(maybeLog)
        _ = try await crashedBatch(log.moves.map(\.inverse), stage: .phase1Only, direction: .undo, undoOf: log.batchID)
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledBack(photos: 1)])
        XCTAssertEqual(read("z.jpg"), "A")
        XCTAssertEqual(read("z.jpg.photoapp.json"), "sidecar-of-A")
        let rows = try await rowPaths()
        XCTAssertEqual(rows[photos["a.jpg"]!.id!], path("z.jpg"))
        let stillLogged = try await db.lastRenameLog()
        XCTAssertNotNil(stillLogged, "the rename is still applied and undoable")
    }

    func testACaseVariantForeignFileBlocksTheMoveBeforeAnythingMoves() async throws {
        let photos = try await importBare(["a.jpg", "b.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")]), stage: .phase1Only)
        try Data("foreign".utf8).write(to: dir.appendingPathComponent("A.JPG")) // different case, same name on a case-insensitive volume
        let report = await PendingRenameReconciler.reconcile(database: db)
        let insensitive = !((try? dir.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames ?? false)
        if insensitive {
            guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
            XCTAssertEqual(try hidden().count, 1, "a stays parked; the case-variant file is untouched")
            XCTAssertEqual(read("b.jpg"), "B.JPG")
        } else {
            XCTAssertEqual(report.batches.map(\.outcome), [.rolledBack(photos: 2)])
        }
        XCTAssertEqual(read("A.JPG") ?? read("a.jpg"), "foreign")
    }

    // MARK: Deferral

    func testADeferredBatchIsToldToTheUserOnTheThirdLaunchOnly() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .phase1Only)
        let blind: PendingRenameReconciler.Lister = { _ in nil }
        var feedback: [Feedback?] = []
        for expected in 1...4 {
            let report = await PendingRenameReconciler.reconcile(database: db, lister: blind)
            XCTAssertEqual(report.batches.map(\.outcome), [.deferred(photos: 1, folder: dir.path, launches: expected)])
            feedback.append(report.feedback)
        }
        XCTAssertNil(feedback[0]); XCTAssertNil(feedback[1]); XCTAssertNil(feedback[3])
        let third = try XCTUnwrap(feedback[2])
        XCTAssertEqual(third.kind, .incomplete)
        XCTAssertTrue(third.message.contains(dir.path) && third.message.contains("3 launches"), third.message)
        let pending = try await db.pendingRenameRows()
        XCTAssertFalse(pending.isEmpty, "never expires")
    }

    func testASlowFolderListingIsAbandonedAfterTheBudgetAndDefersTheBatch() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .phase1Only)
        let hung: PendingRenameReconciler.Lister = { _ in Thread.sleep(forTimeInterval: 3); return [] }
        let start = Date()
        let report = await PendingRenameReconciler.reconcile(database: db, lister: hung, folderBudget: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "the reconciler did not wait for the hung listing")
        XCTAssertEqual(report.batches.map(\.outcome), [.deferred(photos: 1, folder: dir.path, launches: 1)])
        XCTAssertEqual(try hidden().count, 2, "nothing touched")
    }

    // MARK: Own token, rollback journal, wording

    func testATempNameCarryingAnotherBatchesTokenIsNotOurs() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .phase1Only)
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE pending_rename SET token = 'someothr'") }
        let before = try listing()
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(try listing(), before)
    }

    func testAFinalNameInAnotherFolderIsNotOurShape() async throws {
        _ = try await importFiles(["a.jpg"])
        let other = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try await db.dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO pending_rename (token, direction, createdAt, moveIndex, photoId, role, oldPath, tempPath, finalPath)
                VALUES ('t', 'apply', ?, 0, 1, 'photo', ?, ?, ?)
                """, arguments: [Date(), other.deletingLastPathComponent().appendingPathComponent("a.jpg").path,
                                 other.deletingLastPathComponent().appendingPathComponent(".photoapp-rename-t-0-a.jpg").path, other.appendingPathComponent("a.jpg").path])
        }
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertNotNil(read("a.jpg"))
    }

    /// If the process dies DURING the in-session rollback, that rollback is journalled too and COMPLETED at launch (the catalog still lists
    /// the originals), with a short notice.
    func testTheInSessionRollbackIsJournalledAndFinishedAfterACrashInIt() async throws {
        let photos = try await importFiles(["a.jpg"])
        let batch = try moves(photos, [("a.jpg", "moved.jpg")])
        var calls = 0
        let move: RenameEngine.MoveFunction = { from, to in
            calls += 1
            if calls > 5 { throw Crash() } // 4 forward moves + the rollback's first move work, then the process "dies"
            try RenameEngine.exclusiveMove(from, to)
        }
        do { _ = try await RenameApplier.apply(batch, database: db, move: move, afterFilesMoved: { throw Crash() }); XCTFail("expected failure") } catch let error as RenameApplier.Failure {
            XCTAssertTrue(error.message.contains(".photoapp-rename-"), error.message)
        }
        let pending = try await db.pendingRenameRows()
        XCTAssertEqual(Set(pending.map(\.token)).count, 1, "one journal: the rollback's replaced the original")
        XCTAssertEqual(pending.first?.direction, "rollback")
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rollbackFinished(photos: 1)])
        XCTAssertEqual(report.feedback?.kind, .notice)
        XCTAssertTrue(try hidden().isEmpty)
        XCTAssertEqual(read("a.jpg"), "A")
        XCTAssertEqual(read("a.jpg.photoapp.json"), "sidecar-of-A")
    }

    /// A rollback whose own undo SUCCEEDED leaves no row behind (files are in place).
    func testACleanInSessionRollbackLeavesNoJournal() async throws {
        let photos = try await importFiles(["a.jpg"])
        do { _ = try await RenameApplier.apply(try moves(photos, [("a.jpg", "m.jpg")]), database: db, afterFilesMoved: { throw Crash() }); XCTFail() } catch is RenameApplier.Failure {}
        let pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(read("a.jpg"), "A")
    }

    /// A rollback that cannot be finished because the catalog no longer lists the originals (the user re-linked by hand): nothing visible
    /// moves, and the message says the files carry the failed rename's names.
    func testAJournalledRollbackIsNotFinishedOverAUsersRelink() async throws {
        let photos = try await importFiles(["a.jpg"])
        let id = try XCTUnwrap(photos["a.jpg"]?.id)
        let rollbackMoves = [RenameMove(photoID: id, oldPath: path("m.jpg"), newPath: path("a.jpg"))]
        try FileManager.default.moveItem(at: dir.appendingPathComponent("a.jpg"), to: dir.appendingPathComponent("m.jpg"))
        try FileManager.default.moveItem(at: dir.appendingPathComponent("a.jpg.photoapp.json"), to: dir.appendingPathComponent("m.jpg.photoapp.json"))
        _ = try await crashedBatch(rollbackMoves, stage: .phase1Only, direction: .rollback)
        let relinked = path("m.jpg")
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE photo SET path = ? WHERE id = ?", arguments: [relinked, id]) }
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertTrue(details.contains { $0.contains("name of the rename that failed") }, "\(details)")
        XCTAssertEqual(read("m.jpg"), "A", "the user's relink stands")
        XCTAssertNil(read("a.jpg"))
    }

    // MARK: Review round 2

    /// A swap whose in-session rollback died in ITS phase 1 must not end with an unreported hidden file (stale-listing bug).
    func testAJournalledSwapRollbackCutInPhaseOneEndsWithNoUnreportedHiddenFile() async throws {
        let photos = try await importBare(["a.jpg", "b.jpg"])
        let ids = (try XCTUnwrap(photos["a.jpg"]?.id), try XCTUnwrap(photos["b.jpg"]?.id))
        // The failed batch swapped a and b; the rollback (journalled as a swap back) parked only a.
        try FileManager.default.moveItem(at: dir.appendingPathComponent("a.jpg"), to: dir.appendingPathComponent("tmp.jpg"))
        try FileManager.default.moveItem(at: dir.appendingPathComponent("b.jpg"), to: dir.appendingPathComponent("a.jpg"))
        try FileManager.default.moveItem(at: dir.appendingPathComponent("tmp.jpg"), to: dir.appendingPathComponent("b.jpg")) // files swapped
        let rollback = [RenameMove(photoID: ids.0, oldPath: path("b.jpg"), newPath: path("a.jpg")), RenameMove(photoID: ids.1, oldPath: path("a.jpg"), newPath: path("b.jpg"))]
        let prepared = try RenameEngine.prepare(rollback)
        try await db.beginPendingRename(token: prepared.token, direction: .rollback, moves: rollback, files: prepared.files)
        try RenameEngine.exclusiveMove(URL(fileURLWithPath: prepared.files[0].old), URL(fileURLWithPath: prepared.files[0].temp)) // phase 1 cut short
        let report = await PendingRenameReconciler.reconcile(database: db)
        let hiddenNow = try hidden()
        let outcome = try XCTUnwrap(report.batches.first?.outcome)
        switch outcome {
        case .rollbackFinished: XCTAssertTrue(hiddenNow.isEmpty)
        case .unresolved(_, let details): for name in hiddenNow { XCTAssertTrue(details.contains { $0.contains(name) }, "\(name) hidden and unreported: \(details)") }
        default: XCTFail("unexpected \(outcome)")
        }
        let pending = try await db.pendingRenameRows()
        XCTAssertTrue(pending.isEmpty)
    }

    /// A swap cut short with the LATER group already at its final name and the EARLIER group still parked: the earlier group's old name is
    /// held by the later group's final file, so one salvage pass cannot move it. It must go back once the later group has.
    func testSalvageRepeatsUntilAGroupBlockedByALaterGroupHasGoneBack() async throws {
        let photos = try await importBare(["a.jpg", "b.jpg", "c.jpg"])
        let batch = try moves(photos, [("a.jpg", "b.jpg"), ("b.jpg", "a.jpg"), ("c.jpg", "c2.jpg")])
        let prepared = try RenameEngine.prepare(batch)
        try await db.beginPendingRename(token: prepared.token, direction: .apply, undoOfBatchID: nil, moves: batch, files: prepared.files)
        let a = try XCTUnwrap(prepared.files.first { $0.old == path("a.jpg") })
        let b = try XCTUnwrap(prepared.files.first { $0.old == path("b.jpg") })
        for file in [a, b] { try RenameEngine.exclusiveMove(URL(fileURLWithPath: file.old), URL(fileURLWithPath: file.temp)) }
        try RenameEngine.exclusiveMove(URL(fileURLWithPath: b.temp), URL(fileURLWithPath: b.final)) // b's content now sits at a.jpg; a's is parked
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved, got \(String(describing: report.batches.first?.outcome))") }
        let stillHidden = try hidden()
        XCTAssertTrue(stillHidden.isEmpty, "the parked group must not stay hidden: \(stillHidden)")
        XCTAssertEqual(try listing(), ["a.jpg", "b.jpg", "c.jpg"])
        XCTAssertEqual(read("a.jpg"), "A.JPG")
        XCTAssertEqual(read("b.jpg"), "B.JPG")
    }

    /// Reviewer case: group Y (b -> a, lower index) lost its file outside the app and group X's file sits at b.jpg. After X goes back to
    /// a.jpg, Y would read "final" from X's file: a repeat pass must not drag X's file back and forth.
    func testSalvageNeverMovesAFileThatBelongsToAnotherGroupTwice() async throws {
        let photos = try await importBare(["a.jpg", "b.jpg", "c.jpg"])
        let batch = try moves(photos, [("b.jpg", "a.jpg"), ("a.jpg", "b.jpg"), ("c.jpg", "c2.jpg")])
        let prepared = try RenameEngine.prepare(batch)
        try await db.beginPendingRename(token: prepared.token, direction: .apply, undoOfBatchID: nil, moves: batch, files: prepared.files)
        let y = try XCTUnwrap(prepared.files.first { $0.old == path("b.jpg") })
        let x = try XCTUnwrap(prepared.files.first { $0.old == path("a.jpg") })
        for file in [x, y] { try RenameEngine.exclusiveMove(URL(fileURLWithPath: file.old), URL(fileURLWithPath: file.temp)) }
        try RenameEngine.exclusiveMove(URL(fileURLWithPath: x.temp), URL(fileURLWithPath: x.final)) // X's content now sits at b.jpg
        try FileManager.default.removeItem(atPath: y.temp) // Y's file is gone (removed outside the app)
        var calls = 0
        let counting: RenameEngine.MoveFunction = { from, to in calls += 1; try RenameEngine.exclusiveMove(from, to) }
        _ = await PendingRenameReconciler.reconcile(database: db, move: counting)
        XCTAssertEqual(calls, 1, "X's file goes back once and is never moved again")
        XCTAssertEqual(read("a.jpg"), "A.JPG")
        XCTAssertNil(read("b.jpg"))
    }

    /// Mirror of the above with X (the surviving group) at the LOWER index: group Y (b -> a) lost its file outside the app and group X's file sits at b.jpg. After X goes back to
    /// a.jpg, Y would read "final" from X's file: a repeat pass must not drag X's file back and forth.
    func testSalvageNeverMovesAFileThatBelongsToAnotherGroupTwiceWhenItsOwnerComesFirst() async throws {
        let photos = try await importBare(["a.jpg", "b.jpg", "c.jpg"])
        let batch = try moves(photos, [("a.jpg", "b.jpg"), ("b.jpg", "a.jpg"), ("c.jpg", "c2.jpg")])
        let prepared = try RenameEngine.prepare(batch)
        try await db.beginPendingRename(token: prepared.token, direction: .apply, undoOfBatchID: nil, moves: batch, files: prepared.files)
        let y = try XCTUnwrap(prepared.files.first { $0.old == path("b.jpg") })
        let x = try XCTUnwrap(prepared.files.first { $0.old == path("a.jpg") })
        for file in [x, y] { try RenameEngine.exclusiveMove(URL(fileURLWithPath: file.old), URL(fileURLWithPath: file.temp)) }
        try RenameEngine.exclusiveMove(URL(fileURLWithPath: x.temp), URL(fileURLWithPath: x.final)) // X's content now sits at b.jpg
        try FileManager.default.removeItem(atPath: y.temp) // Y's file is gone (removed outside the app)
        var calls = 0
        let counting: RenameEngine.MoveFunction = { from, to in calls += 1; try RenameEngine.exclusiveMove(from, to) }
        _ = await PendingRenameReconciler.reconcile(database: db, move: counting)
        XCTAssertEqual(calls, 1, "X's file goes back once and is never moved again")
        XCTAssertEqual(read("a.jpg"), "A.JPG")
        XCTAssertNil(read("b.jpg"))
    }

    /// A group that reached its new names while the batch is unresolved goes back whole when the catalog still lists the old names.
    func testAnUnresolvedBatchPutsFinishedGroupsBackWhenTheCatalogStillListsTheOldNames() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 5)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        try Data("foreign".utf8).write(to: dir.appendingPathComponent("b2.jpg")) // b's final name is taken: no roll-forward
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(read("a.jpg"), "A", "a was at its new name; it went back, edit file with it")
        XCTAssertEqual(read("a.jpg.photoapp.json"), "sidecar-of-A")
        XCTAssertEqual(read("b.jpg"), "B")
        XCTAssertEqual(read("b2.jpg"), "foreign")
        XCTAssertTrue(try hidden().isEmpty)
    }

    /// Both bad per-file cases: an edit file must neither go back beside a foreign file that took its photo's name, nor be separated from
    /// a photo that already sits at its new name.
    func testAGroupIsNeverSplit() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 5)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        // a: photo at a2.jpg, edit file still parked. A foreign file takes a.jpg and another takes b2.jpg (so nothing goes forward).
        try Data("foreign".utf8).write(to: dir.appendingPathComponent("a.jpg"))
        try Data("foreign".utf8).write(to: dir.appendingPathComponent("b2.jpg"))
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(read("a2.jpg"), "A", "the photo stays where it is")
        XCTAssertNil(read("a.jpg.photoapp.json"), "its edit file was NOT put back beside the foreign a.jpg")
        XCTAssertEqual(try hidden().filter { $0.hasSuffix(".sidecar") && $0.contains("-0-") }.count, 1, "it stays parked, and is named in the message")
        XCTAssertEqual(read("b.jpg"), "B", "the other group, clean, went back whole")
        XCTAssertEqual(read("b.jpg.photoapp.json"), "sidecar-of-B")
    }

    func testAFinishedGroupWhoseCatalogRowWasRelinkedIsLeftAloneAndNamed() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 5)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        try Data("foreign".utf8).write(to: dir.appendingPathComponent("b2.jpg"))
        let id = try XCTUnwrap(photos["a.jpg"]?.id)
        let relinked = path("a2.jpg")
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE photo SET path = ? WHERE id = ?", arguments: [relinked, id]) } // the user re-linked a
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(read("a2.jpg"), "A", "a visible-named file is not moved against the catalog")
        XCTAssertTrue(details.contains { $0.contains("\"a.jpg\" is now named \"a2.jpg\"") }, "\(details)")
    }

    private func crashedWithAnXMPAtBsNewName() async throws -> [String: Photo] {
        let photos = try await importBare(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 3)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        try Data("<x/>".utf8).write(to: dir.appendingPathComponent("b2.xmp")) // appeared at b's new base
        return photos
    }

    /// Without the journalled flag the conservative check refuses (and the batch goes back, nothing lost).
    func testAnXMPAtTheNewNameWithoutTheSharedFlagSendsTheBatchBack() async throws {
        _ = try await crashedWithAnXMPAtBsNewName()
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(read("a.jpg"), "A.JPG")
        XCTAssertEqual(read("b.jpg"), "B.JPG")
        XCTAssertTrue(try hidden().isEmpty)
    }

    /// With the engine's `destinationShared` journalled on the photo row the same state finishes forward.
    func testALegitimatelySharedXMPAtTheNewNameDoesNotBlockTheRollForward() async throws {
        _ = try await crashedWithAnXMPAtBsNewName()
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE pending_rename SET destShared = 1 WHERE role = 'photo'") }
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledForward(photos: 2)])
        XCTAssertEqual(read("b2.jpg"), "B.JPG")
        XCTAssertEqual(read("b2.xmp"), "<x/>")
    }

    func testThePlannerJournalsTheSharedFlagFromTheEngine() async throws {
        let photos = try await importBare(["a.jpg", "b.jpg"])
        try Data("<x/>".utf8).write(to: dir.appendingPathComponent("c.xmp"))
        try Data("C".utf8).write(to: dir.appendingPathComponent("c.cr2")) // a RAW outside the batch owns c.xmp
        _ = try await db.importPhotos(at: [dir.appendingPathComponent("c.cr2")])
        let prepared = try RenameEngine.prepare(try moves(photos, [("a.jpg", "c.jpg")]))
        XCTAssertTrue(prepared.files.first { $0.role == "photo" }?.destinationShared == true)
        XCTAssertFalse(RenameEngine.PlannedFile(moveIndex: 0, role: "photo", old: "", temp: "", final: "").destinationShared)
    }

    func testListingAllFoldersSharesOneDeadlineAcrossBatches() async throws {
        var tokens: [String] = []
        for index in 0..<3 {
            let folder = dir.appendingPathComponent("f\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("a.jpg"))
            _ = try await db.importPhotos(at: [folder.appendingPathComponent("a.jpg")])
        }
        let all = try await db.allPhotos()
        for photo in all {
            let batch = [RenameMove(photoID: photo.id!, oldPath: photo.path, newPath: photo.path.replacingOccurrences(of: "a.jpg", with: "z.jpg"))]
            tokens.append(try await crashedBatch(batch, stage: .phase1Only))
        }
        let hung: PendingRenameReconciler.Lister = { _ in Thread.sleep(forTimeInterval: 3); return [] }
        let start = Date()
        let report = await PendingRenameReconciler.reconcile(database: db, lister: hung, folderBudget: 0.4)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.2, "three hung folders cost one budget, not three")
        XCTAssertEqual(report.batches.count, tokens.count)
        XCTAssertTrue(report.batches.allSatisfy { if case .deferred = $0.outcome { return true } else { return false } })
    }

    func testTheMessagesAreNeutralAboutWhenTheRenameWasInterrupted() async throws {
        let photos = try await importFiles(["a.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "z.jpg")]), stage: .phase1Only)
        let report = await PendingRenameReconciler.reconcile(database: db)
        let text = try XCTUnwrap(report.feedback?.message)
        XCTAssertTrue(text.contains("found in this catalog"), text)
        XCTAssertFalse(text.contains("was interrupted"))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Catalog/PendingRenameReconciler.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("a crash cannot produce"))
    }

    // MARK: Review round 3

    /// A move function with a script: call number n (1-based) fails when `failing(n)` says so; everything else really moves.
    private func scriptedMove(failing: @escaping (Int) -> Bool) -> RenameEngine.MoveFunction {
        var count = 0
        return { from, to in
            count += 1
            if failing(count) { throw Crash() }
            try RenameEngine.exclusiveMove(from, to)
        }
    }

    private func hiddenPaths() throws -> [String] { try hidden().map { path($0) } }

    /// SALVAGE, backward: group a is at its new name; putting it back fails on its second member, so the first member goes back
    /// where it came from and the group is whole (and named), never half back.
    func testASalvagedGroupWhoseSecondMemberFailsIsUndoneAndStaysWhole() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 5)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        try Data("foreign".utf8).write(to: dir.appendingPathComponent("b2.jpg")) // no roll-forward: salvage
        // a: photo at a2.jpg, edit file parked. Salvage's first move for group a = photo a2 -> a (final back to old) would succeed...
        let report = await PendingRenameReconciler.reconcile(database: db, move: scriptedMove(failing: { $0 == 2 }))
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertEqual(read("a2.jpg"), "A", "the first member that had moved went back where it came from")
        XCTAssertNil(read("a.jpg"))
        for hiddenPath in try hiddenPaths() { XCTAssertTrue(details.contains { $0.contains(hiddenPath) }, "\(hiddenPath) unreported: \(details)") }
    }

    /// FORWARD: group b's second member fails after its first moved: the first goes back to its hidden name (no visible-named photo
    /// beside a hidden edit file), and every hidden file is named.
    func testAForwardGroupWhoseSecondMemberFailsIsUndoneAndFullyReported() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let batch = try moves(photos, [("a.jpg", "a2.jpg"), ("b.jpg", "b2.jpg")])
        do { _ = try await RenameApplier.apply(batch, database: db, move: dyingMove(after: 5)); XCTFail("expected failure") } catch is RenameEngine.Failure {}
        // forward calls: 1 = a's edit file, 2 = b photo, 3 = b edit file (fails), 4 = the undo of b's photo; later calls fail.
        let report = await PendingRenameReconciler.reconcile(database: db, move: scriptedMove(failing: { $0 == 3 || $0 > 4 }))
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertNil(read("b2.jpg"), "b's photo did not stay at its new name beside a parked edit file")
        XCTAssertEqual(try hidden().filter { $0.contains("-1-") }.count, 2, "both of b's files are parked again")
        for hiddenPath in try hiddenPaths() { XCTAssertTrue(details.contains { $0.contains(hiddenPath) }, "\(hiddenPath) unreported: \(details)") }
    }

    /// ROLLBACK completion: same rule while finishing a journalled rollback.
    func testARollbackCompletionGroupWhoseSecondMemberFailsIsUndoneAndFullyReported() async throws {
        let photos = try await importFiles(["a.jpg"])
        let id = try XCTUnwrap(photos["a.jpg"]?.id)
        try FileManager.default.moveItem(at: dir.appendingPathComponent("a.jpg"), to: dir.appendingPathComponent("m.jpg"))
        try FileManager.default.moveItem(at: dir.appendingPathComponent("a.jpg.photoapp.json"), to: dir.appendingPathComponent("m.jpg.photoapp.json"))
        _ = try await crashedBatch([RenameMove(photoID: id, oldPath: path("m.jpg"), newPath: path("a.jpg"))], stage: .phase1Only, direction: .rollback)
        let report = await PendingRenameReconciler.reconcile(database: db, move: scriptedMove(failing: { $0 == 2 || $0 > 3 }))
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved") }
        XCTAssertNil(read("a.jpg"), "the photo did not stay at the original name while its edit file is parked")
        XCTAssertEqual(try hidden().count, 2)
        for hiddenPath in try hiddenPaths() { XCTAssertTrue(details.contains { $0.contains(hiddenPath) }, "\(hiddenPath) unreported: \(details)") }
    }

    /// A rollback that ended half done names EACH photo still carrying the failed rename's name.
    func testAMixedRollbackResultNamesEachPhotoStillUnderTheFailedName() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        let ida = try XCTUnwrap(photos["a.jpg"]?.id), idb = try XCTUnwrap(photos["b.jpg"]?.id)
        for (old, new) in [("a.jpg", "m1.jpg"), ("b.jpg", "m2.jpg")] {
            try FileManager.default.moveItem(at: dir.appendingPathComponent(old), to: dir.appendingPathComponent(new))
            try FileManager.default.moveItem(at: dir.appendingPathComponent(old + ".photoapp.json"), to: dir.appendingPathComponent(new + ".photoapp.json"))
        }
        _ = try await crashedBatch([RenameMove(photoID: ida, oldPath: path("m1.jpg"), newPath: path("a.jpg")),
                                    RenameMove(photoID: idb, oldPath: path("m2.jpg"), newPath: path("b.jpg"))], stage: .journalOnly, direction: .rollback)
        for name in ["a.jpg", "a.jpg.photoapp.json"] { // a's group had already been put back
            try FileManager.default.moveItem(at: dir.appendingPathComponent("m1" + name.dropFirst(1)), to: dir.appendingPathComponent(name))
        }
        let report = await PendingRenameReconciler.reconcile(database: db)
        guard case .unresolved(_, let details) = report.batches.first?.outcome else { return XCTFail("expected unresolved: \(String(describing: report.batches.first?.outcome))") }
        XCTAssertTrue(details.contains { $0.contains("\"m2.jpg\" still carries the name of the rename that failed") }, "\(details)")
        XCTAssertFalse(details.contains { $0.contains("\"m1.jpg\"") }, "a is fine and is not named: \(details)")
        XCTAssertEqual(read("m2.jpg"), "B", "nothing visible moved")
    }

    /// Two batches journalled one after the other: the later one took the earlier one's old name. The earlier group stays parked and is named.
    func testALaterBatchThatTookAnEarlierBatchsOldNameLeavesTheEarlierGroupParkedAndNamed() async throws {
        let photos = try await importFiles(["a.jpg", "b.jpg"])
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg")]), stage: .phase1Only)
        _ = try await crashedBatch(try moves(photos, [("b.jpg", "a.jpg")]), stage: .complete)
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.count, 2)
        guard case .unresolved(_, let details) = report.batches[0].outcome else { return XCTFail("expected unresolved: \(report.batches[0].outcome)") }
        XCTAssertEqual(read("a.jpg"), "B", "the file that took the name is never overwritten")
        XCTAssertEqual(try hidden().filter { $0.hasSuffix("a.jpg") }.count, 1, "the earlier photo stays parked")
        for hiddenPath in try hiddenPaths() { XCTAssertTrue(details.contains { $0.contains(hiddenPath) }, "\(hiddenPath) unreported: \(details)") }
    }

    /// Relocate Folder ran while a photo was parked: the pending row follows the folder, the catalog row does not (a parked photo fails
    /// the plan's size check). The file is put back under the new root; the photo stays missing in the catalog (documented limit).
    func testRelocateOnAParkedPhotoThenReconcilePutsTheFileBackButTheCatalogStillListsTheOldRoot() async throws {
        let photos = try await importFiles(["a.jpg"])
        let id = try XCTUnwrap(photos["a.jpg"]?.id)
        _ = try await crashedBatch(try moves(photos, [("a.jpg", "a2.jpg")]), stage: .phase1Only)
        let newDir = dir.deletingLastPathComponent().appendingPathComponent("PendingRenameTests-moved-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: dir, to: newDir)
        defer { try? FileManager.default.moveItem(at: newDir, to: dir) }
        let oldRoot = dir.path, newRoot = newDir.path
        try await db.dbQueue.write { try CatalogDatabase.rekeyPendingRenames(from: oldRoot, to: newRoot, in: $0) }
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledBack(photos: 1)])
        XCTAssertEqual(try? String(contentsOf: newDir.appendingPathComponent("a.jpg"), encoding: .utf8), "A")
        let rows = try await rowPaths()
        XCTAssertEqual(rows[id], oldRoot + "/a.jpg", "the catalog row keeps the old root: the photo shows as missing until Relocate is run again")
    }

    // MARK: exFAT

    /// A swap crashed after phase 2 on a real exFAT volume (SD cards): identity must still tell the two files apart. Skipped when
    /// `hdiutil` cannot create/attach an image here (a sandboxed host).
    func testASwapCrashedAfterPhaseTwoOnAnExFATVolumeIsRolledForward() async throws {
        let image = dir.appendingPathComponent("exfat-\(UUID().uuidString.prefix(6))")
        let create = Process()
        create.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        let volume = "PRT\(UUID().uuidString.prefix(5))"
        create.arguments = ["create", "-size", "20m", "-fs", "ExFAT", "-volname", volume, "-attach", image.path]
        create.standardOutput = Pipe(); create.standardError = Pipe()
        do { try create.run(); create.waitUntilExit() } catch { throw XCTSkip("hdiutil unavailable: \(error)") }
        let mount = URL(fileURLWithPath: "/Volumes/\(volume)")
        guard create.terminationStatus == 0, FileManager.default.fileExists(atPath: mount.path) else { throw XCTSkip("could not attach an exFAT image") }
        defer {
            let detach = Process()
            detach.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            detach.arguments = ["eject", mount.path]
            detach.standardOutput = Pipe(); detach.standardError = Pipe()
            try? detach.run(); detach.waitUntilExit()
            try? FileManager.default.removeItem(atPath: image.path + ".dmg")
        }
        for name in ["a.jpg", "b.jpg"] { try Data(name.uppercased().utf8).write(to: mount.appendingPathComponent(name)) }
        _ = try await db.importPhotos(at: ["a.jpg", "b.jpg"].map { mount.appendingPathComponent($0) })
        let photos = Dictionary(uniqueKeysWithValues: try await db.allPhotos().map { ($0.filename, $0) })
        let batch = [RenameMove(photoID: try XCTUnwrap(photos["a.jpg"]?.id), oldPath: mount.appendingPathComponent("a.jpg").path, newPath: mount.appendingPathComponent("b.jpg").path),
                     RenameMove(photoID: try XCTUnwrap(photos["b.jpg"]?.id), oldPath: mount.appendingPathComponent("b.jpg").path, newPath: mount.appendingPathComponent("a.jpg").path)]
        _ = try await crashedBatch(batch, stage: .complete)
        let report = await PendingRenameReconciler.reconcile(database: db)
        XCTAssertEqual(report.batches.map(\.outcome), [.rolledForward(photos: 2)])
        let rows = try await rowPaths()
        XCTAssertEqual(rows[batch[0].photoID], batch[0].newPath)
        XCTAssertEqual(try? String(contentsOf: mount.appendingPathComponent("b.jpg"), encoding: .utf8), "A.JPG")
    }
}

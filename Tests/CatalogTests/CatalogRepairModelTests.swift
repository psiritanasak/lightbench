import GRDB
import XCTest
@testable import PhotoApp

/// The Repair Catalog sheet's model with every seam injected (check, engines, panels, scratch folder, clock): nothing here touches the real
/// catalog, Application Support or a real panel. The engines themselves are tested in `CatalogHealthTests` / `CatalogRepairTests`.
@MainActor
final class CatalogRepairModelTests: XCTestCase {
    private var dir: URL!
    private var catalog: CatalogModel!
    private var model: CatalogRepairModel!
    private var suiteName = ""
    private var checkCalls: [(path: String, thorough: Bool)] = []
    private var staged: [String] = []

    private let indexDamage = CatalogHealthResult.damaged(messages: ["wrong # of entries in index photo_path"], kind: .indexOnly)
    private let dataDamage = CatalogHealthResult.damaged(messages: ["Page 4: btreeInitPage() returns error code 11"], kind: .data)

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("CatalogRepairModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suiteName = "CatalogRepairModelTests-\(UUID().uuidString)"
        catalog = CatalogModel(database: try CatalogDatabase(inMemory: true), defaults: UserDefaults(suiteName: suiteName)!)
        model = catalog.catalogRepair
        let directory = dir!
        model.seams.catalogDirectory = { directory }
        model.seams.check = { _, _ in .healthy }
        model.seams.checkOpen = { _, _ in .healthy }
        checkCalls = []
        staged = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    // MARK: Helpers

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<600 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    private var scratchRoot: URL { dir.appendingPathComponent("Repair", isDirectory: true) }
    private var runFolders: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: scratchRoot.path)) ?? []).filter { $0.hasPrefix("run-") } }
    private var pendingURL: URL { dir.appendingPathComponent(CatalogDatabase.pendingRestoreFileName) }

    private func writeBackup(photos: Int, kind: CatalogBackupKind, at date: Date) async throws -> URL {
        let backups = CatalogDatabase.backupsDirectory(in: dir)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let source = try CatalogDatabase(inMemory: true)
        _ = try await source.importPhotos(at: (0..<photos).map { URL(fileURLWithPath: "/tmp/rm-\(date.timeIntervalSince1970)-\($0).jpg") })
        let file = backups.appendingPathComponent(CatalogDatabase.backupFileName(kind, at: date))
        _ = try await source.backUp(to: file)
        return file
    }

    /// Engines that write a result file into the scratch folder they are given, like the real ones.
    private func installStubEngines(salvageReport: SalvageReport? = nil) {
        model.seams.quickRepair = { _, scratch, _ in
            let file = scratch.appendingPathComponent("repaired.sqlite")
            try Data("q".utf8).write(to: file)
            return .repaired(RepairedCatalog(url: file, photoCount: 7, steps: []))
        }
        model.seams.salvage = { _, scratch, _ in
            let file = scratch.appendingPathComponent("salvaged.sqlite")
            try Data("s".utf8).write(to: file)
            let report = salvageReport ?? SalvageReport(
                perTable: [SalvageTableReport(name: "photo", kept: 5, lost: 2, status: .partial, note: nil)],
                orphansRemoved: 0, photoCount: 5, userAuthoredSummary: ["photos: 5 rows recovered, 2 rows lost"], notes: [])
            return SalvageOutcome(url: file, report: report)
        }
        let box = StagedBox()
        model.seams.stageRepaired = { url, scratch, catalogDir in
            box.add("repaired:\(url.lastPathComponent):\(catalogDir.lastPathComponent):\(url.deletingLastPathComponent() == scratch)")
            try? FileManager.default.removeItem(at: url)
            return CatalogFileInfo(photoCount: 7, needsMigration: false)
        }
        model.seams.stageRestore = { url, _ in
            box.add("restore:\(url.lastPathComponent)")
            return CatalogFileInfo(photoCount: 4, needsMigration: false)
        }
        stagedBox = box
    }

    private final class StagedBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }
    private var stagedBox = StagedBox()

    // MARK: Opening

    func testKnownDamageSkipsTheCheckAndOffersOptionsInOrder() async throws {
        _ = try await writeBackup(photos: 2, kind: .automatic, at: Date(timeIntervalSince1970: 1_700_000_000))
        model.seams.check = { _, _ in XCTFail("no check when the result is already known"); return .healthy }
        model.begin(initial: indexDamage, catalog: catalog)
        await waitUntil("backups listed") { self.model.backupsLoaded }
        XCTAssertTrue(model.isPresented)
        XCTAssertEqual(model.options, [.restoreBackup, .quickRepair, .salvage, .freshStart])
        XCTAssertTrue(catalog.catalogRepairBusy, "the sheet being up is a busy tool")
    }

    func testBeginWithoutAResultRunsTheCheckOnTheCatalogFile() async {
        let box = CheckBox()
        model.seams.check = { path, thorough in box.add(path, thorough); return CatalogHealthResult.damaged(messages: ["x"], kind: .data) }
        model.begin(initial: nil, thorough: true, catalog: nil) // no open database: the file-only path
        await waitUntil("finding") { self.model.finding != nil }
        let call = box.calls.first
        XCTAssertEqual(call?.0, dir.appendingPathComponent("catalog.sqlite").path)
        XCTAssertEqual(call?.1, true)
        XCTAssertEqual(model.step, .choosing)
    }

    private final class CheckBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(String, Bool)] = []
        func add(_ path: String, _ thorough: Bool) { lock.lock(); items.append((path, thorough)); lock.unlock() }
        var calls: [(String, Bool)] { lock.lock(); defer { lock.unlock() }; return items }
    }

    func testCouldNotCheckShowsACautionAndOffersNoRepair() async {
        model.seams.check = { _, _ in .couldNotCheck(reason: "database is locked") }
        model.begin(initial: nil, catalog: nil)
        await waitUntil("finding") { self.model.finding != nil }
        await waitUntil("idle") { !self.model.isWorking }
        XCTAssertEqual(model.status?.tone, .caution)
        XCTAssertTrue(model.status?.text.contains("database is locked") ?? false)
        XCTAssertEqual(model.options, [.freshStart])
    }

    func testBackupListIsNewestValidFirstAndSkipsBrokenAndDamagedCopies() async throws {
        let old = try await writeBackup(photos: 1, kind: .automatic, at: Date(timeIntervalSince1970: 1_700_000_000))
        let new = try await writeBackup(photos: 3, kind: .manual, at: Date(timeIntervalSince1970: 1_700_100_000))
        let backups = CatalogDatabase.backupsDirectory(in: dir)
        // Newest of all, but not a database: must not be offered.
        try Data("not sqlite".utf8).write(to: backups.appendingPathComponent(CatalogDatabase.backupFileName(.automatic, at: Date(timeIntervalSince1970: 1_700_200_000))))
        // A set-aside damaged catalog is never a restore source.
        _ = try await writeBackup(photos: 9, kind: .damaged, at: Date(timeIntervalSince1970: 1_700_300_000))
        model.begin(initial: dataDamage, catalog: catalog)
        await waitUntil("backups") { self.model.backupsLoaded }
        XCTAssertEqual(model.backups.map(\.url.lastPathComponent), [new.lastPathComponent, old.lastPathComponent])
        XCTAssertEqual(model.backups.map(\.photoCount), [3, 1])
        XCTAssertEqual(model.backups.map(\.kind), [.manual, .automatic])
    }

    func testStaleScratchFoldersFromACrashedRunAreRemovedAtBegin() throws {
        let stale = scratchRoot.appendingPathComponent("run-OLD", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: stale.appendingPathComponent("left-behind.sqlite"))
        let backups = CatalogDatabase.backupsDirectory(in: dir)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: backups.appendingPathComponent("catalog-20260101-000000.sqlite"))
        model.begin(initial: dataDamage, catalog: catalog)
        XCTAssertTrue(runFolders.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backups.appendingPathComponent("catalog-20260101-000000.sqlite").path), "the Backups folder is never cleaned")
    }

    // MARK: Quick repair

    func testQuickRepairStagesTheValidatedResultAndCleansUp() async {
        installStubEngines()
        model.begin(initial: indexDamage, catalog: catalog)
        model.startQuickRepair()
        await waitUntil("staged") { if case .staged = self.model.step { return true } else { return false } }
        XCTAssertEqual(stagedBox.all, ["repaired:repaired.sqlite:\(dir.lastPathComponent):true"])
        XCTAssertTrue(runFolders.isEmpty, "the scratch folder is removed after staging")
        XCTAssertNil(model.feedback, "the notice is held until the sheet closes")
        model.close()
        XCTAssertEqual(model.feedback?.kind, .notice)
        XCTAssertTrue(model.feedback?.message.contains("Quit and reopen") ?? false)
        XCTAssertTrue(model.feedback?.message.contains("7 photos") ?? false)
    }

    func testQuickRepairNotApplicableShowsTheReasonAndStagesNothing() async {
        installStubEngines()
        model.seams.quickRepair = { _, _, _ in .notApplicable("the damage is in table data") }
        model.begin(initial: indexDamage, catalog: catalog)
        model.startQuickRepair()
        await waitUntil("back to choosing") { self.model.step == .choosing && !self.model.isWorking && self.model.status?.tone == .caution }
        XCTAssertTrue(model.status?.text.contains("the damage is in table data") ?? false)
        XCTAssertTrue(model.status?.text.contains("Recover what is readable") ?? false, "steers to salvage")
        XCTAssertTrue(stagedBox.all.isEmpty)
        XCTAssertTrue(runFolders.isEmpty)
    }

    func testQuickRepairIsRefusedForNonIndexDamageWithoutRunningTheEngine() {
        installStubEngines()
        model.seams.quickRepair = { _, _, _ in XCTFail("not offered, must not run"); return .notApplicable("x") }
        model.begin(initial: dataDamage, catalog: catalog)
        model.startQuickRepair()
        XCTAssertEqual(model.step, .choosing)
    }

    // MARK: Salvage

    func testSalvageShowsTheReportAndStagesNothingWithoutConfirmation() async {
        installStubEngines()
        model.begin(initial: dataDamage, catalog: catalog)
        model.startSalvage()
        await waitUntil("review") { if case .reviewingSalvage = self.model.step { return true } else { return false } }
        guard case .reviewingSalvage(let review) = model.step else { return XCTFail("expected the review") }
        XCTAssertEqual(review.report.photoCount, 5)
        XCTAssertTrue(review.report.summaryText.contains("photos 5 of 7"))
        XCTAssertTrue(stagedBox.all.isEmpty, "nothing is staged before the user confirms")
        XCTAssertEqual(runFolders.count, 1, "the result waits in the scratch folder")
        XCTAssertTrue(model.status?.text.contains("photo count") ?? false)
        // Other entry points do nothing from the review.
        model.confirmRestore()
        model.startSalvage()
        XCTAssertTrue(stagedBox.all.isEmpty)
        model.confirmSalvage()
        await waitUntil("staged") { if case .staged = self.model.step { return true } else { return false } }
        XCTAssertEqual(stagedBox.all.count, 1)
        XCTAssertTrue(stagedBox.all[0].hasPrefix("repaired:salvaged.sqlite"))
        XCTAssertTrue(runFolders.isEmpty)
    }

    func testCancellingTheReviewDeletesTheScratchResultAndStagesNothing() async {
        installStubEngines()
        model.begin(initial: dataDamage, catalog: catalog)
        model.startSalvage()
        await waitUntil("review") { if case .reviewingSalvage = self.model.step { return true } else { return false } }
        model.cancelOrBack()
        XCTAssertEqual(model.step, .choosing)
        XCTAssertTrue(runFolders.isEmpty, "scratch cleaned on cancel")
        XCTAssertTrue(stagedBox.all.isEmpty)
    }

    func testClosingTheSheetWithAWaitingResultCleansUp() async {
        installStubEngines()
        model.begin(initial: dataDamage, catalog: catalog)
        model.startSalvage()
        await waitUntil("review") { if case .reviewingSalvage = self.model.step { return true } else { return false } }
        model.close()
        XCTAssertFalse(model.isPresented)
        XCTAssertTrue(runFolders.isEmpty)
        XCTAssertTrue(stagedBox.all.isEmpty)
        XCTAssertFalse(catalog.catalogRepairBusy)
    }

    func testCancelWhileTheEngineRunsDiscardsItsResult() async {
        installStubEngines()
        let gate = DispatchSemaphore(value: 0)
        model.seams.salvage = { _, scratch, _ in
            _ = gate.wait(timeout: .now() + 10)
            let file = scratch.appendingPathComponent("late.sqlite")
            try Data("s".utf8).write(to: file)
            return SalvageOutcome(url: file, report: SalvageReport(perTable: [], orphansRemoved: 0, photoCount: 1, userAuthoredSummary: []))
        }
        model.begin(initial: dataDamage, catalog: catalog)
        model.startSalvage()
        XCTAssertTrue(model.isWorking)
        model.close() // refused while working
        XCTAssertTrue(model.isPresented)
        model.cancelWork()
        gate.signal()
        await waitUntil("discarded") { !self.model.isWorking }
        XCTAssertEqual(model.step, .choosing)
        XCTAssertTrue(runFolders.isEmpty)
        XCTAssertTrue(stagedBox.all.isEmpty)
        XCTAssertTrue(model.status?.text.contains("Cancelled") ?? false)
    }

    func testSalvageFailureLeavesNoScratch() async {
        installStubEngines()
        model.seams.salvage = { _, _, _ in throw CatalogDatabaseError(message: "boom") }
        model.begin(initial: dataDamage, catalog: catalog)
        model.startSalvage()
        await waitUntil("failed") { !self.model.isWorking && self.model.status?.tone == .error }
        XCTAssertTrue(model.status?.text.contains("boom") ?? false)
        XCTAssertTrue(runFolders.isEmpty)
    }

    // MARK: Restore

    func testRestoreNeedsTheConfirmationStepAndSaysWhatIsLost() async throws {
        installStubEngines()
        let backup = try await writeBackup(photos: 4, kind: .automatic, at: Date(timeIntervalSince1970: 1_700_000_000))
        model.begin(initial: dataDamage, catalog: catalog)
        await waitUntil("backups") { self.model.backupsLoaded }
        let entry = try XCTUnwrap(model.backups.first)
        model.confirmRestore() // no choice made yet
        XCTAssertTrue(stagedBox.all.isEmpty)
        model.chooseBackup(entry)
        XCTAssertEqual(model.step, .confirmingRestore(entry))
        XCTAssertTrue(stagedBox.all.isEmpty, "choosing is not confirming")
        model.confirmRestore()
        await waitUntil("staged") { if case .staged = self.model.step { return true } else { return false } }
        XCTAssertEqual(stagedBox.all, ["restore:\(backup.lastPathComponent)"])
        model.close()
        XCTAssertTrue(model.feedback?.message.contains("4 photos") ?? false)
    }

    func testRealEngineRestoreStagesTheBackupForNextLaunch() async throws {
        let backup = try await writeBackup(photos: 3, kind: .automatic, at: Date(timeIntervalSince1970: 1_700_000_000))
        model.begin(initial: dataDamage, catalog: catalog)
        await waitUntil("backups") { self.model.backupsLoaded }
        model.chooseBackup(try XCTUnwrap(model.backups.first))
        model.confirmRestore()
        await waitUntil("staged") { if case .staged = self.model.step { return true } else { return false } }
        XCTAssertEqual(try CatalogDatabase.inspectCatalogFile(at: pendingURL).photoCount, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path), "the backup itself is untouched")
    }

    func testEarlierPendingRestoreIsNeverReplacedSilently() async throws {
        installStubEngines()
        try Data("earlier".utf8).write(to: pendingURL)
        let liveCatalog = dir.appendingPathComponent("catalog.sqlite")
        try Data("live-catalog-bytes".utf8).write(to: liveCatalog)
        let backup = try await writeBackup(photos: 2, kind: .automatic, at: Date(timeIntervalSince1970: 1_700_000_000))
        let otherBackup = try await writeBackup(photos: 1, kind: .manual, at: Date(timeIntervalSince1970: 1_700_500_000))
        let before = [liveCatalog, backup, otherBackup].map { try? Data(contentsOf: $0) }
        model.begin(initial: dataDamage, catalog: catalog)
        await waitUntil("backups") { self.model.backupsLoaded }
        let entry = try XCTUnwrap(model.backups.first { $0.url == backup })
        model.chooseBackup(entry)
        model.confirmRestore()
        XCTAssertEqual(model.step, .pendingConflict(.restore(entry)))
        XCTAssertTrue(stagedBox.all.isEmpty)
        // Keep it: nothing changes.
        model.keepEarlierRestore()
        XCTAssertEqual(try Data(contentsOf: pendingURL), Data("earlier".utf8))
        XCTAssertTrue(stagedBox.all.isEmpty)
        // Discard on purpose: the earlier file goes and the restore is staged.
        model.chooseBackup(entry)
        model.confirmRestore()
        model.discardEarlierRestoreAndContinue()
        await waitUntil("staged") { if case .staged = self.model.step { return true } else { return false } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingURL.path))
        XCTAssertEqual(stagedBox.all.count, 1)
        XCTAssertEqual([liveCatalog, backup, otherBackup].map { try? Data(contentsOf: $0) }, before,
                       "discarding the earlier restore deletes only that file: the catalog and every backup are byte-identical")
    }

    func testPendingRestoreDuringASalvageKeepsTheResultUntilTheUserDecides() async throws {
        installStubEngines()
        try Data("earlier".utf8).write(to: pendingURL)
        model.begin(initial: dataDamage, catalog: catalog)
        model.startSalvage()
        await waitUntil("review") { if case .reviewingSalvage = self.model.step { return true } else { return false } }
        model.confirmSalvage()
        guard case .pendingConflict(.repaired(let url, _, _)) = model.step else { return XCTFail("expected a conflict, got \(model.step)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the recovered copy waits while the user decides")
        model.keepEarlierRestore()
        XCTAssertTrue(runFolders.isEmpty, "keeping the earlier restore drops the new result")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingURL.path))
        XCTAssertTrue(stagedBox.all.isEmpty)
    }

    func testEngineSaysRestoreAlreadyPendingBecomesTheSameConflict() async {
        installStubEngines()
        model.seams.stageRepaired = { _, _, _ in throw CatalogRepairError.restoreAlreadyPending }
        model.begin(initial: indexDamage, catalog: catalog)
        model.startQuickRepair()
        await waitUntil("conflict") { if case .pendingConflict = self.model.step { return true } else { return false } }
    }

    func testNotInScratchIsAnErrorAndCleansUp() async {
        installStubEngines()
        model.seams.stageRepaired = { _, _, _ in throw CatalogRepairError.notInScratch }
        model.begin(initial: indexDamage, catalog: catalog)
        model.startQuickRepair()
        await waitUntil("failed") { self.model.step == .choosing && self.model.status?.tone == .error }
        XCTAssertTrue(model.status?.text.contains("isn't one this repair made") ?? false)
        XCTAssertTrue(runFolders.isEmpty)
    }

    func testFinderRevealUsesTheSeam() {
        let revealed = URLBox()
        model.seams.revealInFinder = { revealed.url = $0 }
        model.showDamagedCatalogInFinder()
        XCTAssertEqual(revealed.url, dir.appendingPathComponent("catalog.sqlite"))
    }

    private func stageOne() async {
        installStubEngines()
        model.seams.quitRetryDelay = nil
        model.begin(initial: indexDamage, catalog: catalog)
        model.startQuickRepair()
        await waitUntil("staged") { if case .staged = self.model.step { return true } else { return false } }
    }

    func testQuitNowClosesTheSheetAndQuitsOnlyAfterOnDismiss() async {
        await stageOne()
        let pending = dir.appendingPathComponent(CatalogDatabase.pendingRestoreFileName)
        try? Data("staged".utf8).write(to: pending)
        var quits = 0
        var presentedAtQuit: Bool?
        model.seams.quit = { quits += 1; presentedAtQuit = self.model.isPresented }
        model.quitNow()
        XCTAssertFalse(model.isPresented)
        XCTAssertFalse(catalog.catalogRepairBusy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path), "closing for a quit must not delete the staged file")
        let turn = expectation(description: "turn")
        DispatchQueue.main.async { turn.fulfill() }
        await fulfillment(of: [turn], timeout: 2)
        XCTAssertEqual(quits, 0, "no quit before the sheet's onDismiss ran")
        model.sheetDidDismiss()
        XCTAssertEqual(quits, 0, "the quit runs on the next turn, not inside onDismiss")
        let next = expectation(description: "next")
        DispatchQueue.main.async { DispatchQueue.main.async { next.fulfill() } }
        await fulfillment(of: [next], timeout: 2)
        XCTAssertEqual(quits, 1)
        XCTAssertEqual(presentedAtQuit, false)
        model.sheetDidDismiss()
        XCTAssertFalse(model.quitAfterDismiss)
    }

    func testQuitNowPostsNoStagedNoticeButDoneDoes() async {
        await stageOne()
        model.quitNow()
        XCTAssertNil(model.feedback, "the quit path must not attach a must-read alert")
        await stageOne2()
        model.close()
        XCTAssertEqual(model.feedback?.kind, .notice)
        XCTAssertTrue(model.feedback?.message.contains("Quit and reopen") ?? false)
    }

    private func stageOne2() async {
        model.begin(initial: indexDamage, catalog: catalog)
        model.startQuickRepair()
        await waitUntil("staged again") { if case .staged = self.model.step { return true } else { return false } }
    }

    func testQuitNowOutsideTheStagedStepDoesNothing() {
        model.begin(initial: indexDamage, catalog: catalog)
        var quits = 0
        model.seams.quit = { quits += 1 }
        model.seams.quitRetryDelay = nil
        model.quitNow()
        model.sheetDidDismiss()
        XCTAssertTrue(model.isPresented)
        XCTAssertFalse(model.quitAfterDismiss)
        XCTAssertEqual(quits, 0)
    }

    func testQuitNowSourcePins() throws {
        let text = try source("Sources/UI/CatalogRepairModel.swift")
        guard let start = text.range(of: "func quitNow()") else { return XCTFail("quitNow missing") }
        let body = String(text[start.lowerBound...].prefix(260))
        XCTAssertTrue(body.contains("guard case .staged = step"))
        XCTAssertTrue(body.contains("close()"))
        XCTAssertFalse(body.contains("seams.quit"), "quitNow never calls the quit seam itself")
        XCTAssertFalse(body.contains("terminate"))
        let view = try source("Sources/UI/CatalogRepairSheetView.swift")
        XCTAssertTrue(view.contains("onDismiss: { model.sheetDidDismiss() }"))
    }

    @MainActor private final class URLBox { var url: URL? }

    // MARK: Catalog health integration

    private func corruption() -> DatabaseError { DatabaseError(resultCode: .SQLITE_CORRUPT, message: "database disk image is malformed") }

    func testOnlyCorruptionErrorsRaiseTheAlertAndOnlyOncePerSession() {
        catalog.noteDatabaseError(DatabaseError(resultCode: .SQLITE_BUSY, message: "database is locked"))
        catalog.noteDatabaseError(DatabaseError(resultCode: .SQLITE_CONSTRAINT, message: "UNIQUE failed"))
        catalog.noteDatabaseError(CatalogDatabaseError(message: "malformed JSON in the message"))
        XCTAssertEqual(catalog.catalogHealth, .healthy)
        XCTAssertTrue(catalog.postedFeedback.isEmpty)
        catalog.noteDatabaseError(corruption())
        catalog.noteDatabaseError(DatabaseError(resultCode: .SQLITE_NOTADB, message: "file is not a database"))
        XCTAssertEqual(catalog.catalogHealth, .suspected)
        XCTAssertEqual(catalog.postedFeedback.count, 1, "one alert per session")
        let alert = catalog.postedFeedback[0]
        XCTAssertEqual(alert.kind, .error)
        XCTAssertEqual(alert.action, .openCatalogRepair)
        XCTAssertTrue(alert.message.contains("may be damaged"))
    }

    func testBackgroundCheckIsSilentWhenHealthyOrUnableToRun() async {
        catalog.healthSeams.catalogFilePath = { "/x/catalog.sqlite" }
        catalog.healthSeams.checkOpen = { _, _ in .healthy }
        await catalog.startBackgroundHealthCheck()?.value
        XCTAssertEqual(catalog.catalogHealth, .healthy)
        XCTAssertTrue(catalog.postedFeedback.isEmpty)
        XCTAssertNotNil(catalog.preferences.lastCatalogHealthCheck, "a check that ran is stamped")

        let other = CatalogModel(database: try! CatalogDatabase(inMemory: true), defaults: UserDefaults(suiteName: suiteName)!)
        other.preferences.lastCatalogHealthCheck = nil
        other.healthSeams.catalogFilePath = { "/x/catalog.sqlite" }
        other.healthSeams.checkOpen = { _, _ in .couldNotCheck(reason: "database is locked") }
        await other.startBackgroundHealthCheck()?.value
        XCTAssertTrue(other.postedFeedback.isEmpty, "could-not-check never alerts")
        XCTAssertNil(other.preferences.lastCatalogHealthCheck, "and is retried next launch")
        guard case .couldNotCheck = other.catalogHealth else { return XCTFail("expected couldNotCheck, got \(other.catalogHealth)") }
    }

    func testBackgroundCheckRespectsTheDailyStamp() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        catalog.healthSeams.now = { now }
        catalog.healthSeams.catalogFilePath = { "/x/catalog.sqlite" }
        catalog.healthSeams.checkOpen = { _, _ in XCTFail("not due"); return .healthy }
        catalog.preferences.lastCatalogHealthCheck = now.addingTimeInterval(-3600)
        XCTAssertNil(catalog.startBackgroundHealthCheck())
    }

    func testDamagedBackgroundResultAlertsOnceAndBlocksPruning() async {
        catalog.healthSeams.catalogFilePath = { "/x/catalog.sqlite" }
        catalog.healthSeams.checkOpen = { _, _ in CatalogHealthResult.damaged(messages: ["Page 2: bad"], kind: .data) }
        catalog.preferences.lastCatalogHealthCheck = nil
        await catalog.startBackgroundHealthCheck()?.value
        await catalog.performHealthCheck(thorough: false)
        XCTAssertEqual(catalog.postedFeedback.count, 1)
        XCTAssertEqual(catalog.catalogHealth, .damaged(messages: ["Page 2: bad"], kind: .data))
        XCTAssertTrue(catalog.catalogHealth.skipsPruning)
    }

    func testBackUpNowPrunesOnlyWhileTheCatalogIsHealthy() async throws {
        let backups = dir.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let source = try CatalogDatabase(inMemory: true)
        let seed = backups.appendingPathComponent("seed.sqlite")
        _ = try await source.backUp(to: seed)
        let oldNames = (1...3).map { CatalogDatabase.backupFileName(.manual, at: Date(timeIntervalSince1970: 1_600_000_000 + Double($0) * 86_400)) }
        for name in oldNames { try FileManager.default.copyItem(at: seed, to: backups.appendingPathComponent(name)) }
        catalog.preferences.backupsToKeep = 1

        catalog.applyHealth(.databaseError(isCorruption: true), alert: false)
        _ = await catalog.backUpNow(into: backups)
        XCTAssertTrue(oldNames.allSatisfy { FileManager.default.fileExists(atPath: backups.appendingPathComponent($0).path) }, "nothing is pruned while troubled")

        catalog.applyHealth(.checkFinished(.healthy, thorough: true), alert: false)
        XCTAssertEqual(catalog.catalogHealth, .healthy)
        _ = await catalog.backUpNow(into: backups)
        XCTAssertFalse(oldNames.contains { FileManager.default.fileExists(atPath: backups.appendingPathComponent($0).path) }, "pruned again once healthy")
    }

    func testOnDemandCheckReportsHealthyAsANoticeAndReleasesTheBusyFlag() async {
        catalog.healthSeams.catalogFilePath = { "/x/catalog.sqlite" }
        let thorough = CheckBox()
        catalog.healthSeams.checkOpen = { _, t in thorough.add("open", t); return .healthy }
        await catalog.checkCatalogHealthOnDemand()
        XCTAssertEqual(thorough.calls.first?.1, true, "the menu item runs the thorough check")
        XCTAssertEqual(catalog.postedFeedback.last?.kind, .notice)
        XCTAssertTrue(catalog.postedFeedback.last?.message.contains("integrity") ?? false)
        XCTAssertFalse(catalog.catalogRepairBusy)
        XCTAssertFalse(catalog.repairRequested)
    }

    func testOnDemandCouldNotCheckIsAQuietInfoAndOpensNothing() async {
        catalog.healthSeams.catalogFilePath = { "/x/catalog.sqlite" }
        catalog.healthSeams.checkOpen = { _, _ in .couldNotCheck(reason: "disk I/O error") }
        await catalog.checkCatalogHealthOnDemand()
        XCTAssertEqual(catalog.postedFeedback.last?.kind, .nothingToDo)
        XCTAssertEqual(catalog.postedFeedback.last?.presentation, .toast)
        XCTAssertTrue(catalog.postedFeedback.last?.message.contains("Could not check right now: disk I/O error") ?? false)
        XCTAssertFalse(catalog.repairRequested)
        XCTAssertFalse(catalog.catalogHealth.isTroubled)
    }

    func testOnDemandDamageOpensTheSheetInsteadOfAnAlert() async {
        catalog.healthSeams.catalogFilePath = { "/x/catalog.sqlite" }
        catalog.healthSeams.checkOpen = { _, _ in CatalogHealthResult.damaged(messages: ["x"], kind: .indexOnly) }
        await catalog.checkCatalogHealthOnDemand()
        XCTAssertTrue(catalog.repairRequested)
        XCTAssertTrue(catalog.postedFeedback.isEmpty, "the sheet is the message")
        XCTAssertEqual(catalog.knownDamagedResult, .damaged(messages: ["x"], kind: .indexOnly))
        XCTAssertFalse(catalog.catalogRepairBusy)
    }

    func testRepairBusyReachesEveryGate() {
        XCTAssertFalse(catalog.toolSheetIsBusy)
        catalog.catalogRepairBusy = true
        XCTAssertTrue(catalog.fileToolBusy)
        XCTAssertTrue(catalog.toolSheetIsBusy)
        XCTAssertTrue(catalog.toolSheetIsBusyExceptRelocate)
        XCTAssertTrue(catalog.toolSheetIsBusyExceptDropImport)
        XCTAssertNotNil(RenameBusyState(isCatalogRepairBusy: true).reason)
        XCTAssertNil(RenameBusyState().reason)
    }

    // MARK: In-session checks go through the open queue (no SQLITE_BUSY for the app's own writes)

    private func makeLiveCatalog() throws -> (CatalogDatabase, URL) {
        let file = dir.appendingPathComponent("live-\(UUID().uuidString).sqlite")
        return (try CatalogDatabase(path: file.path), file)
    }

    func testASecondConnectionCheckMakesTheAppsOwnWriteFailBusyWhichIsWhyInSessionChecksUseTheOpenQueue() throws {
        let (db, file) = try makeLiveCatalog()
        try db.dbQueue.write { try $0.execute(sql: "CREATE TABLE probe(x INTEGER)") }
        var writeError: Error?
        let result = CatalogHealth.check(atPath: file.path, duringCheck: {
            do { try db.dbQueue.write { try $0.execute(sql: "INSERT INTO probe VALUES (1)") } } catch { writeError = error }
        })
        XCTAssertEqual(result, .healthy)
        // Measured here: the write fails at once ("SQLite error 10 ... BEGIN IMMEDIATE TRANSACTION" in this run); the reviewer expected BUSY. Either way
        // the app's write is lost, so the exact code is not asserted.
        XCTAssertNotNil(writeError, "the hazard this design avoids: a write while a second connection checks the live file fails")
    }

    func testCheckThroughTheOpenQueueLetsAConcurrentWriteWaitAndSucceed() throws {
        let (db, _) = try makeLiveCatalog()
        try db.dbQueue.write { try $0.execute(sql: "CREATE TABLE probe(x INTEGER)") }
        let done = DispatchSemaphore(value: 0)
        let outcome = ResultBox()
        let result = CatalogHealth.check(using: db.dbQueue, duringCheck: {
            db.dbQueue.asyncWrite({ try $0.execute(sql: "INSERT INTO probe VALUES (1)") }, completion: { _, r in
                outcome.set(r); done.signal()
            })
        })
        XCTAssertEqual(result, .healthy)
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(outcome.succeeded, "a write issued while the check runs waits its turn instead of failing")
        XCTAssertEqual(try db.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM probe") }, 1)
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var ok = false
        func set(_ result: Result<Void, Error>) { lock.lock(); if case .success = result { ok = true }; lock.unlock() }
        var succeeded: Bool { lock.lock(); defer { lock.unlock() }; return ok }
    }

    func testCheckThroughTheOpenQueueClassifiesLikeThePathCheck() throws {
        let (db, _) = try makeLiveCatalog()
        XCTAssertEqual(CatalogHealth.check(using: db.dbQueue, thorough: true), .healthy)
        let bare = try DatabaseQueue()
        guard case .damaged(_, let kind) = CatalogHealth.check(using: bare) else { return XCTFail("a database without catalog tables is not healthy") }
        XCTAssertEqual(kind, .unreadable)
    }

    func testOpenCatalogChecksUseTheOpenQueueAndNeverTheFilePath() async {
        catalog.healthSeams.catalogFilePath = { "/x/catalog.sqlite" }
        catalog.healthSeams.check = { _, _ in XCTFail("a second connection on the live file"); return .healthy }
        let opened = CheckBox()
        catalog.healthSeams.checkOpen = { _, t in opened.add("open", t); return .healthy }
        await catalog.performHealthCheck(thorough: false)
        XCTAssertEqual(opened.calls.count, 1)
        // The sheet's own check too.
        model.seams.check = { _, _ in XCTFail("a second connection on the live file"); return .healthy }
        let sheet = CheckBox()
        model.seams.checkOpen = { _, t in sheet.add("open", t); return .healthy }
        model.begin(initial: nil, thorough: true, catalog: catalog)
        await waitUntil("sheet check") { self.model.finding != nil }
        XCTAssertEqual(sheet.calls.count, 1)
        XCTAssertEqual(sheet.calls.first?.1, true)
    }

    func testRepairCopyOfAnOpenCatalogComesFromTheOpenQueueNotAFileCopy() async throws {
        let (db, file) = try makeLiveCatalog()
        _ = try await db.importPhotos(at: (0..<3).map { URL(fileURLWithPath: "/tmp/live-copy-\($0).jpg") })
        let scratch = dir.appendingPathComponent("engine-scratch", isDirectory: true)
        // The named file does not exist: only the backup API from the open queue can produce a copy.
        let missing = dir.appendingPathComponent("not-there.sqlite")
        let outcome = try CatalogRepair.salvage(damaged: missing, scratchDir: scratch, liveSource: db.dbQueue)
        XCTAssertEqual(outcome.report.photoCount, 3)
        let quick = try CatalogRepair.quickRepair(damaged: missing, scratchDir: scratch, liveSource: db.dbQueue)
        guard case .repaired(let repaired) = quick else { return XCTFail("expected a repaired copy, got \(quick)") }
        XCTAssertEqual(repaired.photoCount, 3)
        // File-only path unchanged: no queue, a missing file is refused; an existing file is copied.
        XCTAssertThrowsError(try CatalogRepair.salvage(damaged: missing, scratchDir: scratch))
        let fileOnly = try CatalogRepair.salvage(damaged: file, scratchDir: scratch)
        XCTAssertEqual(fileOnly.report.photoCount, 3)
        XCTAssertNotNil(fileOnly.url)
    }

    func testTheModelHandsTheOpenQueueToTheEnginesOnlyWhenTheCatalogIsOpen() async {
        installStubEngines()
        let seen = FlagBox()
        model.seams.salvage = { _, scratch, live in
            seen.set(live != nil)
            let file = scratch.appendingPathComponent("s.sqlite")
            try Data("s".utf8).write(to: file)
            return SalvageOutcome(url: file, report: SalvageReport(perTable: [], orphansRemoved: 0, photoCount: 1, userAuthoredSummary: []))
        }
        model.begin(initial: dataDamage, catalog: catalog)
        model.startSalvage()
        await waitUntil("review") { if case .reviewingSalvage = self.model.step { return true } else { return false } }
        XCTAssertTrue(seen.value, "open catalog: the live queue is passed")
        model.discardSalvage()
        model.close()
        model.begin(initial: dataDamage, catalog: nil)
        model.startSalvage()
        await waitUntil("review 2") { if case .reviewingSalvage = self.model.step { return true } else { return false } }
        XCTAssertFalse(seen.value, "open-failed (file only): no queue")
        model.discardSalvage()
    }

    private final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func set(_ v: Bool) { lock.lock(); flag = v; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    }

    // MARK: Staging cannot be cancelled

    func testCancelAndEscapeDoNothingWhileStaging() async throws {
        installStubEngines()
        let gate = DispatchSemaphore(value: 0)
        let box = stagedBox
        model.seams.stageRestore = { url, _ in
            _ = gate.wait(timeout: .now() + 10)
            box.add("restore:\(url.lastPathComponent)")
            return CatalogFileInfo(photoCount: 4, needsMigration: false)
        }
        _ = try await writeBackup(photos: 4, kind: .automatic, at: Date(timeIntervalSince1970: 1_700_000_000))
        model.begin(initial: dataDamage, catalog: catalog)
        await waitUntil("backups") { self.model.backupsLoaded }
        model.chooseBackup(try XCTUnwrap(model.backups.first))
        model.confirmRestore()
        XCTAssertEqual(model.step, .working(.staging))
        XCTAssertFalse(model.status?.text.contains("Cancelling") ?? true)
        XCTAssertTrue(model.status?.text.contains("Staging") ?? false)
        model.cancelWork()
        model.cancelOrBack()
        XCTAssertFalse(model.status?.text.contains("Cancelling") ?? false, "Cancel is refused while staging")
        XCTAssertEqual(SheetFooterRules.buttons(for: .commit(verb: "Working", enabled: false, primaryIsDefault: false, cancelEnabled: false)).first?.enabled, false)
        gate.signal()
        await waitUntil("staged") { if case .staged = self.model.step { return true } else { return false } }
        XCTAssertEqual(stagedBox.all.count, 1, "staging finished exactly once, honestly reported")
        XCTAssertTrue(try source("Sources/UI/CatalogRepairSheetView.swift").contains("cancelEnabled: operation != .staging"))
    }

    // MARK: Requests while another sheet is up

    func testARepairRequestWhileAnotherSheetIsUpPresentsNothingAndLeavesNoBusyFlag() {
        catalog.tetherSheetPresented = true // any other sheet: the view passes `blocked` computed from them all
        catalog.repairRequested = true
        catalog.handleRepairRequest(blocked: true)
        XCTAssertFalse(model.isPresented)
        XCTAssertFalse(catalog.catalogRepairBusy, "a refused request must not leave every file tool refused")
        XCTAssertFalse(catalog.repairRequested)
        XCTAssertEqual(catalog.postedFeedback.last?.kind, .error)
        XCTAssertTrue(catalog.postedFeedback.last?.message.contains("Close the open sheet") ?? false)
        catalog.tetherSheetPresented = false
        catalog.repairRequested = true
        catalog.handleRepairRequest(blocked: false)
        XCTAssertTrue(model.isPresented)
        XCTAssertTrue(catalog.catalogRepairBusy)
        model.close()
        XCTAssertFalse(catalog.catalogRepairBusy)
    }

    func testTheRepairGateListsEverySheetAndTheAlertButtonWaitsForTheNextTurn() throws {
        let content = try source("Sources/UI/ContentView.swift")
        let start = try XCTUnwrap(content.range(of: "private var anyOtherSheetPresented: Bool {"))
        let end = try XCTUnwrap(content[start.upperBound...].range(of: "\n    }"))
        let other = String(content[start.upperBound..<end.lowerBound])
        let allStart = try XCTUnwrap(content.range(of: "private var anySheetPresented: Bool {"))
        let allEnd = try XCTUnwrap(content[allStart.upperBound...].range(of: "\n    }"))
        let all = String(content[allStart.upperBound..<allEnd.lowerBound])
        func terms(_ text: String) -> Set<String> {
            Set(text.replacingOccurrences(of: "\n", with: " ").components(separatedBy: "||").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        }
        XCTAssertEqual(terms(all).subtracting(["catalog.catalogRepairBusy"]), terms(other), "the two lists differ only by the repair sheet's own flag")
        for flag in ["catalog.tetherSheetPresented", "document.offlineConflict != nil", "pasteModel.pendingTargets != nil", "catalog.relocateFolderSheetPresented"] {
            XCTAssertTrue(terms(other).contains(flag), flag)
        }
        XCTAssertTrue(content.contains("repairBlocked: otherSheetIsPresented || anyOtherSheetPresented"))
        XCTAssertTrue(content.contains("DispatchQueue.main.async { catalog.repairRequested = true }"))
        XCTAssertTrue(try source("Sources/UI/DuplicatesSheetView.swift").contains("blocked: repairBlocked || blocked"))
    }

    // MARK: Launch cleanup

    func testStaleRunFoldersAreRemovedAtLaunchAndNothingElse() throws {
        let stale = scratchRoot.appendingPathComponent("run-X", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        let keep = scratchRoot.appendingPathComponent("notes.txt")
        try Data("k".utf8).write(to: keep)
        let backups = CatalogDatabase.backupsDirectory(in: dir)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let backup = backups.appendingPathComponent("catalog-20260101-000000.sqlite")
        try Data("b".utf8).write(to: backup)
        CatalogRepairModel.removeStaleScratch(catalogDirectory: dir)
        XCTAssertTrue(runFolders.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(try source("Sources/UI/CatalogModel.swift").contains("self?.cleanStaleRepairScratch(); self?.startBackgroundHealthCheck()"))
    }

    // MARK: Source pins

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testHealthHooksAreWiredWhereTheErrorsAreCaught() throws {
        let text = try source("Sources/UI/CatalogModel.swift")
        // refresh()'s outer catch and the people / smart collection catches.
        XCTAssertTrue(text.contains("// an otherwise-valid, already-displayed library. Only a CORRUPT / NOTADB code is also told to the health state"))
        XCTAssertTrue(text.contains("noteDatabaseError(error)\n        }\n    }\n\n    /// The catalogued row at `path`"), "refresh()'s outer catch")
        XCTAssertGreaterThanOrEqual(text.components(separatedBy: "noteDatabaseError(").count - 1, 18)
        XCTAssertEqual(text.components(separatedBy: "catch { await self?.noteDatabaseError(error); await self?.scheduleRefreshAfterWrites() }").count - 1, 5,
                       "setRating, setFlagStatus, setColorLabel, removeKeyword, deleteKeyword")
        XCTAssertTrue(text.contains("skipPrune: catalogHealth.skipsPruning"), "Back Up Now never prunes while the catalog is not healthy")
        XCTAssertTrue(text.contains("self?.startBackgroundHealthCheck()"))
        let health = try source("Sources/UI/CatalogModel+Health.swift")
        XCTAssertTrue(health.contains("CatalogErrorClassifier.isCorruption(error)"))
        XCTAssertTrue(health.contains("CatalogHealthSchedule.isDue"))
    }

    func testMenuSheetAndOpenFailedWiring() throws {
        let app = try source("Sources/App/PhotoAppApp.swift")
        XCTAssertTrue(app.contains("Button(\"Check Catalog Health…\") { Task { await catalog.checkCatalogHealthOnDemand() } }"))
        XCTAssertTrue(app.contains("Button(\"Back Up Catalog…\") { catalog.backupRequested = .backUp }"))
        XCTAssertTrue(try source("Sources/UI/CatalogRepairSheetView.swift").contains("SheetScaffold("))
        XCTAssertTrue(try source("Sources/UI/DuplicatesSheetView.swift").contains("CatalogRepairDialogModifier("))
        XCTAssertTrue(try source("Sources/UI/ContentView.swift").contains("isCatalogRepairBusy: catalog.catalogRepairBusy"))
        let grid = try source("Sources/UI/LibraryGridView.swift")
        XCTAssertTrue(grid.contains("tryToRepair: { catalog.repairRequested = true }"))
        XCTAssertTrue(grid.contains("restoreFromBackup: { catalog.backupRequested = .restore }"))
        let empty = try source("Sources/UI/EmptyStates.swift")
        for title in ["Restore from Backup\\u{2026}", "Try to Repair\\u{2026}", "Show Damaged Catalog in Finder"] { XCTAssertTrue(empty.contains(title), title) }
        XCTAssertTrue(try source("Sources/UI/ContentView.swift").contains("catalog.repairRequested = true"), "the alert's Repair… button")
    }

    func testTheRepairFilesNeverMoveOrDeleteTheCatalogFile() throws {
        for name in ["Sources/UI/CatalogRepairModel.swift", "Sources/UI/CatalogModel+Health.swift", "Sources/Catalog/CatalogHealthState.swift"] {
            let text = try source(name)
            XCTAssertFalse(text.contains(".moveItem("), name)
            XCTAssertFalse(text.contains(".trashItem("), name)
            XCTAssertFalse(text.contains(".replaceItem"), name)
        }
        // Every deletion in the model names the scratch folder, a scratch run folder, or the earlier pending-restore file.
        let model = try source("Sources/UI/CatalogRepairModel.swift")
        let removals = model.split(separator: "\n").filter { $0.contains("removeItem(") }.map(String.init)
        XCTAssertEqual(removals.count, 4)
        for line in removals {
            XCTAssertTrue(line.contains("scratchDir") || line.contains("pending") || line.contains("root.appendingPathComponent(name)"), line)
        }
    }
}

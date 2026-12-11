import XCTest
@testable import PhotoApp

// MARK: - Pure rules

final class RelocateFolderRulesTests: XCTestCase {
    func testOwnerCheckIsASCIICaseInsensitiveAndMastersOnlyIsTheCallersJob() {
        let owner = RelocateFolderRules.ownerCheck(masterPaths: ["/New/Pics/a.jpg"], oldRoot: "/old/Trip")
        XCTAssertTrue(owner("/new/pics/A.JPG"), "/N/a.jpg and /n/a.jpg are one file on APFS: a case-only difference is owned")
        XCTAssertFalse(owner("/new/pics/b.jpg"))
        XCTAssertTrue(owner("/New/Pics/a.jpg"))
    }

    func testOwnerCheckExcludesOnlyRowsActuallyUnderTheOldRoot() {
        let owner = RelocateFolderRules.ownerCheck(
            masterPaths: ["/old/Trip/a.jpg", "/old/Trip2/a.jpg", "/old/TRIP/b.jpg"], oldRoot: "/old/Trip/")
        XCTAssertFalse(owner("/old/Trip/a.jpg"), "a row under the old root is being moved, never an owner")
        XCTAssertTrue(owner("/old/Trip2/a.jpg"), "a sibling that merely shares the prefix still owns its path")
        XCTAssertTrue(owner("/old/trip/b.jpg"), "a different-case spelling of the root is NOT under the stored root: it owns")
    }

    func testAnOwnerIsNotFoldedBeyondASCII() {
        let owner = RelocateFolderRules.ownerCheck(masterPaths: ["/x/É.jpg"], oldRoot: "/old")
        XCTAssertFalse(owner("/x/é.jpg"), "SQLite NOCASE folds ASCII only")
    }

    func testIsUnderAndOpenPhotoRule() {
        XCTAssertTrue(RelocateFolderRules.isUnder("/a/b", root: "/a/b/"))
        XCTAssertTrue(RelocateFolderRules.isUnder("/a/b/c.jpg", root: "/a/b"))
        XCTAssertFalse(RelocateFolderRules.isUnder("/a/bc/c.jpg", root: "/a/b"))
        XCTAssertFalse(RelocateFolderRules.isUnder("/a/B/c.jpg", root: "/a/b"), "stored spelling is exact")
        XCTAssertTrue(RelocateFolderRules.openPhotoIsUnder("/a/B/c.jpg", root: "/a/b"), "the open-photo refusal errs on the safe side")
        XCTAssertFalse(RelocateFolderRules.openPhotoIsUnder("/a/bc/c.jpg", root: "/a/b"))
    }

    func testMissingRuleSeparatesOfflineFromMissing() {
        XCTAssertTrue(RelocateFolderRules.isMissing(folderExists: false, volumeMounted: true))
        XCTAssertFalse(RelocateFolderRules.isMissing(folderExists: false, volumeMounted: false), "an unplugged drive is offline, not missing")
        XCTAssertFalse(RelocateFolderRules.isMissing(folderExists: true, volumeMounted: true))
    }

    func testMissingFolderPathsNeverStatsAnAwayDrive() {
        var statted: [String] = []
        let missing = RelocateFolderRules.missingFolderPaths(
            ["/Volumes/Away/Trip", "/Users/x/Gone", "/Users/x/Here"],
            volumeMounted: { !$0.hasPrefix("/Volumes/Away") },
            folderExists: { statted.append($0); return $0.hasSuffix("Here") })
        XCTAssertEqual(missing, ["/Users/x/Gone"])
        XCTAssertFalse(statted.contains("/Volumes/Away/Trip"))
    }

    func testWatchedPathsUnderTheOldRootMoveAndOthersStay() {
        let paths = ["/old/Trip", "/old/Trip/day1", "/old/Trip2", "/other"]
        XCTAssertEqual(
            RelocateFolderRules.rewrittenWatchedPaths(paths, oldRoot: "/old/Trip/", newRoot: "/new/Holiday"),
            ["/new/Holiday", "/new/Holiday/day1", "/old/Trip2", "/other"])
    }

    func testEveryWriteErrorAndRefusalHasAMessageSayingNothingChanged() {
        let errors: [FolderRelocationWriteError] = [
            .nothingToApply, .photoChanged(1), .destinationTaken("/x"), .collectionChanged(2), .collectionPathTaken("/y"),
            .unplannedFolderCollection(3), .pendingEditKeyTaken("/k"), .snapshotKeyTaken("/s")]
        for error in errors {
            let text = RelocateFolderRules.message(for: error)
            XCTAssertTrue(text.contains("Nothing was changed"), "\(error): \(text)")
        }
        XCTAssertEqual(Set(errors.map(RelocateFolderRules.message(for:))).count, errors.count - 1, "each error has its own wording, except the two offline-edit key clashes, which share one")
        for refusal in [FolderRelocationRefusal.invalidOldRoot, .invalidNewRoot, .sameFolder, .newInsideOld, .oldInsideNew] {
            XCTAssertFalse(RelocateFolderRules.message(for: refusal).isEmpty)
        }
        XCTAssertEqual(RelocateFolderModel.message(for: FolderRelocationWriteError.photoChanged(1)), RelocateFolderRules.message(for: .photoChanged(1)))
    }

    private func preview(moves: Int = 2, missing: [Int64] = [], noSize: Int = 0, collides: [Int64] = [], collisions: [String] = [], copies: Int = 0)
        -> RelocateFolderRules.Preview {
        let list = (0..<moves).map {
            FolderRelocationPlan.Move(photoID: Int64($0), oldPath: "/o/\($0)", newPath: "/n/\($0)", catalogSize: 1, fileSize: 1)
        }
        let plan = FolderRelocationPlan(
            oldRoot: "/o", newRoot: "/n", moves: list, stillMissing: missing, collides: collides, copiesFollowing: copies,
            ignoredOutsideRoot: 0, collectionRewrites: [], collectionCollisions: collisions)
        return .init(collectionID: 1, plan: plan, stillMissingNoSize: noSize)
    }

    func testSheetTextSeparatesMissingFromNoRecordedSizeAndStatesTheNotes() {
        let lines = RelocateFolderRules.countLines(preview(missing: [7, 8, 9], noSize: 1, collides: [5], copies: 1))
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines[0].hasPrefix("2 photos found"))
        XCTAssertTrue(lines.contains { $0.contains("1 virtual copy will follow") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("2 photos still missing") })
        XCTAssertTrue(lines.contains { $0.contains("no recorded size") })
        XCTAssertTrue(lines.contains { $0.contains("collide") })
        XCTAssertTrue(RelocateFolderRules.identityNote.contains("same size"))
        XCTAssertTrue(RelocateFolderRules.identityNote.contains("different file of the same size would be accepted"))
        XCTAssertEqual(
            RelocateFolderRules.filesNote,
            "Your files are not moved or changed; only the catalog is updated. To undo, relocate the folder back.")
    }

    func testBlockedReasonAndCanApply() {
        XCTAssertNil(RelocateFolderRules.blockedReason(preview()))
        XCTAssertTrue(preview().canApply)
        XCTAssertNotNil(RelocateFolderRules.blockedReason(preview(moves: 0)))
        XCTAssertFalse(preview(moves: 0).canApply)
        let blocked = preview(collisions: ["/n/x"])
        XCTAssertFalse(blocked.canApply)
        XCTAssertTrue(RelocateFolderRules.blockedReason(blocked)?.contains("/n/x") ?? false)
    }

    func testResultIsANoticeNeverAToastAndReportsEverythingNotRepointed() {
        let plan = preview(missing: [7], collides: [5], copies: 1).plan
        let result = FolderRelocationResult(movedMasters: 2, copiesFollowed: 1, collectionsRewritten: 1)
        let feedback = RelocateFolderRules.notice(newRoot: "/n", plan: plan, result: result)
        XCTAssertEqual(feedback.kind, .notice)
        XCTAssertEqual(feedback.presentation, .alert)
        XCTAssertTrue(feedback.message.contains("2 photos"))
        XCTAssertTrue(feedback.message.contains("1 photo still missing"))
        XCTAssertTrue(feedback.message.contains("1 photo collided"))
    }
}

// MARK: - Wiring pins and busy gates

final class RelocateFolderWiringTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testTheMenuItemIsInTheSidebarFolderRowMenuOnly() throws {
        let sidebar = try source("Sources/UI/CollectionSidebarView.swift")
        XCTAssertTrue(sidebar.contains("Button(\"Relocate Folder…\")"))
        XCTAssertEqual(RelocateFolderRules.menuTitle, "Relocate Folder…")
        let folderCase = try XCTUnwrap(sidebar.range(of: "case .folder(let folder):"))
        let after = sidebar[folderCase.upperBound...]
        let allPhotosCase = try XCTUnwrap(after.range(of: "case .allPhotos"))
        XCTAssertTrue(after[..<allPhotosCase.lowerBound].contains("Relocate Folder…"), "the item sits in the folder case")
        let collectionCase = try XCTUnwrap(sidebar.range(of: "case .collection(let collection):"))
        XCTAssertFalse(sidebar[collectionCase.upperBound..<folderCase.lowerBound].contains("Relocate Folder…"), "never on plain collections")
        let app = try source("Sources/App/PhotoAppApp.swift")
        XCTAssertFalse(app.contains("Relocate Folder"), "no menu-bar item and no shortcut")
        XCTAssertTrue(sidebar.contains("RelocateFolderRules.missingMarkHelp"))
        XCTAssertTrue(sidebar.contains("RelocateFolderRules.missingMarkLabel"))
        XCTAssertEqual(RelocateFolderRules.missingMarkLabel, "Folder not found")
        XCTAssertEqual(
            RelocateFolderRules.missingMarkHelp,
            "This folder is not at its saved location. Right-click > Relocate Folder… to point it at the new location.")
    }

    func testTheSheetUsesTheScaffoldAndIsKnownToTheToastPause() throws {
        let sheet = try source("Sources/UI/RelocateFolderSheetView.swift")
        XCTAssertTrue(sheet.contains("SheetScaffold("))
        XCTAssertTrue(sheet.contains(".commit(verb: \"Relocate\", enabled: preview.canApply, primaryIsDefault: true)"))
        XCTAssertTrue(sheet.contains("RelocateFolderRules.filesNote"))
        XCTAssertTrue(sheet.contains("RelocateFolderRules.identityNote"))
        XCTAssertTrue(try source("Sources/UI/ContentView.swift").contains("catalog.relocateFolderSheetPresented"))
        XCTAssertTrue(try source("Sources/UI/DuplicatesSheetView.swift").contains("RelocateFolderDialogModifier("))
    }

    func testNewFilesNeverCallAFileMoveCopyOrDeleteAPI() throws {
        for name in ["RelocateFolderModel", "RelocateFolderSheetView", "CatalogModel+RelocateFolder"] {
            let text = try source("Sources/UI/\(name).swift")
            for forbidden in ["removeItem", "moveItem", "trashItem", "copyItem", "linkItem", "createFile", "write(to"] {
                XCTAssertFalse(text.contains(forbidden), "\(name) must not call \(forbidden): the app only rewrites the catalog")
            }
        }
        let rules = try source("Sources/Catalog/RelocateFolderRules.swift")
        for forbidden in ["removeItem", "moveItem", "trashItem", "copyItem", "FileManager"] { XCTAssertFalse(rules.contains(forbidden)) }
    }

    func testBusyFlagIsInEveryGateTable() throws {
        let catalogSource = try source("Sources/UI/CatalogModel.swift")
        XCTAssertTrue(catalogSource.contains("fileToolBusyExceptRelocate || relocateFolderBusy"))
        XCTAssertTrue(catalogSource.contains("toolSheetIsBusyCore || dropImportBusy || relocateFolderBusy"))
        XCTAssertTrue(try source("Sources/UI/ContentView.swift").contains("isRelocateFolderBusy: includingRelocateFolder && catalog.relocateFolderBusy"))
        XCTAssertNotNil(RenameBusyState(isRelocateFolderBusy: true).reason)
        XCTAssertNil(RenameBusyState().reason)
    }

    @MainActor
    func testTheBusyFlagReachesEveryAggregateButNotItsOwnGate() throws {
        let catalog = CatalogModel(database: try CatalogDatabase(inMemory: true), defaults: UserDefaults(suiteName: "RelocateWiring-\(UUID().uuidString)")!)
        XCTAssertFalse(catalog.fileToolBusy)
        XCTAssertFalse(catalog.toolSheetIsBusy)
        catalog.relocateFolderBusy = true
        XCTAssertTrue(catalog.fileToolBusy)
        XCTAssertTrue(catalog.toolSheetIsBusy)
        XCTAssertTrue(catalog.toolSheetIsBusyExceptDropImport)
        XCTAssertFalse(catalog.fileToolBusyExceptRelocate, "its own gate must not refuse itself")
        XCTAssertFalse(catalog.toolSheetIsBusyExceptRelocate)
        catalog.relocateFolderBusy = false
        catalog.xmpBusy = true
        XCTAssertTrue(catalog.fileToolBusyExceptRelocate)
        XCTAssertTrue(catalog.toolSheetIsBusyExceptRelocate)
    }
}

// MARK: - Model, end to end on temp folders

@MainActor
final class RelocateFolderModelTests: XCTestCase {
    private var db: CatalogDatabase!
    private var catalog: CatalogModel!
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var base: URL!

    override func setUp() async throws {
        suiteName = "RelocateFolderModelTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        db = try CatalogDatabase(inMemory: true)
        catalog = CatalogModel(database: db, defaults: defaults)
        base = FileManager.default.temporaryDirectory.appendingPathComponent("relocate-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: base)
    }

    private func write(_ relative: String, bytes: Int) throws {
        let url = base.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
    }

    private var idle: RenameProviders { RenameProviders(openPhotoPath: { nil }, busyReason: { nil }) }

    /// Imports `Trip/{a.jpg (10 bytes), sub/b.jpg (20 bytes)}` and returns the root folder collection id.
    private func importTrip() async throws -> Int64 {
        try write("Trip/a.jpg", bytes: 10)
        try write("Trip/sub/b.jpg", bytes: 20)
        let node = try XCTUnwrap(PhotoImporter.scanFolderTree(at: base.appendingPathComponent("Trip")))
        _ = try await db.importFolderTree(node)
        await catalog.refresh()
        return try XCTUnwrap(catalog.collections.first { $0.folderPath == base.appendingPathComponent("Trip").path }?.id)
    }

    private func waitForResult(_ model: RelocateFolderModel) async throws {
        for _ in 0..<250 {
            if !model.isWorking && model.feedback != nil { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("the relocation never finished")
    }

    func testRelocatesWholeTreeRepointsEverythingAndForgetsTheOldFolder() async throws {
        let oldID = try await importTrip()
        let oldRoot = base.appendingPathComponent("Trip").path
        let newRoot = base.appendingPathComponent("Holiday").path
        let master = try XCTUnwrap(catalog.photos.first { $0.filename == "a.jpg" })
        let copy = try await db.createVirtualCopy(of: master, versionKey: "0a1b2c3d")
        let copyKey = Photo.editKey(path: master.path, versionKey: "0a1b2c3d")
        try await db.savePendingEdit(PendingEdit(
            editKey: copyKey, photoId: copy.id, payloadFile: "p.json", baseSidecarFingerprint: nil, updatedAt: Date()))
        catalog.folderBookmarks = [oldRoot: Data([1, 2, 3]), base.path: Data([9])]
        catalog.activeFolders = [oldRoot, base.path]
        catalog.preferences.watchedFolderPaths = [oldRoot + "/sub", "/elsewhere"]
        catalog.watchedFolderPaths = Set(catalog.preferences.watchedFolderPaths)
        // The user moves the folder in Finder (the test, not the app, does this).
        try FileManager.default.moveItem(atPath: oldRoot, toPath: newRoot)

        let model = catalog.relocateFolder
        model.chooseNewFolder = { _ in URL(fileURLWithPath: newRoot) }
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        let preview = try XCTUnwrap(model.pending)
        XCTAssertEqual(preview.plan.moves.count, 2)
        XCTAssertEqual(preview.plan.copiesFollowing, 1)
        XCTAssertTrue(catalog.relocateFolderBusy && catalog.relocateFolderSheetPresented, "the sheet is up and the tool is busy")
        let before = try await db.allPhotos().map(\.path).sorted()
        XCTAssertTrue(before.allSatisfy { $0.hasPrefix(oldRoot) }, "nothing is written before Relocate")

        model.confirm(preview, providers: idle, catalog: catalog)
        try await waitForResult(model)

        let feedback = try XCTUnwrap(model.feedback)
        XCTAssertEqual(feedback.kind, .notice)
        XCTAssertFalse(catalog.relocateFolderBusy)
        let rows = try await db.allPhotos()
        XCTAssertEqual(Set(rows.map(\.path)), [newRoot + "/a.jpg", newRoot + "/sub/b.jpg"])
        XCTAssertEqual(rows.count, 3, "master, master and the virtual copy")
        XCTAssertTrue(rows.contains { $0.isVirtualCopy && $0.path == newRoot + "/a.jpg" })
        let newCopyKey = Photo.editKey(path: newRoot + "/a.jpg", versionKey: "0a1b2c3d")
        let pendingKeys = try await db.allPendingEdits().map(\.editKey)
        XCTAssertEqual(pendingKeys, [newCopyKey], "the offline edit was re-keyed")
        let folders = try await db.allCollections().filter(\.isFolder)
        XCTAssertEqual(Set(folders.compactMap(\.folderPath)), [newRoot, newRoot + "/sub"])
        XCTAssertEqual(folders.first { $0.id == oldID }?.name, "Holiday")
        XCTAssertEqual(catalog.folderBookmarks[oldRoot], nil, "the old folder's saved permission is dropped")
        XCTAssertEqual(catalog.folderBookmarks[base.path], Data([9]), "a parent folder's permission stays")
        XCTAssertFalse(catalog.activeFolders.contains(oldRoot))
        XCTAssertTrue(catalog.activeFolders.contains(base.path))
        XCTAssertEqual(Set(catalog.preferences.watchedFolderPaths), [newRoot + "/sub", "/elsewhere"])
        XCTAssertEqual(catalog.watchedFolderPaths, [newRoot + "/sub", "/elsewhere"])
        for url in [newRoot + "/a.jpg", newRoot + "/sub/b.jpg"] { XCTAssertTrue(FileManager.default.fileExists(atPath: url)) }
    }

    func testPartialMatchRepointsOnlyTheFoundPhotoAndReportsTheRest() async throws {
        let oldID = try await importTrip()
        let oldRoot = base.appendingPathComponent("Trip").path
        let newRoot = base.appendingPathComponent("Holiday").path
        try write("Holiday/a.jpg", bytes: 10)
        try write("Holiday/sub/b.jpg", bytes: 21) // a different size: not the same file
        let model = catalog.relocateFolder
        model.chooseNewFolder = { _ in URL(fileURLWithPath: newRoot) }
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        let preview = try XCTUnwrap(model.pending)
        XCTAssertEqual(preview.plan.moves.count, 1)
        XCTAssertEqual(preview.plan.stillMissing.count, 1)
        model.confirm(preview, providers: idle, catalog: catalog)
        try await waitForResult(model)
        let paths = try await db.allPhotos().map(\.path).sorted()
        XCTAssertEqual(paths, [newRoot + "/a.jpg", oldRoot + "/sub/b.jpg"])
        XCTAssertTrue(try XCTUnwrap(model.feedback).message.contains("1 photo still missing"))
    }

    func testCancelWritesNothing() async throws {
        let oldID = try await importTrip()
        let newRoot = base.appendingPathComponent("Holiday").path
        try write("Holiday/a.jpg", bytes: 10)
        let model = catalog.relocateFolder
        model.chooseNewFolder = { _ in URL(fileURLWithPath: newRoot) }
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        XCTAssertNotNil(model.pending)
        model.cancel()
        XCTAssertNil(model.pending)
        XCTAssertFalse(catalog.relocateFolderBusy)
        let paths = try await db.allPhotos().map(\.path)
        XCTAssertTrue(paths.allSatisfy { $0.contains("/Trip/") })
    }

    func testDecliningThePanelDoesNothing() async throws {
        let oldID = try await importTrip()
        let model = catalog.relocateFolder
        model.chooseNewFolder = { _ in nil }
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        XCTAssertNil(model.pending)
        XCTAssertNil(model.feedback)
        XCTAssertFalse(catalog.relocateFolderBusy)
    }

    func testRefusedWhileTheEditorHoldsAPhotoUnderTheFolder() async throws {
        let oldID = try await importTrip()
        let open = base.appendingPathComponent("Trip/sub/b.jpg").path
        let model = catalog.relocateFolder
        var panelShown = false
        model.chooseNewFolder = { _ in panelShown = true; return nil }
        await model.request(
            collectionID: oldID, providers: RenameProviders(openPhotoPath: { open }, busyReason: { nil }), catalog: catalog)
        XCTAssertFalse(panelShown, "refused before the panel")
        XCTAssertEqual(model.feedback?.message, RelocateFolderModel.editorPhotoMessage)
        XCTAssertEqual(model.feedback?.kind, .error)
        // A photo elsewhere does not block it.
        model.feedback = nil
        await model.request(
            collectionID: oldID, providers: RenameProviders(openPhotoPath: { "/elsewhere/x.jpg" }, busyReason: { nil }), catalog: catalog)
        XCTAssertTrue(panelShown)
    }

    func testRefusedWhileAnotherToolIsBusyButNotWhileItsOwnFlagIsSet() async throws {
        let oldID = try await importTrip()
        let model = catalog.relocateFolder
        var panels = 0
        model.chooseNewFolder = { _ in panels += 1; return nil }
        await model.request(
            collectionID: oldID, providers: RenameProviders(openPhotoPath: { nil }, busyReason: { "An export is running." }), catalog: catalog)
        XCTAssertEqual(model.feedback?.message, "An export is running.")
        model.feedback = nil
        catalog.xmpBusy = true
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        XCTAssertNotNil(model.feedback, "an XMP run is another tool")
        XCTAssertEqual(panels, 0)
        catalog.xmpBusy = false
        model.feedback = nil
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        XCTAssertEqual(panels, 1)
    }

    func testSameFolderAndInsideOldAreRefusedWithAMessage() async throws {
        let oldID = try await importTrip()
        let oldRoot = base.appendingPathComponent("Trip")
        let model = catalog.relocateFolder
        model.chooseNewFolder = { _ in oldRoot }
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        XCTAssertNil(model.pending)
        XCTAssertEqual(model.feedback?.message, RelocateFolderRules.message(for: .sameFolder))
        model.feedback = nil
        model.chooseNewFolder = { _ in oldRoot.appendingPathComponent("sub") }
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        XCTAssertEqual(model.feedback?.message, RelocateFolderRules.message(for: .newInsideOld))
        XCTAssertFalse(catalog.relocateFolderBusy)
    }

    func testAWriteErrorAtApplyTimeIsAnAlertAndChangesNothing() async throws {
        let oldID = try await importTrip()
        let newRoot = base.appendingPathComponent("Holiday").path
        try write("Holiday/a.jpg", bytes: 10)
        let model = catalog.relocateFolder
        model.chooseNewFolder = { _ in URL(fileURLWithPath: newRoot) }
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        let preview = try XCTUnwrap(model.pending)
        // Another master takes the destination while the sheet is up.
        let taker = try XCTUnwrap(catalog.photos.first { $0.filename == "b.jpg" }?.id)
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE photo SET path = ? WHERE id = ?", arguments: [newRoot + "/a.jpg", taker]) }
        model.confirm(preview, providers: idle, catalog: catalog)
        try await waitForResult(model)
        XCTAssertEqual(model.feedback?.kind, .error)
        XCTAssertTrue(model.feedback?.message.contains("Nothing was changed") ?? false)
        XCTAssertFalse(catalog.relocateFolderBusy)
        let collections = try await db.allCollections().compactMap(\.folderPath)
        XCTAssertTrue(collections.allSatisfy { $0.contains("/Trip") })
    }

    func testMissingMarkNeedsAMissingFolderOnAMountedDrive() async throws {
        _ = try await importTrip()
        await catalog.refreshMissingFolders()
        XCTAssertTrue(catalog.missingFolderPaths.isEmpty, "the folders exist")
        try FileManager.default.moveItem(at: base.appendingPathComponent("Trip"), to: base.appendingPathComponent("Moved"))
        await catalog.refreshMissingFolders()
        XCTAssertEqual(catalog.missingFolderPaths, [base.appendingPathComponent("Trip").path, base.appendingPathComponent("Trip/sub").path])
        XCTAssertTrue(catalog.isFolderMissing(base.appendingPathComponent("Trip").path))
        XCTAssertFalse(catalog.isFolderMissing(nil))
    }
}

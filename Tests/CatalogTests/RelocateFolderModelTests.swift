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
            "Your files are not moved or changed; only the catalog is updated. To undo, relocate the folder back after moving the files back (a folder taken out of its parent stays top-level).")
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

    func testThePanelMessageNamesTheFolderButNeverItsPath() throws {
        let deep = URL(fileURLWithPath: "/Volumes/Archive/Photos/2023/Trips/Iceland/Reykjavik/Day 4")
        let message = RelocateFolderRules.panelMessage(oldFolder: deep)
        XCTAssertEqual(message, "Choose the new location of \u{201C}Day 4\u{201D}. Your files are not moved.")
        XCTAssertFalse(message.contains("/Volumes"))
        XCTAssertLessThan(message.count, 80, "one short line: a long message stretched the panel past the screen edge")
        let model = try source("Sources/UI/RelocateFolderModel.swift")
        XCTAssertTrue(model.contains("panel.message = RelocateFolderRules.panelMessage(oldFolder: old)"))
        XCTAssertTrue(RelocateFolderModel.editorPhotoMessage.contains("Photo > Close Photo"))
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
            for forbidden in ["removeItem", "moveItem", "trashItem", "copyItem", "linkItem", "createFile", "write(to", "replaceItem", "unlink", "rename(", "recycle", "NSWorkspace", "setAttributes"] {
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
        catalog.folderBookmarks = [oldRoot: Data([1, 2, 3]), base.path: Data([9]), oldRoot + "2": Data([5]), oldRoot + "/sub": Data([6])]
        catalog.activeFolders = [oldRoot, base.path, oldRoot + "2"]
        // In-memory caches under the old root and under a sibling that merely shares its prefix.
        catalog.thumbnailRevisions = [oldRoot + "/a.jpg": 1, oldRoot + "/sub/b.jpg": 2, oldRoot + "2/x.jpg": 3]
        catalog.measuredThumbnailAspects = [oldRoot + "/a.jpg": 1.5, oldRoot + "2/x.jpg": 0.5]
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
        await Task.yield()
        try await Task.sleep(nanoseconds: 100_000_000)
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
        XCTAssertEqual(catalog.folderBookmarks[oldRoot + "2"], Data([5]), "a sibling sharing the name prefix keeps its permission")
        XCTAssertNil(catalog.folderBookmarks[oldRoot + "/sub"], "a bookmark under the old root goes too")
        XCTAssertTrue(catalog.activeFolders.contains(oldRoot + "2"))
        XCTAssertEqual(catalog.thumbnailRevisions[oldRoot + "2/x.jpg"], 3, "the sibling's cache entries stay")
        XCTAssertEqual(catalog.measuredThumbnailAspects[oldRoot + "2/x.jpg"], 0.5)
        XCTAssertNil(catalog.thumbnailRevisions[oldRoot + "/a.jpg"])
        XCTAssertNil(catalog.thumbnailRevisions[oldRoot + "/sub/b.jpg"])
        XCTAssertNil(catalog.measuredThumbnailAspects[oldRoot + "/a.jpg"])
        // The watcher for the moved watched folder is really being started for the NEW path, not only saved.
        let center = catalog.watchedFolders
        XCTAssertTrue(
            center.starting.contains(newRoot + "/sub") || center.watchers[newRoot + "/sub"] != nil || catalog.activeWatchedFolderPaths.contains(newRoot + "/sub")
                || center.inactiveRetryTask != nil,
            "a watch attempt exists for the new path")
        XCTAssertNil(center.watchers[oldRoot + "/sub"])
        XCTAssertFalse(catalog.activeWatchedFolderPaths.contains(oldRoot + "/sub"))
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

    // MARK: close the open photo first (D41 follow-up)

    func testThePhotoUnderTheFolderIsClosedFirstThenThePanelIsShown() async throws {
        let oldID = try await importTrip()
        var open: String? = base.appendingPathComponent("Trip/sub/b.jpg").path
        let providers = RenameProviders(openPhotoPath: { open }, busyReason: { nil })
        let newRoot = base.appendingPathComponent("Holiday").path
        try write("Holiday/a.jpg", bytes: 10)
        let model = catalog.relocateFolder
        var scopes: [EditorCloseForAction.Scope] = []
        model.closeEditorPhoto = { scope in scopes.append(scope); open = nil; return nil } // what ContentView's closePhoto does
        var panelShown = false
        model.chooseNewFolder = { _ in panelShown = true; return URL(fileURLWithPath: newRoot) }
        await model.request(collectionID: oldID, providers: providers, catalog: catalog)
        XCTAssertEqual(scopes, [.folder(oldRoot: base.appendingPathComponent("Trip").path)])
        XCTAssertTrue(panelShown, "closed, so the open-photo refusal no longer applies")
        XCTAssertNotNil(model.pending)
    }

    func testARefusedCloseReportsOneErrorAndNeverShowsThePanel() async throws {
        let oldID = try await importTrip()
        let open = base.appendingPathComponent("Trip/a.jpg").path
        let model = catalog.relocateFolder
        model.closeEditorPhoto = { _ in "The edits could not be saved." }
        var panelShown = false
        model.chooseNewFolder = { _ in panelShown = true; return nil }
        await model.request(collectionID: oldID, providers: RenameProviders(openPhotoPath: { open }, busyReason: { nil }), catalog: catalog)
        XCTAssertFalse(panelShown)
        XCTAssertEqual(model.feedback, .error(RelocateFolderRules.feedbackTitle, "The edits could not be saved."))
        XCTAssertNil(model.pending)
        XCTAssertFalse(catalog.relocateFolderBusy)
    }

    func testNoCloseWhenAnotherReasonWouldRefuseAnyway() async throws {
        let oldID = try await importTrip()
        let open = base.appendingPathComponent("Trip/a.jpg").path
        let model = catalog.relocateFolder
        var calls = 0
        model.closeEditorPhoto = { _ in calls += 1; return nil }
        await model.request(
            collectionID: oldID, providers: RenameProviders(openPhotoPath: { open }, busyReason: { "An export is running." }), catalog: catalog)
        XCTAssertEqual(calls, 0, "never close for an action that refuses anyway")
        XCTAssertEqual(model.feedback?.message, "An export is running.")
    }

    func testAPhotoThatIsNotClosedStillHitsTheOpenPhotoRefusal() async throws {
        let oldID = try await importTrip()
        let open = base.appendingPathComponent("Trip/a.jpg").path
        let model = catalog.relocateFolder // default hook: nothing closes (Cull, or any non-Library view)
        var panelShown = false
        model.chooseNewFolder = { _ in panelShown = true; return nil }
        await model.request(collectionID: oldID, providers: RenameProviders(openPhotoPath: { open }, busyReason: { nil }), catalog: catalog)
        XCTAssertFalse(panelShown)
        XCTAssertEqual(model.feedback?.message, RelocateFolderModel.editorPhotoMessage)
    }

    func testAPhotoOutsideTheFolderDoesNotCallTheCloseHook() async throws {
        let oldID = try await importTrip()
        let model = catalog.relocateFolder
        var calls = 0
        model.closeEditorPhoto = { _ in calls += 1; return nil }
        model.chooseNewFolder = { _ in nil }
        await model.request(
            collectionID: oldID, providers: RenameProviders(openPhotoPath: { "/elsewhere/x.jpg" }, busyReason: { nil }), catalog: catalog)
        XCTAssertEqual(calls, 0)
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

    // MARK: reviewer round: refusals at every checkpoint

    /// Opens the sheet for a fully found Trip folder (moved to Holiday).
    private func openedSheet() async throws -> (RelocateFolderModel, RelocateFolderRules.Preview, Int64, String, String) {
        let oldID = try await importTrip()
        let oldRoot = base.appendingPathComponent("Trip").path
        let newRoot = base.appendingPathComponent("Holiday").path
        try FileManager.default.moveItem(atPath: oldRoot, toPath: newRoot)
        let model = catalog.relocateFolder
        model.chooseNewFolder = { _ in URL(fileURLWithPath: newRoot) }
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        return (model, try XCTUnwrap(model.pending), oldID, oldRoot, newRoot)
    }

    private func assertNothingChanged(_ oldRoot: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let paths = try await db.allPhotos().map(\.path)
        XCTAssertTrue(paths.allSatisfy { $0.hasPrefix(oldRoot + "/") }, "no row was repointed", file: file, line: line)
        let folders = try await db.allCollections().compactMap(\.folderPath)
        XCTAssertTrue(folders.allSatisfy { $0.hasPrefix(oldRoot) }, file: file, line: line)
    }

    func testConfirmRefusesWhenTheEditorOpenedAPhotoUnderTheFolderWhileTheSheetWasUp() async throws {
        let (model, preview, _, oldRoot, _) = try await openedSheet()
        let open = oldRoot + "/a.jpg"
        model.confirm(preview, providers: RenameProviders(openPhotoPath: { open }, busyReason: { nil }), catalog: catalog)
        try await waitForResult(model)
        XCTAssertEqual(model.feedback?.kind, .error)
        XCTAssertEqual(model.feedback?.message, RelocateFolderModel.editorPhotoMessage)
        try await assertNothingChanged(oldRoot)
        XCTAssertFalse(catalog.relocateFolderBusy)
    }

    func testConfirmRefusesWhenAnotherToolStartedWhileTheSheetWasUp() async throws {
        let (model, preview, _, oldRoot, _) = try await openedSheet()
        catalog.xmpBusy = true
        model.confirm(preview, providers: idle, catalog: catalog)
        try await waitForResult(model)
        XCTAssertEqual(model.feedback?.kind, .error)
        try await assertNothingChanged(oldRoot)
        catalog.xmpBusy = false
    }

    func testConfirmRefusesWhileARenameIsInProgress() async throws {
        let (model, preview, _, oldRoot, _) = try await openedSheet()
        catalog.isRenameInProgress = true
        model.confirm(preview, providers: idle, catalog: catalog)
        try await waitForResult(model)
        XCTAssertEqual(model.feedback?.message, CatalogModel.renameInProgressMessage)
        try await assertNothingChanged(oldRoot)
        catalog.isRenameInProgress = false
    }

    func testRequestRefusesWhileARenameIsInProgress() async throws {
        let oldID = try await importTrip()
        catalog.isRenameInProgress = true
        let model = catalog.relocateFolder
        var panels = 0
        model.chooseNewFolder = { _ in panels += 1; return nil }
        await model.request(collectionID: oldID, providers: idle, catalog: catalog)
        XCTAssertEqual(panels, 0)
        XCTAssertEqual(model.feedback?.message, CatalogModel.renameInProgressMessage)
        catalog.isRenameInProgress = false
    }

    func testAToolStartingWhileThePanelIsUpStopsTheRequestBeforeAnyPlan() async throws {
        let oldID = try await importTrip()
        let newRoot = base.appendingPathComponent("Holiday").path
        try write("Holiday/a.jpg", bytes: 10)
        let model = catalog.relocateFolder
        var busy = false
        model.chooseNewFolder = { _ in busy = true; return URL(fileURLWithPath: newRoot) }
        await model.request(
            collectionID: oldID, providers: RenameProviders(openPhotoPath: { nil }, busyReason: { busy ? "An export is running." : nil }),
            catalog: catalog)
        XCTAssertNil(model.pending, "no preview after the panel")
        XCTAssertEqual(model.feedback?.message, "An export is running.")
        XCTAssertFalse(catalog.relocateFolderBusy)
        // The editor opening a photo under the folder while the panel is up is refused the same way.
        model.feedback = nil
        var open: String?
        let tripPhoto = base.appendingPathComponent("Trip/a.jpg").path
        model.chooseNewFolder = { _ in open = tripPhoto; return URL(fileURLWithPath: newRoot) }
        await model.request(collectionID: oldID, providers: RenameProviders(openPhotoPath: { open }, busyReason: { nil }), catalog: catalog)
        XCTAssertNil(model.pending)
        XCTAssertEqual(model.feedback?.message, RelocateFolderModel.editorPhotoMessage)
    }

    /// `busyReason` answers nil except at ONE chosen call after the panel (1 = right after the panel, 2 = after the plan was built), so each
    /// checkpoint is proven by itself, not covered by the next one.
    private func assertRefusedAtCheckpoint(_ checkpoint: Int) async throws {
        let oldID = try await importTrip()
        let newRoot = base.appendingPathComponent("Holiday").path
        try write("Holiday/a.jpg", bytes: 10)
        let model = catalog.relocateFolder
        var afterPanel = 0
        var panelRan = false
        model.chooseNewFolder = { _ in panelRan = true; return URL(fileURLWithPath: newRoot) }
        let providers = RenameProviders(openPhotoPath: { nil }, busyReason: {
            guard panelRan else { return nil }
            afterPanel += 1
            return afterPanel == checkpoint ? "Checkpoint \(checkpoint) refused." : nil
        })
        await model.request(collectionID: oldID, providers: providers, catalog: catalog)
        XCTAssertNil(model.pending, "checkpoint \(checkpoint): no sheet")
        XCTAssertEqual(model.feedback?.message, "Checkpoint \(checkpoint) refused.")
        XCTAssertFalse(catalog.relocateFolderBusy)
    }

    func testEachCheckpointAfterThePanelRefusesOnItsOwn() async throws {
        try await assertRefusedAtCheckpoint(1)
    }

    func testTheCheckpointAfterThePlanIsBuiltRefusesOnItsOwn() async throws {
        try await assertRefusedAtCheckpoint(2)
    }

    func testTheRequestChecksTwiceAfterThePanel() async throws {
        let oldID = try await importTrip()
        let newRoot = base.appendingPathComponent("Holiday").path
        try write("Holiday/a.jpg", bytes: 10)
        let model = catalog.relocateFolder
        var afterPanel = 0
        var panelRan = false
        model.chooseNewFolder = { _ in panelRan = true; return URL(fileURLWithPath: newRoot) }
        await model.request(collectionID: oldID, providers: RenameProviders(openPhotoPath: { nil }, busyReason: {
            if panelRan { afterPanel += 1 }
            return nil
        }), catalog: catalog)
        XCTAssertNotNil(model.pending)
        XCTAssertEqual(afterPanel, 2, "BRITTLE ON PURPOSE: this pins the exact number of busy checks after the folder panel (one right after the panel, one after the plan was built, since a pause there can change anything). If it fails because you intentionally added or removed a check, update the expected count here; if you did not, a check was lost or duplicated by accident.")
    }

    func testOpenPhotoRefusalIsCaseInsensitive() async throws {
        let oldID = try await importTrip()
        let model = catalog.relocateFolder
        var panels = 0
        model.chooseNewFolder = { _ in panels += 1; return nil }
        let shouted = base.appendingPathComponent("Trip/a.jpg").path.uppercased()
        await model.request(collectionID: oldID, providers: RenameProviders(openPhotoPath: { shouted }, busyReason: { nil }), catalog: catalog)
        XCTAssertEqual(panels, 0, "a different spelling of the same folder still refuses")
        XCTAssertEqual(model.feedback?.message, RelocateFolderModel.editorPhotoMessage)
    }

    func testAnEditorPhotoOpenedDuringTheWriteIsReportedInTheNotice() async throws {
        let (model, preview, _, oldRoot, _) = try await openedSheet()
        var calls = 0
        // Clear at the confirm-time check, under the old folder when asked after the write.
        let providers = RenameProviders(openPhotoPath: { calls += 1; return calls <= 1 ? nil : oldRoot + "/a.jpg" }, busyReason: { nil })
        model.confirm(preview, providers: providers, catalog: catalog)
        try await waitForResult(model)
        XCTAssertEqual(model.feedback?.kind, .notice)
        XCTAssertTrue(model.feedback?.message.contains("reopen it before editing") ?? false)
    }

    func testMissingMarkOfflineRuleAtTheCallSite() async throws {
        try await db.dbQueue.write { database in
            for path in ["/Volumes/GoneDrive/Trip", "/Volumes/HereDrive/Trip"] {
                var collection = PhotoCollection(id: nil, name: "Trip", createdAt: Date(), isFolder: true, folderPath: path)
                try collection.insert(database)
            }
        }
        await catalog.refresh()
        await catalog.refreshMissingFolders(mounts: { [.init(mountPoint: "/", isLocal: true), .init(mountPoint: "/Volumes/HereDrive", isLocal: true)] })
        XCTAssertEqual(catalog.missingFolderPaths, ["/Volumes/HereDrive/Trip"], "the connected drive's absent folder is missing; the unplugged drive's is offline")
        await catalog.refreshMissingFolders(mounts: { [.init(mountPoint: "/", isLocal: true)] })
        XCTAssertTrue(catalog.missingFolderPaths.isEmpty, "unplugging the drive clears the mark")
    }

    func testAnOlderMissingFolderRunNeverOverwritesANewerOne() async throws {
        try await db.dbQueue.write { database in
            var collection = PhotoCollection(id: nil, name: "Trip", createdAt: Date(), isFolder: true, folderPath: "/Volumes/HereDrive/Trip")
            try collection.insert(database)
        }
        await catalog.refresh()
        let mounted: @Sendable () -> [ProbeVolume.Mount] = { [.init(mountPoint: "/", isLocal: true), .init(mountPoint: "/Volumes/HereDrive", isLocal: true)] }
        // The first run is slow (its mount list takes a while); a second run starts and finishes meanwhile with the drive gone.
        let catalogRef = catalog!
        let slow = Task { await catalogRef.refreshMissingFolders(mounts: { Thread.sleep(forTimeInterval: 0.4); return mounted() }) }
        // Wait until the slow run has actually started (it takes generation 1), instead of sleeping and hoping.
        var slowRunStarted = false
        for _ in 0..<250 {
            if catalog.missingFoldersGeneration == 1 { slowRunStarted = true; break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard slowRunStarted else {
            slow.cancel() // `refreshMissingFolders` never checks for cancellation, so also let the slow run finish before the test returns
            await slow.value
            XCTFail("timed out after 5 s waiting for missingFoldersGeneration == 1 (the slow refreshMissingFolders run never started; generation is \(catalog.missingFoldersGeneration))")
            return
        }
        await catalog.refreshMissingFolders(mounts: { [.init(mountPoint: "/", isLocal: true)] })
        await slow.value
        XCTAssertTrue(catalog.missingFolderPaths.isEmpty, "the last started run wins")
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

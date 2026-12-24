import GRDB
import XCTest
@testable import PhotoApp

/// Pure-plan tests (no database) and `CatalogDatabase.relocateFolder(plan:)` tests on an in-memory catalog. No file is created:
/// disk is faked through the plan's injected closures, and the database half never touches disk.
final class FolderRelocationTests: XCTestCase {
    // MARK: - Pure plan helpers

    private func input(_ id: Int64, _ path: String, size: Int64? = 10, master: Int64? = nil, key: String? = nil)
        -> FolderRelocationPlan.PhotoInput {
        .init(id: id, path: path, fileSize: size, masterId: master, versionKey: key)
    }

    private func makePlan(
        old: String = "/old/Trip", new: String = "/new/Holiday",
        photos: [FolderRelocationPlan.PhotoInput],
        collections: [FolderRelocationPlan.CollectionInput] = [],
        disk: [String: Int64] = [:],
        owned: Set<String> = []
    ) throws -> FolderRelocationPlan {
        try FolderRelocationPlan.make(
            oldRoot: old, newRoot: new, photos: photos, collections: collections,
            exists: { disk[$0] != nil }, size: { disk[$0] }, isOwnedByOtherMaster: { owned.contains($0) }
        )
    }

    // MARK: - Pure plan

    func testNestedFoldersKeepRelativeStructureAndRootRenames() throws {
        let plan = try makePlan(
            photos: [input(1, "/old/Trip/a.jpg"), input(2, "/old/Trip/day1/b.jpg")],
            collections: [
                .init(id: 10, name: "Trip", folderPath: "/old/Trip", isFolder: true),
                .init(id: 11, name: "day1", folderPath: "/old/Trip/day1", isFolder: true)
            ],
            disk: ["/new/Holiday/a.jpg": 10, "/new/Holiday/day1/b.jpg": 10]
        )
        XCTAssertEqual(plan.moves.map(\.newPath), ["/new/Holiday/a.jpg", "/new/Holiday/day1/b.jpg"])
        XCTAssertEqual(plan.collectionRewrites, [
            .init(id: 10, oldPath: "/old/Trip", newPath: "/new/Holiday", newName: "Holiday"),
            .init(id: 11, oldPath: "/old/Trip/day1", newPath: "/new/Holiday/day1", newName: nil)
        ])
        XCTAssertTrue(plan.canApply)
    }

    func testPartialMatchAndSizeMismatchAreNotFound() throws {
        let plan = try makePlan(
            photos: [input(1, "/old/Trip/a.jpg"), input(2, "/old/Trip/b.jpg"), input(3, "/old/Trip/c.jpg"),
                     input(4, "/old/Trip/d.jpg", size: nil)],
            disk: ["/new/Holiday/a.jpg": 10, "/new/Holiday/b.jpg": 11, "/new/Holiday/d.jpg": 10]
        )
        XCTAssertEqual(plan.moves.map(\.photoID), [1])
        XCTAssertEqual(plan.stillMissing, [2, 3, 4], "size mismatch, absent file and unknown catalogued size are all not found")
    }

    func testVirtualCopiesFollowTheirMasterAndAreCountedSeparately() throws {
        let plan = try makePlan(
            photos: [input(1, "/old/Trip/a.jpg"), input(2, "/old/Trip/a.jpg", master: 1, key: "0a1b2c3d"),
                     input(3, "/old/Trip/b.jpg"), input(4, "/old/Trip/b.jpg", master: 3, key: "1a1b2c3d")],
            disk: ["/new/Holiday/a.jpg": 10]
        )
        XCTAssertEqual(plan.moves.map(\.photoID), [1])
        XCTAssertEqual(plan.copiesFollowing, 1, "only the copy of the found master follows")
        XCTAssertEqual(plan.stillMissing, [3])
    }

    func testCollisionWithAnotherMasterAndOutsideRootPhotos() throws {
        let plan = try makePlan(
            photos: [input(1, "/old/Trip/a.jpg"), input(2, "/elsewhere/x.jpg")],
            disk: ["/new/Holiday/a.jpg": 10], owned: ["/new/Holiday/a.jpg"]
        )
        XCTAssertEqual(plan.collides, [1])
        XCTAssertTrue(plan.moves.isEmpty)
        XCTAssertEqual(plan.ignoredOutsideRoot, 1)
    }

    func testCollectionCollisionBlocksTheWholeOperation() throws {
        let plan = try makePlan(
            photos: [input(1, "/old/Trip/a.jpg")],
            collections: [.init(id: 10, name: "Trip", folderPath: "/old/Trip", isFolder: true),
                          .init(id: 20, name: "Holiday", folderPath: "/new/Holiday", isFolder: true)],
            disk: ["/new/Holiday/a.jpg": 10]
        )
        XCTAssertEqual(plan.collectionCollisions, ["/new/Holiday"])
        XCTAssertFalse(plan.canApply)
    }

    func testPrefixEdgeCases() throws {
        // '/old/Trip' must not capture '/old/TripExtra/..'; a trailing slash on either root is dropped.
        let plan = try makePlan(
            old: "/old/Trip/", new: "/new/Holiday/",
            photos: [input(1, "/old/Trip/a.jpg"), input(2, "/old/TripExtra/b.jpg")],
            collections: [.init(id: 10, name: "TripExtra", folderPath: "/old/TripExtra", isFolder: true)],
            disk: ["/new/Holiday/a.jpg": 10]
        )
        XCTAssertEqual(plan.moves.map(\.photoID), [1])
        XCTAssertEqual(plan.ignoredOutsideRoot, 1)
        XCTAssertTrue(plan.collectionRewrites.isEmpty)
        XCTAssertEqual(plan.oldRoot, "/old/Trip")
    }

    func testSymlinkSpellingIsNotFolded() throws {
        let plan = try makePlan(
            old: "/tmp/Trip", new: "/new/Holiday",
            photos: [input(1, "/private/tmp/Trip/a.jpg")], disk: ["/new/Holiday/a.jpg": 10]
        )
        XCTAssertTrue(plan.moves.isEmpty)
        XCTAssertEqual(plan.ignoredOutsideRoot, 1, "/private/tmp is a different spelling and is not under /tmp")
    }

    func testRefusals() {
        func refusal(_ old: String, _ new: String) -> FolderRelocationRefusal? {
            do { _ = try makePlan(old: old, new: new, photos: []); return nil } catch { return error as? FolderRelocationRefusal }
        }
        XCTAssertEqual(refusal("/a/b", "/a/b"), .sameFolder)
        XCTAssertEqual(refusal("/a/b", "/a/b/"), .sameFolder)
        XCTAssertEqual(refusal("/a/b", "/a/b/c"), .newInsideOld)
        XCTAssertEqual(refusal("/a/b/c", "/a/b"), .oldInsideNew)
        XCTAssertEqual(refusal("/a/b", ""), .invalidNewRoot)
        XCTAssertEqual(refusal("/a/b", "relative/x"), .invalidNewRoot)
        XCTAssertEqual(refusal("/a/b", "/"), .invalidNewRoot)
        XCTAssertEqual(refusal("", "/x"), .invalidOldRoot)
        XCTAssertNil(refusal("/a/b", "/a/bc"), "'/a/bc' is not inside '/a/b'")
    }

    // MARK: - Database

    private func makeDatabase() throws -> CatalogDatabase { try CatalogDatabase(inMemory: true) }

    @discardableResult
    private func insertPhoto(_ db: CatalogDatabase, _ path: String, size: Int64? = 10, master: Int64? = nil, key: String? = nil)
        async throws -> Int64 {
        try await db.dbQueue.write { database in
            var photo = Photo(
                id: nil, path: path, filename: URL(fileURLWithPath: path).lastPathComponent, fileSize: size,
                importedAt: Date(), masterId: master, versionKey: key, versionName: key == nil ? nil : "Copy"
            )
            try photo.insert(database)
            return try XCTUnwrap(photo.id)
        }
    }

    private func insertFolder(_ db: CatalogDatabase, _ name: String, _ path: String, parent: Int64? = nil) async throws -> Int64 {
        let row = try await db.insertCollectionForTesting(
            PhotoCollection(id: nil, name: name, createdAt: Date(), parentId: parent, isFolder: true, folderPath: path)
        )
        return try XCTUnwrap(row.id)
    }

    private func plan(for db: CatalogDatabase, old: String, new: String, disk: [String: Int64]) async throws -> FolderRelocationPlan {
        let photos = try await db.allPhotos().map {
            FolderRelocationPlan.PhotoInput(
                id: $0.id ?? 0, path: $0.path, fileSize: $0.fileSize, masterId: $0.masterId, versionKey: $0.versionKey
            )
        }
        let collections = try await db.dbQueue.read { try PhotoCollection.fetchAll($0) }.map {
            FolderRelocationPlan.CollectionInput(id: $0.id ?? 0, name: $0.name, folderPath: $0.folderPath, isFolder: $0.isFolder, parentId: $0.parentId)
        }
        let outside = Set(photos.filter { $0.versionKey == nil && !$0.path.hasPrefix(old + "/") }.map(\.path))
        return try FolderRelocationPlan.make(
            oldRoot: old, newRoot: new, photos: photos, collections: collections,
            exists: { disk[$0] != nil }, size: { disk[$0] }, isOwnedByOtherMaster: { outside.contains($0) }
        )
    }

    private func snapshot(_ db: CatalogDatabase) async throws -> [String] {
        try await db.dbQueue.read { database in
            try Photo.order(Photo.Columns.id).fetchAll(database).map { "\($0.path)|\($0.filename)|\($0.fileSize ?? -1)" }
        }
    }

    private func collectionPaths(_ db: CatalogDatabase) async throws -> [String] {
        try await db.dbQueue.read { database in
            try PhotoCollection.order(PhotoCollection.Columns.id).fetchAll(database).map { "\($0.name)|\($0.folderPath ?? "-")" }
        }
    }

    private func editKeys(_ db: CatalogDatabase, table: String) async throws -> [String] {
        try await db.dbQueue.read { try String.fetchAll($0, sql: "SELECT editKey FROM \(table) ORDER BY editKey") }
    }

    func testRelocateMovesMastersCopiesCollectionsAndRekeysEdits() async throws {
        let db = try makeDatabase()
        let a = try await insertPhoto(db, "/old/Trip/a.jpg", size: 10)
        try await insertPhoto(db, "/old/Trip/a.jpg", size: 10, master: a, key: "0a1b2c3d")
        try await insertPhoto(db, "/old/Trip/day1/b.jpg", size: 20)
        try await insertPhoto(db, "/old/Trip/lost.jpg", size: 30)
        try await insertPhoto(db, "/other/z.jpg", size: 5)
        let root = try await insertFolder(db, "Trip", "/old/Trip")
        _ = try await insertFolder(db, "day1", "/old/Trip/day1", parent: root)
        let oldCopyKey = Photo.editKey(path: "/old/Trip/a.jpg", versionKey: "0a1b2c3d")
        try await db.dbQueue.write { database in
            for key in ["/old/Trip/a.jpg", oldCopyKey, "/other/z.jpg"] {
                try PendingEdit(
                    editKey: key, photoId: nil, payloadFile: "p-\(key.count)", baseSidecarFingerprint: nil, updatedAt: Date()
                ).insert(database)
                try SidecarSnapshot(
                    editKey: key, photoId: nil, ownerId: 1, fileName: nil, fingerprint: "none", capturedAt: Date()
                ).insert(database)
            }
        }
        let disk: [String: Int64] = ["/new/Holiday/a.jpg": 10, "/new/Holiday/day1/b.jpg": 20]
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Holiday", disk: disk)
        XCTAssertEqual(relocation.stillMissing.count, 1)

        let result = try await db.relocateFolder(plan: relocation)

        XCTAssertEqual(result, FolderRelocationResult(
            movedMasters: 2, copiesFollowed: 1, collectionsRewritten: 2, pendingEditsRekeyed: 2, snapshotsRekeyed: 2
        ))
        let rows = try await snapshot(db)
        XCTAssertEqual(rows, [
            "/new/Holiday/a.jpg|a.jpg|10", "/new/Holiday/a.jpg|a.jpg|10", "/new/Holiday/day1/b.jpg|b.jpg|20",
            "/old/Trip/lost.jpg|lost.jpg|30", "/other/z.jpg|z.jpg|5"
        ])
        let collections = try await collectionPaths(db)
        XCTAssertEqual(collections, ["Holiday|/new/Holiday", "day1|/new/Holiday/day1"])
        let newCopyKey = Photo.editKey(path: "/new/Holiday/a.jpg", versionKey: "0a1b2c3d")
        let expected = [newCopyKey, "/new/Holiday/a.jpg", "/other/z.jpg"].sorted()
        let pending = try await editKeys(db, table: "pending_edit")
        let snapshots = try await editKeys(db, table: "preview_sidecar_snapshot")
        XCTAssertEqual(pending, expected)
        XCTAssertEqual(snapshots, expected)
    }

    /// D40: an unfinished rename's journal FOLLOWS the folder (re-keyed in the same transaction), so the next launch reconciles it where
    /// the files really are; a sibling folder that merely shares the name prefix is untouched. Mutation: refuse instead -> this fails.
    func testAPendingRenameUnderTheOldRootIsRekeyedWithTheFolder() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        func journal(_ folder: String, token: String) async throws {
            try await db.dbQueue.write { database in
                try database.execute(sql: """
                    INSERT INTO pending_rename (token, direction, createdAt, moveIndex, photoId, role, oldPath, tempPath, finalPath)
                    VALUES (?, 'apply', ?, 0, 1, 'photo', ?, ?, ?)
                    """, arguments: [token, Date(), folder + "/a.jpg", folder + "/.photoapp-rename-\(token)-0-a.jpg", folder + "/z.jpg"])
            }
        }
        try await journal("/old/TripX", token: "x") // shares the prefix only
        try await journal("/old/Trip/Sub", token: "s")
        try await journal("/old/Trip", token: "r")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        try await db.relocateFolder(plan: relocation)
        let rows = try await db.pendingRenameRows()
        let byToken = Dictionary(uniqueKeysWithValues: rows.map { ($0.token, $0) })
        XCTAssertEqual(byToken["x"]?.oldPath, "/old/TripX/a.jpg")
        XCTAssertEqual(byToken["x"]?.finalPath, "/old/TripX/z.jpg")
        XCTAssertEqual(byToken["s"]?.oldPath, "/new/Trip/Sub/a.jpg")
        XCTAssertEqual(byToken["s"]?.tempPath, "/new/Trip/Sub/.photoapp-rename-s-0-a.jpg")
        XCTAssertEqual(byToken["r"]?.oldPath, "/new/Trip/a.jpg")
        XCTAssertEqual(byToken["r"]?.finalPath, "/new/Trip/z.jpg")
    }

    func testIdKeyedRowsAreUntouched() async throws {
        let db = try makeDatabase()
        let a = try await insertPhoto(db, "/old/Trip/a.jpg")
        let before = try await db.dbQueue.read { try Photo.fetchOne($0, key: a) }
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        try await db.relocateFolder(plan: relocation)
        let after = try await db.dbQueue.read { try Photo.fetchOne($0, key: a) }
        XCTAssertEqual(after?.id, before?.id)
        XCTAssertEqual(after?.importedAt, before?.importedAt)
        XCTAssertEqual(after?.path, "/new/Trip/a.jpg")
    }

    func testLiveCollisionAbortsEverything() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        try await insertPhoto(db, "/old/Trip/b.jpg")
        _ = try await insertFolder(db, "Trip", "/old/Trip")
        let disk: [String: Int64] = ["/new/Trip/a.jpg": 10, "/new/Trip/b.jpg": 10]
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: disk)
        XCTAssertEqual(relocation.moves.count, 2)
        // The catalog changes after planning: another master claims b's destination.
        try await insertPhoto(db, "/new/Trip/b.jpg")
        let before = try await snapshot(db)
        let collectionsBefore = try await collectionPaths(db)

        do {
            try await db.relocateFolder(plan: relocation)
            XCTFail("expected the live collision to throw")
        } catch {
            XCTAssertEqual(error as? FolderRelocationWriteError, .destinationTaken("/new/Trip/b.jpg"))
        }
        let after = try await snapshot(db)
        XCTAssertEqual(after, before)
        let collectionsAfter = try await collectionPaths(db)
        XCTAssertEqual(collectionsAfter, collectionsBefore)
    }

    func testLiveCollectionCollisionAbortsEverything() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        _ = try await insertFolder(db, "Trip", "/old/Trip")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        _ = try await insertFolder(db, "Trip", "/new/Trip")
        let before = try await snapshot(db)
        do {
            try await db.relocateFolder(plan: relocation)
            XCTFail("expected the collection collision to throw")
        } catch {
            XCTAssertEqual(error as? FolderRelocationWriteError, .collectionPathTaken("/new/Trip"))
        }
        let after = try await snapshot(db)
        XCTAssertEqual(after, before)
    }

    func testStalePlanIsRefused() async throws {
        let db = try makeDatabase()
        let a = try await insertPhoto(db, "/old/Trip/a.jpg")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE photo SET path = '/moved/a.jpg' WHERE id = ?", arguments: [a]) }
        do {
            try await db.relocateFolder(plan: relocation)
            XCTFail("expected a stale row to throw")
        } catch {
            XCTAssertEqual(error as? FolderRelocationWriteError, .photoChanged(a))
        }
    }

    func testTwoPassUpdateSurvivesOverlappingPaths() async throws {
        // A hand-built plan whose destinations overlap another row's current path (a -> b while b -> c). Real roots are
        // disjoint, so this only exercises the park-then-final write order.
        let db = try makeDatabase()
        let a = try await insertPhoto(db, "/r/a.jpg")
        let b = try await insertPhoto(db, "/r/b.jpg")
        let relocation = FolderRelocationPlan(
            oldRoot: "/r", newRoot: "/s",
            moves: [.init(photoID: a, oldPath: "/r/a.jpg", newPath: "/r/b.jpg", catalogSize: 10, fileSize: 10),
                    .init(photoID: b, oldPath: "/r/b.jpg", newPath: "/r/c.jpg", catalogSize: 10, fileSize: 10)],
            stillMissing: [], collides: [], copiesFollowing: 0, ignoredOutsideRoot: 0,
            collectionRewrites: [], collectionCollisions: []
        )
        let result = try await db.relocateFolder(plan: relocation)
        XCTAssertEqual(result.movedMasters, 2)
        let rows = try await snapshot(db)
        XCTAssertEqual(rows, ["/r/b.jpg|b.jpg|10", "/r/c.jpg|c.jpg|10"])
    }

    func testPartialMatchLeavesTheRestUntouched() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        try await insertPhoto(db, "/old/Trip/b.jpg")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        let result = try await db.relocateFolder(plan: relocation)
        XCTAssertEqual(result.movedMasters, 1)
        let rows = try await snapshot(db)
        XCTAssertEqual(rows, ["/new/Trip/a.jpg|a.jpg|10", "/old/Trip/b.jpg|b.jpg|10"])
    }

    func testRefusedPlanChangesNothing() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        let before = try await snapshot(db)
        do {
            _ = try await plan(for: db, old: "/old/Trip", new: "/old/Trip/inner", disk: [:])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? FolderRelocationRefusal, .newInsideOld)
        }
        let after = try await snapshot(db)
        XCTAssertEqual(after, before)
    }

    // MARK: - Review round 1: pure plan

    func testOnlyTheLeadingPrefixIsReplaced() throws {
        let plan = try makePlan(
            photos: [input(1, "/old/Trip/x/old/Trip/y.jpg")],
            disk: ["/new/Holiday/x/old/Trip/y.jpg": 10]
        )
        XCTAssertEqual(plan.moves.map(\.newPath), ["/new/Holiday/x/old/Trip/y.jpg"])
    }

    func testTwoInputsMappingToOnePathCollide() throws {
        // Duplicated stored paths cannot exist among masters; the plan still must not move both onto one destination.
        let plan = try makePlan(
            photos: [input(1, "/old/Trip/a.jpg"), input(2, "/old/Trip/a.jpg")],
            disk: ["/new/Holiday/a.jpg": 10]
        )
        XCTAssertEqual(plan.moves.map(\.photoID), [1])
        XCTAssertEqual(plan.collides, [2])
        // Paths differing only by ASCII case are one file on a case-insensitive volume.
        let folded = try makePlan(
            photos: [input(1, "/old/Trip/a.jpg"), input(2, "/old/Trip/A.jpg")],
            disk: ["/new/Holiday/a.jpg": 10, "/new/Holiday/A.jpg": 10]
        )
        XCTAssertEqual(folded.collides, [2])
    }

    func testMoveCarriesTheCataloguedSize() throws {
        let plan = try makePlan(photos: [input(1, "/old/Trip/a.jpg", size: 10)], disk: ["/new/Holiday/a.jpg": 10])
        XCTAssertEqual(plan.moves.first?.catalogSize, 10)
    }

    func testCanonicallyEquivalentSpellingIsMappedButSuffixKeptAndLeadingMarkIsNot() throws {
        // NFD stored path under an NFC root: Swift hasPrefix uses canonical equivalence, so it maps; the suffix is kept as stored.
        let nfcRoot = "/old/Caf\u{E9}"
        let nfdPath = "/old/Cafe\u{301}/a\u{301}.jpg"
        let mappedPath = "/new/Holiday/a\u{301}.jpg"
        let plan = try makePlan(old: nfcRoot, photos: [input(1, nfdPath)], disk: [mappedPath: 10])
        XCTAssertEqual(plan.moves.map(\.newPath), [mappedPath])
        // A combining mark right after the slash joins it into one character: no match, counted outside the root.
        let odd = try makePlan(photos: [input(1, "/old/Trip/\u{301}x.jpg")], disk: ["/new/Holiday/\u{301}x.jpg": 10])
        XCTAssertTrue(odd.moves.isEmpty)
        XCTAssertEqual(odd.ignoredOutsideRoot, 1)
    }

    func testNestedRootKeepsItsParentOnlyInsideTheParentFolder() throws {
        let collections: [FolderRelocationPlan.CollectionInput] = [
            .init(id: 1, name: "old", folderPath: "/old", isFolder: true),
            .init(id: 2, name: "Trip", folderPath: "/old/Trip", isFolder: true, parentId: 1)
        ]
        let away = try makePlan(photos: [input(1, "/old/Trip/a.jpg")], collections: collections, disk: ["/new/Holiday/a.jpg": 10])
        XCTAssertEqual(away.collectionRewrites.first?.clearsParent, true)
        let inside = try makePlan(
            new: "/old/Other", photos: [input(1, "/old/Trip/a.jpg")], collections: collections, disk: ["/old/Other/a.jpg": 10]
        )
        XCTAssertEqual(inside.collectionRewrites.first?.clearsParent, false)
        let topLevel = try makePlan(
            photos: [input(1, "/old/Trip/a.jpg")],
            collections: [.init(id: 2, name: "Trip", folderPath: "/old/Trip", isFolder: true)], disk: ["/new/Holiday/a.jpg": 10]
        )
        XCTAssertEqual(topLevel.collectionRewrites.first?.clearsParent, false, "a top-level root has no parent to clear")
    }

    func testParentAtVolumeRootKeepsItsChildAndAMissingParentClearsIt() throws {
        let rootParent: [FolderRelocationPlan.CollectionInput] = [
            .init(id: 1, name: "/", folderPath: "/", isFolder: true),
            .init(id: 2, name: "Trip", folderPath: "/old/Trip", isFolder: true, parentId: 1)
        ]
        let kept = try makePlan(new: "/Holiday", photos: [input(1, "/old/Trip/a.jpg")], collections: rootParent, disk: ["/Holiday/a.jpg": 10])
        XCTAssertEqual(kept.collectionRewrites.first?.clearsParent, false, "everything is inside a parent at /")
        let orphan = try makePlan(
            photos: [input(1, "/old/Trip/a.jpg")],
            collections: [.init(id: 2, name: "Trip", folderPath: "/old/Trip", isFolder: true, parentId: 99)], disk: ["/new/Holiday/a.jpg": 10]
        )
        XCTAssertEqual(orphan.collectionRewrites.first?.clearsParent, true, "a parent missing from the inputs clears the parent")
    }

    // MARK: - Review round 1: database

    private func writeEditRows(_ db: CatalogDatabase, keys: [String], pending: Bool, snapshot: Bool) async throws {
        try await db.dbQueue.write { database in
            for key in keys {
                if pending {
                    try PendingEdit(editKey: key, photoId: nil, payloadFile: "p", baseSidecarFingerprint: nil, updatedAt: Date()).insert(database)
                }
                if snapshot {
                    try SidecarSnapshot(
                        editKey: key, photoId: nil, ownerId: 1, fileName: nil, fingerprint: "none", capturedAt: Date()
                    ).insert(database)
                }
            }
        }
    }

    private func assertThrows(_ expected: FolderRelocationWriteError, _ db: CatalogDatabase, _ plan: FolderRelocationPlan,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await db.relocateFolder(plan: plan)
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? FolderRelocationWriteError, expected, file: file, line: line)
        }
    }

    func testExistingPendingEditAtANewKeyIsATypedRefusalAndChangesNothing() async throws {
        let db = try makeDatabase()
        let a = try await insertPhoto(db, "/old/Trip/a.jpg")
        try await insertPhoto(db, "/old/Trip/a.jpg", master: a, key: "0a1b2c3d")
        try await writeEditRows(db, keys: ["/old/Trip/a.jpg"], pending: true, snapshot: false)
        let copyNew = Photo.editKey(path: "/new/Trip/a.jpg", versionKey: "0a1b2c3d")
        try await writeEditRows(db, keys: [copyNew], pending: true, snapshot: false)
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        let before = try await snapshot(db)
        await assertThrows(.pendingEditKeyTaken(copyNew), db, relocation)
        let after = try await snapshot(db)
        XCTAssertEqual(after, before)
        let keys = try await editKeys(db, table: "pending_edit")
        XCTAssertEqual(keys, [copyNew, "/old/Trip/a.jpg"].sorted(), "no key was re-keyed")
    }

    func testExistingSnapshotAtANewKeyIsATypedRefusalAndChangesNothing() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        try await writeEditRows(db, keys: ["/old/Trip/a.jpg"], pending: false, snapshot: true)
        try await writeEditRows(db, keys: ["/new/Trip/a.jpg"], pending: false, snapshot: true)
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        let before = try await snapshot(db)
        await assertThrows(.snapshotKeyTaken("/new/Trip/a.jpg"), db, relocation)
        let after = try await snapshot(db)
        XCTAssertEqual(after, before)
    }

    func testDestinationOwnedByADifferentlyCasedMasterIsRefused() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/n/Trip", disk: ["/n/Trip/a.jpg": 10])
        try await insertPhoto(db, "/N/Trip/a.jpg")
        await assertThrows(.destinationTaken("/n/Trip/a.jpg"), db, relocation)
    }

    func testACopyAtTheDestinationDoesNotBlock() async throws {
        // Copies never own a path (they share their master's): only MASTER rows block a destination.
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        let other = try await insertPhoto(db, "/elsewhere/z.jpg")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        try await insertPhoto(db, "/new/Trip/a.jpg", master: other, key: "0a1b2c3d")
        let result = try await db.relocateFolder(plan: relocation)
        XCTAssertEqual(result.movedMasters, 1)
    }

    func testCollectionDestinationWithTrailingSlashIsRefused() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        _ = try await insertFolder(db, "Trip", "/old/Trip")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        _ = try await insertFolder(db, "Trip", "/new/Trip/")
        await assertThrows(.collectionPathTaken("/new/Trip"), db, relocation)
    }

    func testStaleCollectionIsRefused() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        let root = try await insertFolder(db, "Trip", "/old/Trip")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE collection SET folderPath = '/else' WHERE id = ?", arguments: [root]) }
        await assertThrows(.collectionChanged(root), db, relocation)
    }

    func testAPlanNamingAVirtualCopyIsRefused() async throws {
        let db = try makeDatabase()
        let a = try await insertPhoto(db, "/old/Trip/a.jpg")
        let copy = try await insertPhoto(db, "/old/Trip/a.jpg", master: a, key: "0a1b2c3d")
        let relocation = FolderRelocationPlan(
            oldRoot: "/old/Trip", newRoot: "/new/Trip",
            moves: [.init(photoID: copy, oldPath: "/old/Trip/a.jpg", newPath: "/new/Trip/a.jpg", catalogSize: 10, fileSize: 10)],
            stillMissing: [], collides: [], copiesFollowing: 0, ignoredOutsideRoot: 0, collectionRewrites: [], collectionCollisions: []
        )
        await assertThrows(.photoChanged(copy), db, relocation)
    }

    func testPlannedFileSizeIsWritten() async throws {
        let db = try makeDatabase()
        let a = try await insertPhoto(db, "/old/Trip/a.jpg", size: 10)
        let relocation = FolderRelocationPlan(
            oldRoot: "/old/Trip", newRoot: "/new/Trip",
            moves: [.init(photoID: a, oldPath: "/old/Trip/a.jpg", newPath: "/new/Trip/a.jpg", catalogSize: 10, fileSize: 77)],
            stillMissing: [], collides: [], copiesFollowing: 0, ignoredOutsideRoot: 0, collectionRewrites: [], collectionCollisions: []
        )
        try await db.relocateFolder(plan: relocation)
        let rows = try await snapshot(db)
        XCTAssertEqual(rows, ["/new/Trip/a.jpg|a.jpg|77"])
    }

    func testChangedCataloguedSizeIsRefused() async throws {
        let db = try makeDatabase()
        let a = try await insertPhoto(db, "/old/Trip/a.jpg", size: 10)
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        try await db.dbQueue.write { try $0.execute(sql: "UPDATE photo SET fileSize = 11 WHERE id = ?", arguments: [a]) }
        await assertThrows(.photoChanged(a), db, relocation)
    }

    func testPlanWithNothingToApplyIsRefusedAndRewritesNoFolder() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        _ = try await insertFolder(db, "Trip", "/old/Trip")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: [:])
        XCTAssertTrue(relocation.moves.isEmpty)
        XCTAssertFalse(relocation.collectionRewrites.isEmpty)
        await assertThrows(.nothingToApply, db, relocation)
        let collections = try await collectionPaths(db)
        XCTAssertEqual(collections, ["Trip|/old/Trip"])
    }

    func testFolderCollectionCreatedAfterPlanningIsRefused() async throws {
        let db = try makeDatabase()
        try await insertPhoto(db, "/old/Trip/a.jpg")
        _ = try await insertFolder(db, "Trip", "/old/Trip")
        let relocation = try await plan(for: db, old: "/old/Trip", new: "/new/Trip", disk: ["/new/Trip/a.jpg": 10])
        let late = try await insertFolder(db, "late", "/old/Trip/late")
        await assertThrows(.unplannedFolderCollection(late), db, relocation)
        let collections = try await collectionPaths(db)
        XCTAssertEqual(collections, ["Trip|/old/Trip", "late|/old/Trip/late"])
    }

    func testNestedRootBecomesTopLevelOrKeepsItsParent() async throws {
        for (new, expectParent) in [("/new/Holiday", false), ("/old/Other", true)] {
            let db = try makeDatabase()
            try await insertPhoto(db, "/old/Trip/a.jpg")
            let parent = try await insertFolder(db, "old", "/old")
            let child = try await insertFolder(db, "Trip", "/old/Trip", parent: parent)
            let relocation = try await plan(for: db, old: "/old/Trip", new: new, disk: ["\(new)/a.jpg": 10])
            try await db.relocateFolder(plan: relocation)
            let parentID = try await db.dbQueue.read { try PhotoCollection.fetchOne($0, key: child)?.parentId }
            XCTAssertEqual(parentID, expectParent ? parent : nil, "new root \(new)")
        }
    }
}

import GRDB
import XCTest
@testable import PhotoApp

final class SmartPreviewCatalogTests: XCTestCase {
    // MARK: Cache key

    private func key(path: String = "/v/a.nef", size: Int64 = 100, mtime: Double = 5.0, format: Int = 1, decoder: String = "d1") -> String {
        SmartPreviewRecord.cacheKey(path: path, fileSize: size, mtime: mtime, formatVersion: format, decoderVersion: decoder)
    }

    func testKeyIsStableLowercaseHex64() {
        XCTAssertEqual(key(), key())
        XCTAssertTrue(SmartPreviewStore.isValidKey(key()))
    }

    func testEveryInputChangesTheKey() {
        let base = key()
        XCTAssertNotEqual(base, key(path: "/v/b.nef"))
        XCTAssertNotEqual(base, key(size: 101))
        XCTAssertNotEqual(base, key(mtime: 6.0))
        XCTAssertNotEqual(base, key(format: 2))
        XCTAssertNotEqual(base, key(decoder: "d2"))
    }

    func testFieldBoundariesCannotCollide() {
        XCTAssertNotEqual(key(path: "/a|1", size: 2), key(path: "/a", size: 12))
    }

    func testSubMillisecondMtimeNoiseDoesNotChangeTheKey() {
        XCTAssertEqual(key(mtime: 5.0001), key(mtime: 5.0))
        XCTAssertNotEqual(key(mtime: 5.002), key(mtime: 5.0))
    }

    func testMatchesOriginalInvalidatesOnSizeOrMtime() {
        let record = SmartPreviewRecord(
            photoId: 1, cacheKey: key(), fileSize: 100, mtime: 5.0, pixelWidth: 1, pixelHeight: 1, longEdge: 1,
            formatVersion: 1, decoderVersion: "d", colorSpace: "displayP3", bytes: 1, builtAt: Date())
        XCTAssertTrue(record.matchesOriginal(fileSize: 100, mtime: 5.0))
        XCTAssertFalse(record.matchesOriginal(fileSize: 101, mtime: 5.0))
        XCTAssertFalse(record.matchesOriginal(fileSize: 100, mtime: 6.0))
    }

    // MARK: Resolver table

    private func photo(_ name: String = "a.nef") -> Photo {
        Photo(id: 1, path: "/Volumes/Card/\(name)", filename: name, fileSize: 100, importedAt: Date())
    }

    private func record(format: Int = SmartPreviewRecord.currentFormatVersion) -> SmartPreviewRecord {
        SmartPreviewRecord(
            photoId: 1, cacheKey: key(), fileSize: 100, mtime: 5, pixelWidth: 2560, pixelHeight: 1700, longEdge: 2560,
            formatVersion: format, decoderVersion: "d", colorSpace: "displayP3", bytes: 10, builtAt: Date())
    }

    func testResolverTable() {
        let p = photo()
        let r = record()
        let offline = OriginalAvailability.unreachable(.volumeOffline)
        // Original reachable always wins, with or without a preview.
        XCTAssertEqual(EditorSource.resolve(photo: p, preview: r, previewFileIntact: true, availability: .reachable), .original)
        XCTAssertEqual(EditorSource.resolve(photo: p, preview: nil, previewFileIntact: false, availability: .reachable), .original)
        // Unreachable + valid preview.
        XCTAssertEqual(EditorSource.resolve(photo: p, preview: r, previewFileIntact: true, availability: offline), .smartPreview(r))
        XCTAssertEqual(EditorSource.resolve(photo: p, preview: r, previewFileIntact: true, availability: .unreachable(.timedOut)), .smartPreview(r))
        // A missing or unreadable file on a PRESENT drive is not "offline": the preview is not offered.
        for reason in [OriginalAvailability.Reason.fileMissing, .notReadable] {
            guard case .unavailable = EditorSource.resolve(photo: p, preview: r, previewFileIntact: true, availability: .unreachable(reason))
            else { return XCTFail("a preview must not stand in for \(reason)") }
        }
        // Unreachable and no usable preview: unavailable, with a message that names the file.
        for (preview, intact) in [(nil, false), (record(format: 0), true), (r, false)] as [(SmartPreviewRecord?, Bool)] {
            guard case .unavailable(let message) = EditorSource.resolve(photo: p, preview: preview, previewFileIntact: intact, availability: offline)
            else { return XCTFail("expected unavailable") }
            XCTAssertTrue(message.contains("a.nef"))
        }
    }

    func testVirtualCopyUsesItsMastersRow() {
        var copy = photo()
        copy.id = 9
        copy.masterId = 1
        copy.versionKey = "abcdef01"
        XCTAssertEqual(SmartPreviewRecord.ownerID(of: copy), 1)
        XCTAssertEqual(SmartPreviewRecord.ownerID(of: photo()), 1)
    }

    // MARK: Availability probe

    func testProbeClassifiesRealPaths() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("avail-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("x.jpg")
        FileManager.default.createFile(atPath: file.path, contents: Data([1]))
        XCTAssertEqual(FileSystemOriginalAvailabilityProbe.probeNow(file.path), .reachable)
        XCTAssertEqual(FileSystemOriginalAvailabilityProbe.probeNow(dir.appendingPathComponent("gone.jpg").path), .unreachable(.fileMissing))
        XCTAssertEqual(FileSystemOriginalAvailabilityProbe.probeNow("/Volumes/NoSuchVolume-\(UUID().uuidString)/a.jpg"), .unreachable(.volumeOffline))
    }

    func testAsyncProbeAnswers() async {
        let probe = FileSystemOriginalAvailabilityProbe(timeout: 5)
        let answer = await probe.availability(ofFileAtPath: "/Volumes/NoSuchVolume-\(UUID().uuidString)/a.jpg")
        XCTAssertEqual(answer, .unreachable(.volumeOffline))
    }

    func testHungProbesAreBoundedAndEveryCallerStillGetsAnAnswer() async {
        let started = LockedCounter()
        let release = DispatchSemaphore(value: 0)
        let tracker = AvailabilityProbeTracker()
        let probe = FileSystemOriginalAvailabilityProbe(timeout: 0.2, perVolumeLimit: 3, tracker: tracker, blockingProbe: { _ in
            started.increment()
            release.wait()
            return .reachable
        })
        let answers = await withTaskGroup(of: OriginalAvailability.self) { group in
            for index in 0..<60 { group.addTask { await probe.availability(ofFileAtPath: "/Volumes/DeadDrive/photo-\(index).nef") } }
            var all: [OriginalAvailability] = []
            for await answer in group { all.append(answer) }
            return all
        }
        XCTAssertEqual(answers.count, 60)
        XCTAssertTrue(answers.allSatisfy { $0 == .unreachable(.timedOut) })
        XCTAssertLessThanOrEqual(started.value, 3, "at most perVolumeLimit blocking probes were ever started for the dead volume")
        // A different volume is not affected.
        let other = FileSystemOriginalAvailabilityProbe(timeout: 1, perVolumeLimit: 3, tracker: tracker, blockingProbe: { _ in .reachable })
        let healthy = await other.availability(ofFileAtPath: "/Volumes/GoodDrive/a.nef")
        XCTAssertEqual(healthy, .reachable)
        // Once the stuck calls return their slots free up again.
        for _ in 0..<3 { release.signal() }
        var recovered = OriginalAvailability.unreachable(.timedOut)
        for _ in 0..<40 where recovered != .reachable {
            recovered = await other.availability(ofFileAtPath: "/Volumes/DeadDrive/again.nef")
            if recovered != .reachable { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertEqual(recovered, .reachable)
    }

    func testVolumeKey() {
        XCTAssertEqual(FileSystemOriginalAvailabilityProbe.volumeKey(forPath: "/Volumes/Card/DCIM/a.nef"), "/Volumes/Card")
        XCTAssertEqual(FileSystemOriginalAvailabilityProbe.volumeKey(forPath: "/Users/x/a.jpg"), "/")
    }

    func testStoreTemporaryFolderIsNotAShardAndSurvivesGarbageCollection() throws {
        let store = tempStore()
        defer { store.deleteAll() }
        try FileManager.default.createDirectory(at: store.temporaryDirectory, withIntermediateDirectories: true)
        let building = store.temporaryDirectory.appendingPathComponent(".building-x.heic")
        try Data([1]).write(to: building)
        XCTAssertEqual(store.garbageCollect(referencedKeys: []), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: building.path), "a build in progress is not collected")
        XCTAssertTrue(store.storedFiles().isEmpty)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: building.path)
        store.garbageCollect(referencedKeys: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: building.path), "a dead build's temp file is removed after an hour")
    }

    // MARK: Store

    private func tempStore() -> SmartPreviewStore {
        SmartPreviewStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("sp-store-\(UUID().uuidString)"))
    }

    func testStoreWritesUnderShardAndRejectsBadKeys() throws {
        let store = tempStore()
        defer { store.deleteAll() }
        let k = key()
        let url = try store.write(Data(count: 10), forKey: k)
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, String(k.prefix(2)))
        XCTAssertEqual(store.bytesUsed(), 10)
        XCTAssertNil(store.fileURL(forKey: "../x"))
        XCTAssertThrowsError(try store.write(Data(), forKey: "nope"))
    }

    func testGarbageCollectKeepsReferencedAndRemovesTheRest() throws {
        let store = tempStore()
        defer { store.deleteAll() }
        let keep = key(path: "/keep"), drop = key(path: "/drop")
        try store.write(Data(count: 5), forKey: keep)
        try store.write(Data(count: 7), forKey: drop)
        let stray = try XCTUnwrap(store.fileURL(forKey: keep)).deletingLastPathComponent().appendingPathComponent("stray.tmp")
        try Data([1]).write(to: stray)
        XCTAssertEqual(store.garbageCollect(referencedKeys: [keep]), 1)
        XCTAssertEqual(store.storedFiles().map(\.key), [keep])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertEqual(store.garbageCollect(referencedKeys: []), 1)
        XCTAssertEqual(store.bytesUsed(), 0)
    }

    func testIsIntactChecksSize() throws {
        let store = tempStore()
        defer { store.deleteAll() }
        var r = record()
        r.cacheKey = key()
        r.bytes = 10
        XCTAssertFalse(store.isIntact(r))
        try store.write(Data(count: 10), forKey: r.cacheKey)
        XCTAssertTrue(store.isIntact(r))
        r.bytes = 11
        XCTAssertFalse(store.isIntact(r))
    }

    func testDeleteAll() throws {
        let store = tempStore()
        try store.write(Data(count: 1), forKey: key())
        store.deleteAll()
        XCTAssertEqual(store.bytesUsed(), 0)
    }

    // MARK: Database + migration 021

    func testRecordRoundTripAndCascade() async throws {
        let db = try CatalogDatabase(inMemory: true)
        _ = try await db.importPhotos(at: [URL(fileURLWithPath: "/tmp/sp/a.jpg")])
        let all = try await db.allPhotos()
        let id = try XCTUnwrap(all.first?.id)
        var r = record()
        r.photoId = id
        try await db.saveSmartPreview(r)
        let back = try await db.smartPreview(forOwnerID: id)
        XCTAssertEqual(back?.cacheKey, r.cacheKey)
        XCTAssertEqual(back?.orientationBaked, true)
        let keys = try await db.referencedSmartPreviewKeys()
        XCTAssertEqual(keys, [r.cacheKey])
        try await db.dbQueue.write { db in try db.execute(sql: "DELETE FROM photo WHERE id = ?", arguments: [id]) }
        let gone = try await db.smartPreview(forOwnerID: id)
        XCTAssertNil(gone, "the row cascades with its photo")
    }

    func testPendingEditSurvivesItsPhotoBeingRemoved() async throws {
        let db = try CatalogDatabase(inMemory: true)
        try await db.dbQueue.write { db in
            try db.execute(sql: "INSERT INTO photo (id, path, filename, importedAt) VALUES (1, '/tmp/x.jpg', 'x.jpg', '2026-01-01 00:00:00')")
            try db.execute(sql: "INSERT INTO pending_edit (editKey, photoId, payloadFile, updatedAt) VALUES ('/tmp/x.jpg', 1, 'p.json', '2026-01-01 00:00:00')")
            try db.execute(sql: "DELETE FROM photo WHERE id = 1")
        }
        let count = try await db.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pending_edit") }
        XCTAssertEqual(count, 1)
    }

    func testMigration021RunsOnAnExistingCatalogAndKeepsItsRows() async throws {
        let file = NSTemporaryDirectory() + "catalog-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: file) }
        do {
            let queue = try DatabaseQueue(path: file)
            var migrator = DatabaseMigrator()
            Migration001Initial.register(in: &migrator)
            Migration002RatingsAndFlags.register(in: &migrator)
            Migration003Collections.register(in: &migrator)
            Migration004FolderCollections.register(in: &migrator)
            Migration005Presets.register(in: &migrator)
            Migration006CollectionFolderPathIndex.register(in: &migrator)
            Migration007PickRejectFlags.register(in: &migrator)
            Migration008ColorLabels.register(in: &migrator)
            Migration009RenameLog.register(in: &migrator)
            Migration010Keywords.register(in: &migrator)
            Migration011SmartCollections.register(in: &migrator)
            Migration012PhotoFingerprint.register(in: &migrator)
            Migration013Faces.register(in: &migrator)
            Migration014PhotoMetadata.register(in: &migrator)
            Migration015VirtualCopies.register(in: &migrator)
            Migration016PhotoInfo.register(in: &migrator)
            Migration017PhotoStacks.register(in: &migrator)
            Migration018DeletedPhoto.register(in: &migrator)
            Migration019FaceSmall.register(in: &migrator)
            Migration020PhotoMetadataOrientation.register(in: &migrator)
            try migrator.migrate(queue)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO photo (path, filename, importedAt, rating) VALUES ('/tmp/old.jpg', 'old.jpg', '2026-01-01 00:00:00', 4)")
            }
        }
        let upgraded = try CatalogDatabase(path: file)
        let photos = try await upgraded.allPhotos()
        XCTAssertEqual(photos.map(\.rating), [4])
        let tables = try await upgraded.dbQueue.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
        XCTAssertTrue(tables.contains("smart_preview"))
        XCTAssertTrue(tables.contains("pending_edit"))
        let applied = try await upgraded.dbQueue.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations") }
        XCTAssertEqual(applied.filter { $0.hasPrefix("02") }.sorted(), ["020_photo_metadata_orientation", "021_smart_previews", "022_preview_sidecar_snapshot", "023_pending_rename"])
        XCTAssertTrue(tables.contains("preview_sidecar_snapshot"))
    }
}

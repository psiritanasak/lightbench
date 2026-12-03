import CoreImage
import GRDB
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

// MARK: - Pure

final class SidecarSnapshotPureTests: XCTestCase {
    private func row(_ fileName: String?, _ fingerprint: String) -> SidecarSnapshot {
        SidecarSnapshot(editKey: "k", photoId: 1, ownerId: 1, fileName: fileName, fingerprint: fingerprint, capturedAt: Date())
    }

    func testDecisionTable() {
        typealias D = SidecarSnapshotDecision
        XCTAssertEqual(D.decide(disk: .missing, existing: nil), D.recordAbsent)
        XCTAssertEqual(D.decide(disk: .missing, existing: row(nil, PendingEditFingerprint.none)), D.unchanged)
        XCTAssertEqual(D.decide(disk: .missing, existing: row("a.json", "a")), D.recordAbsent, "the file was removed: the baseline follows")
        XCTAssertEqual(D.decide(disk: .present(fingerprint: "a"), existing: nil), D.store(fingerprint: "a"))
        XCTAssertEqual(D.decide(disk: .present(fingerprint: "a"), existing: row("a.json", "a")), D.unchanged)
        XCTAssertEqual(D.decide(disk: .present(fingerprint: "b"), existing: row("a.json", "a")), D.store(fingerprint: "b"))
        XCTAssertEqual(D.decide(disk: .present(fingerprint: "a"), existing: row(nil, PendingEditFingerprint.none)), D.store(fingerprint: "a"))
        XCTAssertEqual(D.decide(disk: .undecodable(fingerprint: "x"), existing: row("a.json", "a")), D.remove)
    }

    func testFileNamesAreValidatedBeforeTheyBecomePaths() {
        let good = SidecarSnapshotStore.fileName(forFingerprint: PendingEditFingerprint.of(Data("x".utf8)))
        XCTAssertTrue(SidecarSnapshotStore.isValidFileName(good))
        for bad in ["../x.json", "abc.json", String(repeating: "A", count: 64) + ".json", String(repeating: "a", count: 64),
                    String(repeating: "a", count: 63) + "/.json", ""] {
            XCTAssertFalse(SidecarSnapshotStore.isValidFileName(bad), bad)
        }
    }
}

// MARK: - Doubles

private final class StubProbe: OriginalAvailabilityProbe, @unchecked Sendable {
    private let lock = NSLock()
    private var answer: OriginalAvailability = .reachable
    private var asked = 0
    var current: OriginalAvailability {
        get { lock.lock(); defer { lock.unlock() }; return answer }
        set { lock.lock(); answer = newValue; lock.unlock() }
    }
    var asks: Int { lock.lock(); defer { lock.unlock() }; return asked }
    func availability(ofFileAtPath path: String) async -> OriginalAvailability {
        lock.withLock { asked += 1 }
        return current
    }
}

private final class StubAccess: PendingEditFolderAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var granted = true
    var isGranted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return granted }
        set { lock.lock(); granted = newValue; lock.unlock() }
    }
    func beginAccess(toFolder folder: URL) async -> PendingEditFolderGrant {
        isGranted ? PendingEditFolderGrant(isGranted: true, end: {}) : .denied
    }
}

private final class RecordingFolderAccess: SidecarFolderAccessing {
    var requests = 0
    func resolvedURL(for folder: URL) -> URL? { nil }
    func resolveOrRequest(for folder: URL, message: String) -> SidecarFolderAccess.Outcome {
        requests += 1
        return .declined
    }
}

// MARK: - Store, capture and the Editor

@MainActor
final class SidecarSnapshotTests: XCTestCase {
    private var dir: URL!
    private var folder: URL!
    private var probe: StubProbe!
    private var access: StubAccess!
    private var folderAccess: RecordingFolderAccess!
    private var db: CatalogDatabase!
    private var catalog: CatalogModel!
    private var store: SidecarSnapshotStore!
    private var env: SmartPreviewEnvironment!
    private var doc: ImageDocumentModel!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sp-snap-\(UUID().uuidString)", isDirectory: true)
        folder = dir.appendingPathComponent("Drive", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        probe = StubProbe()
        access = StubAccess()
        folderAccess = RecordingFolderAccess()
        db = try CatalogDatabase(inMemory: true)
        suite = "SidecarSnapshotTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        catalog = CatalogModel(database: db, defaults: defaults)
        store = SidecarSnapshotStore(directory: dir.appendingPathComponent("snapshots"), database: db)
        catalog.smartPreviews.probe = probe
        catalog.smartPreviews.snapshotAccess = access
        catalog.smartPreviews.sidecarSnapshots = store
        catalog.smartPreviews.store = SmartPreviewStore(directory: dir.appendingPathComponent("store"))
        let spool = PendingEditStore(directory: dir.appendingPathComponent("spool"), database: db)
        env = SmartPreviewEnvironment(
            database: db, store: catalog.smartPreviews.store, spool: spool,
            flusher: PendingEditFlusher(store: spool, probe: probe, access: access), probe: probe,
            retryTimeout: 0.01, pollInterval: .milliseconds(20), snapshots: store)
        doc = ImageDocumentModel(folderAccess: folderAccess)
        doc.smartPreviews = env
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Fixtures

    private func writeJPEG(to url: URL, width: Int, height: Int) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    /// A catalogued photo with a built preview. The ORIGINAL file exists on disk (so a capture can read beside it); "offline" is the
    /// probe's answer.
    private func makePhoto(name: String = "IMG_1.jpg") async throws -> Photo {
        let url = folder.appendingPathComponent(name)
        try writeJPEG(to: url, width: 40, height: 20)
        let photo = try await db.dbQueue.write { database -> Photo in
            var row = Photo(path: url.path, filename: name, importedAt: Date())
            try row.insert(database)
            return row
        }
        let id = try XCTUnwrap(photo.id)
        let scratch = dir.appendingPathComponent("scratch-\(UUID().uuidString).jpg")
        try writeJPEG(to: scratch, width: 64, height: 32)
        let data = try Data(contentsOf: scratch)
        let key = SmartPreviewRecord.cacheKey(
            path: photo.path, fileSize: 1000, mtime: 5, formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: "imageio")
        try env.store.write(data, forKey: key)
        try await db.saveSmartPreview(SmartPreviewRecord(
            photoId: id, cacheKey: key, fileSize: 1000, mtime: 5, pixelWidth: 64, pixelHeight: 32,
            longEdge: 2560, formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: "imageio",
            colorSpace: "displayP3", bytes: Int64(data.count), orientationBaked: true, builtAt: Date()))
        return photo
    }

    private func makeCopy(of photo: Photo, key: String = "abcd1234") async throws -> Photo {
        try await db.createVirtualCopy(of: photo, versionKey: key)
    }

    private func sidecar(of photo: Photo) throws -> URL { try XCTUnwrap(SidecarStore.sidecarURL(for: photo)) }

    /// Writes a sidecar (with a real `_history` of two steps) exactly as a normal save would.
    @discardableResult
    private func writeSidecar(for photo: Photo, exposure: Double = 0.7, contrast: Double = 0.2) throws -> Data {
        var history = EditHistory(EditState())
        var state = EditState()
        state.exposureEV = exposure
        history.commit(state, summary: "Exposure")
        state.contrast = contrast
        history.commit(state, summary: "Contrast")
        let historyObject = try XCTUnwrap(HistoryArchive.Encoder().jsonObject(for: HistoryArchive(history)))
        try SidecarStore.write(state, historyObject: historyObject, forPhotoAt: URL(fileURLWithPath: photo.path), versionKey: photo.versionKey)
        return try Data(contentsOf: sidecar(of: photo))
    }

    private func snapshot(_ photo: Photo) async throws -> SidecarSnapshot? { try await db.sidecarSnapshot(forKey: photo.editKey) }

    private func need(_ photo: Photo) async throws -> SidecarSnapshot {
        let found = try await snapshot(photo)
        return try XCTUnwrap(found)
    }

    private func capture(_ photo: Photo, only: String? = nil) async -> Int {
        await catalog.captureSidecarSnapshots(ownerID: SmartPreviewRecord.ownerID(of: photo) ?? 0, onlyEditKey: only)
    }

    private func goOffline() { probe.current = .unreachable(.volumeOffline) }
    private func comeBack() { probe.current = .reachable }

    // MARK: Capture

    func testCaptureStoresTheExactBytesAndTheirFingerprint() async throws {
        let photo = try await makePhoto()
        let bytes = try writeSidecar(for: photo)
        let changed = await capture(photo)
        XCTAssertEqual(changed, 1)
        let row = try await need(photo)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.of(bytes))
        XCTAssertEqual(row.ownerId, photo.id)
        let name = try XCTUnwrap(row.fileName)
        XCTAssertEqual(try Data(contentsOf: store.directory.appendingPathComponent(name)), bytes, "byte-identical, _history included")
        let again = await capture(photo)
        XCTAssertEqual(again, 0, "an unchanged edit file writes nothing")
    }

    func testAPhotoWithNoEditFileGetsAnExplicitAbsentBaseline() async throws {
        let photo = try await makePhoto()
        let changed = await capture(photo)
        XCTAssertEqual(changed, 1)
        let row = try await need(photo)
        XCTAssertTrue(row.isAbsentBaseline)
        XCTAssertNil(row.fileName)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.none)
        let baseline = await store.baseline(forEditKey: photo.editKey, photoId: photo.id, ownerId: SmartPreviewRecord.ownerID(of: photo))
        XCTAssertEqual(baseline, .absent)
    }

    func testEachVirtualCopyHasItsOwnBaselineFromItsOwnEditFile() async throws {
        let master = try await makePhoto()
        let copy = try await makeCopy(of: master)
        let masterBytes = try writeSidecar(for: master, exposure: 0.1)
        let copyBytes = try writeSidecar(for: copy, exposure: 0.9)
        let changed = await capture(master)
        XCTAssertEqual(changed, 2)
        let masterRow = try await need(master)
        let copyRow = try await need(copy)
        XCTAssertEqual(masterRow.fingerprint, PendingEditFingerprint.of(masterBytes))
        XCTAssertEqual(copyRow.fingerprint, PendingEditFingerprint.of(copyBytes))
        XCTAssertEqual(copyRow.ownerId, master.id, "a copy's baseline belongs to the preview's owner")
        XCTAssertNotEqual(masterRow.editKey, copyRow.editKey)
    }

    func testAnOfflineOriginalIsNeverReadAndKeepsItsOldBaseline() async throws {
        let photo = try await makePhoto()
        let before = try writeSidecar(for: photo)
        _ = await capture(photo)
        try writeSidecar(for: photo, exposure: 0.3)
        goOffline()
        let changed = await capture(photo)
        XCTAssertEqual(changed, 0)
        let row = try await need(photo)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.of(before), "nothing was read while the drive was away")
    }

    func testWithoutAFolderGrantNothingIsReadOrChanged() async throws {
        let photo = try await makePhoto()
        access.isGranted = false
        let changed = await capture(photo)
        XCTAssertEqual(changed, 0)
        let none = try await snapshot(photo)
        XCTAssertNil(none)
    }

    func testAnUndecodableEditFileRemovesTheOldBaselineInsteadOfTrustingIt() async throws {
        let photo = try await makePhoto()
        try writeSidecar(for: photo)
        _ = await capture(photo)
        try Data("not json".utf8).write(to: sidecar(of: photo))
        let changed = await capture(photo)
        XCTAssertEqual(changed, 1)
        let none = try await snapshot(photo)
        XCTAssertNil(none)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
        XCTAssertTrue(files.isEmpty, "the replaced file is removed when no row refers to it: \(files)")
    }

    func testTheBaselineFollowsAnEditMadeWhileTheDriveWasOnline() async throws {
        let photo = try await makePhoto()
        _ = try writeSidecar(for: photo, exposure: 0.1)
        _ = await capture(photo)
        let newer = try writeSidecar(for: photo, exposure: 0.8)
        await catalog.refreshSidecarSnapshots()
        let row = try await need(photo)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.of(newer))
    }

    func testAnOnlineSaveRefreshesTheBaselineOfAPreviewedPhoto() async throws {
        let photo = try await makePhoto()
        _ = try writeSidecar(for: photo, exposure: 0.1)
        _ = await capture(photo)
        let newer = try writeSidecar(for: photo, exposure: 0.55)
        catalog.noteSidecarWritten(url: URL(fileURLWithPath: photo.path), versionKey: nil, photo: photo, bytes: newer)
        for _ in 0..<100 {
            let current = try await snapshot(photo)
            if current?.fingerprint == PendingEditFingerprint.of(newer) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let row = try await need(photo)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.of(newer))
    }

    func testAnOnlineSaveOfAPhotoWithNeitherPreviewNorBaselineStoresNothing() async throws {
        let photo = try await makePhoto()
        try await db.deleteSmartPreviews(forOwnerIDs: [try XCTUnwrap(photo.id)])
        let written = try writeSidecar(for: photo)
        catalog.noteSidecarWritten(url: URL(fileURLWithPath: photo.path), versionKey: nil, photo: photo, bytes: written)
        try await Task.sleep(nanoseconds: 300_000_000)
        let none = try await snapshot(photo)
        XCTAssertNil(none)
    }

    // MARK: Reviewer items (drive pulled, ownership, stale reads)

    func testADrivePulledAfterTheProbeLeavesTheBaselineAlone() async throws {
        let photo = try await makePhoto()
        let bytes = try writeSidecar(for: photo, exposure: 0.3)
        _ = await capture(photo)
        // The photo and its edit file vanish after the probe said "reachable": the read says nothing about the edit file.
        try FileManager.default.removeItem(atPath: photo.path)
        let sidecar = SidecarStore.versionedSidecarURL(for: URL(fileURLWithPath: photo.path), versionKey: nil)
        if let sidecar { try? FileManager.default.removeItem(at: sidecar) }
        let read = SidecarSnapshotStore.readDisk(photoURL: URL(fileURLWithPath: photo.path), versionKey: nil)
        XCTAssertEqual(read, .unavailable)
        let decision = try await store.apply(read, editKey: photo.editKey, photoId: photo.id, ownerId: try XCTUnwrap(SmartPreviewRecord.ownerID(of: photo)))
        XCTAssertEqual(decision, .unchanged)
        let row = try await need(photo)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.of(bytes), "no false 'no edit file' baseline")
    }

    func testAnOlderReadNeverRollsBackANewerRecordedWrite() async throws {
        let photo = try await makePhoto()
        let owner = try XCTUnwrap(SmartPreviewRecord.ownerID(of: photo))
        let old = try writeSidecar(for: photo, exposure: 0.1)
        let staleStamp = store.stamp()
        let newer = try writeSidecar(for: photo, exposure: 0.9)
        _ = try await store.record(bytes: newer, editKey: photo.editKey, photoId: photo.id, ownerId: owner, stamp: store.stamp())
        _ = try await store.apply(.present(old), editKey: photo.editKey, photoId: photo.id, ownerId: owner, stamp: staleStamp)
        let row = try await need(photo)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.of(newer))
    }

    func testABaselineOfAnotherCatalogRowIsNotUsed() async throws {
        let photo = try await makePhoto()
        _ = try writeSidecar(for: photo, exposure: 0.2)
        _ = await capture(photo)
        let owner = try XCTUnwrap(SmartPreviewRecord.ownerID(of: photo))
        let other = await store.baseline(forEditKey: photo.editKey, photoId: (photo.id ?? 0) + 999, ownerId: owner)
        XCTAssertEqual(other, .unknown)
        let wrongOwner = await store.baseline(forEditKey: photo.editKey, photoId: photo.id, ownerId: owner + 999)
        XCTAssertEqual(wrongOwner, .unknown)
    }

    func testTheFlusherHookRecordsTheBytesItWrote() async throws {
        let photo = try await makePhoto()
        let owner = try XCTUnwrap(SmartPreviewRecord.ownerID(of: photo))
        _ = owner
        let spool = PendingEditStore(directory: dir.appendingPathComponent("spool2"), database: db)
        let flusher = PendingEditFlusher(store: spool, probe: probe, access: access, didWrite: catalog.flushedSidecarRecorder(store: store))
        var state = EditState(); state.exposureEV = 0.42
        let payload = try PendingEditStore.payload(state: state, historyObject: nil)
        try await spool.enqueue(editKey: photo.editKey, photoId: photo.id, payload: payload, baseSidecarFingerprint: PendingEditFingerprint.none)
        _ = await flusher.reconcile(editKey: photo.editKey)
        let written = try Data(contentsOf: sidecar(of: photo))
        for _ in 0..<100 {
            if try await snapshot(photo)?.fingerprint == PendingEditFingerprint.of(written) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let row = try await need(photo)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.of(written))
    }

    func testARenamedPhotosBaselineIsPrunedAndAKeptOneIsNot() async throws {
        let moved = try await makePhoto(name: "A.jpg")
        let kept = try await makePhoto(name: "B.jpg")
        _ = try writeSidecar(for: moved)
        _ = try writeSidecar(for: kept)
        _ = await capture(moved)
        _ = await capture(kept)
        let movedID = try XCTUnwrap(moved.id)
        let newPath = folder.appendingPathComponent("Renamed.jpg").path
        try await db.dbQueue.write { database in
            try database.execute(sql: "UPDATE photo SET path = ?, filename = ? WHERE id = ?", arguments: [newPath, "Renamed.jpg", movedID])
        }
        let removed = try await db.pruneSidecarSnapshots()
        XCTAssertEqual(removed, 1)
        let gone = try await snapshot(moved)
        XCTAssertNil(gone)
        let still = try await snapshot(kept)
        XCTAssertNotNil(still)
    }

    func testThePassAsksAnOfflineVolumeOnlyOnce() async throws {
        let ids = try await db.dbQueue.write { database -> [Int64] in
            try ["a", "b", "c"].map { name in
                var row = Photo(path: "/Volumes/GoneDriveForTests/\(name).jpg", filename: "\(name).jpg", importedAt: Date())
                try row.insert(database)
                return try XCTUnwrap(row.id)
            }
        }
        for id in ids {
            try await db.saveSmartPreview(SmartPreviewRecord(
                photoId: id, cacheKey: "k\(id)", fileSize: 1, mtime: 1, pixelWidth: 8, pixelHeight: 8, longEdge: 2560,
                formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: "imageio", colorSpace: "displayP3",
                bytes: 1, orientationBaked: true, builtAt: Date()))
        }
        goOffline()
        await catalog.refreshSidecarSnapshots()
        XCTAssertEqual(probe.asks, 1, "the first offline answer skips the rest of that volume for the pass")
    }

    // MARK: Editor

    private func foreign(_ photo: Photo, exposure: Double) throws {
        var state = EditState()
        state.exposureEV = exposure
        try SidecarStore.write(state, forPhotoAt: URL(fileURLWithPath: photo.path), versionKey: photo.versionKey)
    }

    func testThePreviewOpensWithTheEarlierSavedEditsAndHistory() async throws {
        let photo = try await makePhoto()
        try writeSidecar(for: photo, exposure: 0.7, contrast: 0.2)
        _ = await capture(photo)
        goOffline()
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        XCTAssertEqual(doc.editState.exposureEV, 0.7)
        XCTAssertEqual(doc.editState.contrast, 0.2)
        XCTAssertTrue(doc.previewOpenedFromBaseline)
        XCTAssertTrue(doc.canUndo, "the saved history came back")
        XCTAssertEqual(doc.sidecarSaveStatus, .ok, "edits saved with the original are not 'waiting'")
        let spool = try await env.spool.pendingEdit(forEditKey: photo.editKey)
        XCTAssertNil(spool, "opening writes nothing")
        XCTAssertEqual(folderAccess.requests, 0)
    }

    func testAPreviewWithNoBaselineStillOpensAtDefaultsAndSaysSo() async throws {
        let photo = try await makePhoto()
        goOffline()
        await doc.load(photo: photo)
        XCTAssertEqual(doc.editState, EditState())
        XCTAssertFalse(doc.previewOpenedFromBaseline)
    }

    func testAnUndecodableOrTamperedSnapshotFallsBackToDefaultsAndAnUnknownBase() async throws {
        let photo = try await makePhoto()
        try writeSidecar(for: photo)
        _ = await capture(photo)
        let row = try await need(photo)
        try Data("tampered".utf8).write(to: store.directory.appendingPathComponent(try XCTUnwrap(row.fileName)))
        goOffline()
        await doc.load(photo: photo)
        XCTAssertEqual(doc.editState, EditState(), "bytes that no longer match their fingerprint are not used")
        XCTAssertFalse(doc.previewOpenedFromBaseline)
        doc.editState.exposureEV = 1
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        let spooled = try await env.spool.pendingEdit(forEditKey: photo.editKey)
        XCTAssertNil(try XCTUnwrap(spooled).baseSidecarFingerprint, "unknown base, never a store-level fallback")
    }

    func testABaselineThatDecodesToNothingUsableFallsBack() async throws {
        let photo = try await makePhoto()
        // A row whose bytes are intact (fingerprint matches) but are not an edit file.
        let junk = Data("[1,2,3]".utf8)
        let fingerprint = PendingEditFingerprint.of(junk)
        let name = SidecarSnapshotStore.fileName(forFingerprint: fingerprint)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try junk.write(to: store.directory.appendingPathComponent(name))
        try await db.saveSidecarSnapshot(SidecarSnapshot(
            editKey: photo.editKey, photoId: photo.id, ownerId: try XCTUnwrap(photo.id), fileName: name, fingerprint: fingerprint, capturedAt: Date()))
        goOffline()
        await doc.load(photo: photo)
        XCTAssertEqual(doc.editState, EditState())
        XCTAssertFalse(doc.previewOpenedFromBaseline)
    }

    func testEditingOfflineThenReconnectingWithTheDiskUnchangedFlushesCleanlyAndKeepsTheHistory() async throws {
        let photo = try await makePhoto()
        let baselineBytes = try writeSidecar(for: photo, exposure: 0.7, contrast: 0.2)
        _ = await capture(photo)
        goOffline()
        await doc.load(photo: photo)
        doc.editState.vibrance = 0.3
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        let spooled = try await env.spool.pendingEdit(forEditKey: photo.editKey)
        XCTAssertEqual(try XCTUnwrap(spooled).baseSidecarFingerprint, PendingEditFingerprint.of(baselineBytes), "the base is the snapshot's fingerprint")
        comeBack()
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertNil(doc.offlineConflict)
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecar(of: photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.7, "the earlier edits survive")
        XCTAssertEqual(onDisk.contrast, 0.2)
        XCTAssertEqual(onDisk.vibrance, 0.3, "and the offline edit is on top")
        let archive = try XCTUnwrap(SidecarStore.historyArchive(fromData: try Data(contentsOf: sidecar(of: photo))))
        XCTAssertEqual(archive.entries.count, 4, "Opened, Exposure, Contrast, then the offline step")
        let remaining = try await env.spool.pendingEdit(forEditKey: photo.editKey)
        XCTAssertNil(remaining)
    }

    func testReconnectingAfterSomeoneElseChangedTheEditFileIsAConflictAndTheDiskIsUntouched() async throws {
        let photo = try await makePhoto()
        try writeSidecar(for: photo)
        _ = await capture(photo)
        goOffline()
        await doc.load(photo: photo)
        doc.editState.vibrance = 0.3
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        comeBack()
        try foreign(photo, exposure: 3)
        let before = try Data(contentsOf: sidecar(of: photo))
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        XCTAssertEqual(doc.offlineConflict?.reasonCase, .diskChanged)
        XCTAssertEqual(try Data(contentsOf: sidecar(of: photo)), before)
    }

    func testNoEditFileOriginallyAndStillNoneIsClean() async throws {
        let photo = try await makePhoto()
        _ = await capture(photo)
        goOffline()
        await doc.load(photo: photo)
        XCTAssertTrue(doc.previewOpenedFromBaseline, "an absent baseline is a baseline: no 'not shown' note")
        doc.editState.exposureEV = 1
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        let spooled = try await env.spool.pendingEdit(forEditKey: photo.editKey)
        XCTAssertEqual(try XCTUnwrap(spooled).baseSidecarFingerprint, PendingEditFingerprint.none)
        comeBack()
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertNil(doc.offlineConflict)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try sidecar(of: photo).path))
    }

    func testNoEditFileOriginallyButOneNowIsAConflict() async throws {
        let photo = try await makePhoto()
        _ = await capture(photo)
        goOffline()
        await doc.load(photo: photo)
        doc.editState.exposureEV = 1
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        comeBack()
        try foreign(photo, exposure: 3)
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        XCTAssertEqual(doc.offlineConflict?.reasonCase, .diskChanged, "a baseline of 'none' against a file that exists is a real change")
    }

    func testAVirtualCopyOpensFromItsOwnBaseline() async throws {
        let master = try await makePhoto()
        let copy = try await makeCopy(of: master)
        try writeSidecar(for: master, exposure: 0.1)
        try writeSidecar(for: copy, exposure: 0.9)
        _ = await capture(master)
        goOffline()
        await doc.load(photo: copy)
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        XCTAssertEqual(doc.editState.exposureEV, 0.9)
    }

    func testASpooledEditWinsOverTheBaseline() async throws {
        let photo = try await makePhoto()
        try writeSidecar(for: photo, exposure: 0.7)
        _ = await capture(photo)
        goOffline()
        await doc.load(photo: photo)
        doc.editState.exposureEV = 2
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        let other = ImageDocumentModel(folderAccess: folderAccess)
        other.smartPreviews = env
        await other.load(photo: photo)
        XCTAssertEqual(other.editState.exposureEV, 2)
        XCTAssertFalse(other.previewOpenedFromBaseline)
    }

    // MARK: Build

    private func waitForQueue() async throws {
        catalog.installSmartPreviewQueueIfNeeded()
        for _ in 0..<500 where catalog.smartPreviewQueueBusy || (catalog.smartPreviews.queue?.isBusy ?? false) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
    }

    func testBuildingAPreviewCapturesTheBaselineAndASkippedBuildRefreshesIt() async throws {
        let photo = try await makePhoto()
        try await db.deleteSmartPreviews(forOwnerIDs: [try XCTUnwrap(photo.id)])
        let first = try writeSidecar(for: photo, exposure: 0.4)
        catalog.installSmartPreviewQueueIfNeeded()
        XCTAssertEqual(catalog.buildSmartPreviews(for: [photo], automatic: true), 1)
        try await waitForQueue()
        let built = try await db.smartPreview(forOwnerID: try XCTUnwrap(photo.id))
        XCTAssertNotNil(built, "the real builder ran")
        var row = try await need(photo)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.of(first))
        // The edit file changes online; the next build request finds the preview current and still refreshes the baseline.
        let second = try writeSidecar(for: photo, exposure: 0.9)
        XCTAssertEqual(catalog.buildSmartPreviews(for: [photo], automatic: true), 1)
        try await waitForQueue()
        row = try await need(photo)
        XCTAssertEqual(row.fingerprint, PendingEditFingerprint.of(second))
    }

    func testAnOfflineOriginalIsNotReadByABuildJob() async throws {
        let photo = try await makePhoto()
        try await db.deleteSmartPreviews(forOwnerIDs: [try XCTUnwrap(photo.id)])
        try writeSidecar(for: photo)
        goOffline()
        catalog.installSmartPreviewQueueIfNeeded()
        _ = catalog.buildSmartPreviews(for: [photo], automatic: true)
        try await waitForQueue()
        let none = try await snapshot(photo)
        XCTAssertNil(none)
    }

    // MARK: Housekeeping

    func testDiscardingThePreviewKeepsABaselineAWaitingEditDependsOn() async throws {
        let photo = try await makePhoto()
        try writeSidecar(for: photo)
        _ = await capture(photo)
        goOffline()
        await doc.load(photo: photo)
        doc.editState.vibrance = 0.3
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        await catalog.discardSmartPreviews(for: [photo])
        let kept = try await snapshot(photo)
        XCTAssertNotNil(kept, "a pending_edit row still needs it")
        let name = try XCTUnwrap(kept?.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(name).path))
        _ = try await store.cleanUp(grace: 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(name).path), "cleanup never deletes a referenced file")
        // Once the offline edit is resolved, the next cleanup removes the baseline and its file.
        try await env.spool.remove(editKey: photo.editKey)
        _ = try await store.cleanUp(grace: 0)
        let gone = try await snapshot(photo)
        XCTAssertNil(gone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(name).path))
    }

    func testDiscardingThePreviewOfAPhotoWithNothingWaitingRemovesItsBaseline() async throws {
        let photo = try await makePhoto()
        try writeSidecar(for: photo)
        _ = await capture(photo)
        await catalog.discardSmartPreviews(for: [photo])
        let gone = try await snapshot(photo)
        XCTAssertNil(gone)
    }

    func testDeleteAllPreviewsKeepsOnlyWhatAWaitingEditNeeds() async throws {
        let waiting = try await makePhoto(name: "A.jpg")
        let idle = try await makePhoto(name: "B.jpg")
        try writeSidecar(for: waiting)
        try writeSidecar(for: idle)
        _ = await capture(waiting)
        _ = await capture(idle)
        try await db.savePendingEdit(PendingEdit(
            editKey: waiting.editKey, photoId: waiting.id, payloadFile: String(repeating: "a", count: 64) + "-" + String(repeating: "b", count: 64) + ".json",
            baseSidecarFingerprint: nil, updatedAt: Date()))
        _ = await catalog.deleteAllSmartPreviews()
        let waitingRow = try await snapshot(waiting)
        let idleRow = try await snapshot(idle)
        XCTAssertNotNil(waitingRow)
        XCTAssertNil(idleRow)
    }

    func testCleanupNeverDeletesAReferencedFileAndSparesYoungOrphans() async throws {
        let photo = try await makePhoto()
        try writeSidecar(for: photo)
        _ = await capture(photo)
        let name = try await need(photo).fileName.map { $0 } ?? ""
        let orphan = store.directory.appendingPathComponent(String(repeating: "c", count: 64) + ".json")
        try Data("x".utf8).write(to: orphan)
        let foreignName = store.directory.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: foreignName)
        _ = try await store.cleanUp(grace: 600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path), "younger than the grace period")
        _ = try await store.cleanUp(grace: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(name).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreignName.path), "foreign names are never touched")
    }

    func testSnapshotsLiveOutsideThePreviewStoreWhoseCleanupWouldDeleteThem() {
        XCTAssertFalse(store.directory.standardizedFileURL.path.hasPrefix(env.store.directory.standardizedFileURL.path))
        let real = SidecarSnapshotStore.defaultDirectory(isRunningUnderXCTest: false)
        XCTAssertFalse(real.path.contains("/SmartPreviews"))
    }

    func testPhotoRemovalFromTheCatalogDoesNotDeleteABaselineAWaitingEditNeeds() async throws {
        let photo = try await makePhoto()
        try writeSidecar(for: photo)
        _ = await capture(photo)
        try await db.savePendingEdit(PendingEdit(
            editKey: photo.editKey, photoId: photo.id, payloadFile: String(repeating: "a", count: 64) + "-" + String(repeating: "b", count: 64) + ".json",
            baseSidecarFingerprint: nil, updatedAt: Date()))
        _ = try await db.deletePhotos(ids: [try XCTUnwrap(photo.id)])
        let kept = try await snapshot(photo)
        XCTAssertNotNil(kept, "no foreign key: removing the photo cascades nothing here")
        let pruned = try await db.pruneSidecarSnapshots()
        XCTAssertEqual(pruned, 0)
    }

    func testTheSnapshotTableHasNoForeignKeyToPhotoSoRecentlyDeletedNeedsNoClassification() async throws {
        let references = try await db.dbQueue.read { db in try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(preview_sidecar_snapshot)").count }
        XCTAssertEqual(references, 0)
    }

    // MARK: Source pins

    func testTheSnapshotCodeNeverWritesBesideAnOriginalOrPrompts() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in ["Sources/Rendering/SidecarSnapshotStore.swift", "Sources/UI/CatalogModel+SidecarSnapshots.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for banned in ["resolveOrRequest", "NSOpenPanel", "SidecarStore.write(", ".moveItem(", "trashItem"] {
                XCTAssertFalse(text.contains(banned), "\(file) contains \(banned)")
            }
        }
    }

    func testTheEditorPassesAnExplicitBaseAndNeverAStoreFallback() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Sources/UI/ImageDocumentModel.swift"), encoding: .utf8)
        XCTAssertTrue(text.contains("No spool row and no usable baseline: defaults, and an UNKNOWN base (nil)"))
        XCTAssertTrue(SmartPreviewFeatureGate.baselineNote.contains("not shown on this preview"))
        XCTAssertTrue(OfflineConflictText.explanation(for: .baseUnknown).contains("had no copy of them"))
    }
}

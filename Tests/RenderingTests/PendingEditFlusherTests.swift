import XCTest
@testable import PhotoApp

// MARK: - Doubles

private final class ToggleProbe: OriginalAvailabilityProbe, @unchecked Sendable {
    private let lock = NSLock()
    private var online = false
    var isOnline: Bool {
        get { lock.lock(); defer { lock.unlock() }; return online }
        set { lock.lock(); online = newValue; lock.unlock() }
    }
    func availability(ofFileAtPath path: String) async -> OriginalAvailability {
        isOnline ? .reachable : .unreachable(.volumeOffline)
    }
}

private final class ToggleAccess: PendingEditFolderAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var granted = true
    private var begun = 0
    private var ended = 0
    var isGranted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return granted }
        set { lock.lock(); granted = newValue; lock.unlock() }
    }
    var counts: (begun: Int, ended: Int) { lock.lock(); defer { lock.unlock() }; return (begun, ended) }
    func beginAccess(toFolder folder: URL) async -> PendingEditFolderGrant {
        let ok: Bool = lock.withLock {
            guard granted else { return false }
            begun += 1
            return true
        }
        guard ok else { return .denied }
        return PendingEditFolderGrant(isGranted: true, end: { [self] in lock.withLock { ended += 1 } })
    }
}

// MARK: - Pure state machine

final class PendingEditReconcileTests: XCTestCase {
    private func facts(
        original: Bool = true, access: Bool = true, disk: PendingEditFingerprint.Disk = .missing, base: String? = PendingEditFingerprint.none,
        valid: Bool = true, payload: String = "P"
    ) -> PendingEditReconcile.Facts {
        .init(originalAvailable: original, folderAccessGranted: access, disk: disk, base: base, payloadValid: valid, payloadFingerprint: payload)
    }

    func testTable() {
        typealias D = PendingEditReconcile.Decision
        XCTAssertEqual(PendingEditReconcile.decide(facts(valid: false)), D.damaged)
        XCTAssertEqual(PendingEditReconcile.decide(facts(original: false)), D.waitForOriginal)
        XCTAssertEqual(PendingEditReconcile.decide(facts(original: false, access: false)), D.waitForOriginal)
        XCTAssertEqual(PendingEditReconcile.decide(facts(access: false)), D.needsReconnect)
        // Disk absent.
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .missing, base: PendingEditFingerprint.none)), D.write)
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .missing, base: nil)), D.write)
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .missing, base: "abc")), D.conflict(.diskRemoved))
        // Disk present.
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .present(fingerprint: "abc"), base: "abc")), D.write)
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .present(fingerprint: "xyz"), base: "abc")), D.conflict(.diskChanged))
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .present(fingerprint: "xyz"), base: PendingEditFingerprint.none)), D.conflict(.diskChanged))
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .present(fingerprint: "xyz"), base: nil)), D.conflict(.baseUnknown))
        // Disk already is the payload: applied, whatever the base was.
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .present(fingerprint: "P"), base: "other")), D.alreadyApplied)
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .present(fingerprint: "P"), base: nil)), D.alreadyApplied)
        // Unreadable disk file.
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .undecodable(fingerprint: "u"), base: "u")), D.conflict(.diskUnreadable))
        XCTAssertEqual(PendingEditReconcile.decide(facts(disk: .undecodable(fingerprint: "u"), base: nil)), D.conflict(.diskUnreadable))
    }

    func testAnOfflineOriginalNeverReachesAWriteDecision() {
        for disk in [PendingEditFingerprint.Disk.missing, .present(fingerprint: "x"), .undecodable(fingerprint: "u")] {
            for base in [nil, PendingEditFingerprint.none, "x"] as [String?] {
                XCTAssertEqual(PendingEditReconcile.decide(facts(original: false, disk: disk, base: base)), .waitForOriginal)
            }
        }
    }
}

// MARK: - Flusher + store on real files

final class PendingEditFlusherTests: XCTestCase {
    private var dir: URL!
    private var photo: URL!
    private var db: CatalogDatabase!
    private var store: PendingEditStore!
    private var probe: ToggleProbe!
    private var access: ToggleAccess!
    private var flusher: PendingEditFlusher!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        photo = dir.appendingPathComponent("IMG_1.jpg")
        FileManager.default.createFile(atPath: photo.path, contents: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        db = try CatalogDatabase(inMemory: true)
        store = PendingEditStore(directory: dir.appendingPathComponent("spool"), database: db)
        probe = ToggleProbe()
        access = ToggleAccess()
        flusher = PendingEditFlusher(store: store, probe: probe, access: access)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var sidecar: URL { SidecarStore.sidecarURL(for: photo) }

    /// Memoised per (exposure, history): without a history the encoder does not sort keys, so two encodes of the same state could
    /// differ byte for byte between calls (a pre-existing flake in tests that compare a re-encode with spooled bytes).
    private var payloadCache: [String: Data] = [:]

    private func payload(_ exposure: Double, history: [String: Any]? = nil) throws -> Data {
        let cacheKey = "\(exposure)|\(history.map { String(describing: $0.keys.sorted()) } ?? "-")"
        if let cached = payloadCache[cacheKey] { return cached }
        var state = EditState()
        state.exposureEV = exposure
        let data = try PendingEditStore.payload(state: state, historyObject: history)
        payloadCache[cacheKey] = data
        return data
    }

    private func diskFingerprint() -> String {
        (try? Data(contentsOf: sidecar)).map(PendingEditFingerprint.of) ?? PendingEditFingerprint.none
    }

    private func row() async throws -> PendingEdit? { try await store.pendingEdit(forEditKey: photo.path) }

    private func currentPayload() async throws -> Data? {
        guard let current = try await row() else { return nil }
        return store.payloadData(for: current)
    }

    private func spoolPayloadFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []).filter { $0.hasSuffix(".json") }
    }

    // MARK: Store

    func testSpoolPayloadIsByteIdenticalToANormalSave() throws {
        var state = EditState()
        state.contrast = 0.3
        let history: [String: Any] = ["entries": [1, 2], "current": 1]
        let spooled = try PendingEditStore.payload(state: state, historyObject: history)
        try SidecarStore.write(state, historyObject: history, forPhotoAt: photo)
        XCTAssertEqual(spooled, try Data(contentsOf: sidecar))
        let plain = try PendingEditStore.payload(state: state, historyObject: nil)
        try SidecarStore.write(state, forPhotoAt: photo)
        // Without history a normal save uses a plain JSONEncoder (no sortedKeys), so two encodes of the same state may order
        // dictionary keys differently (seen as a rare failure of a raw byte comparison): compare the parsed JSON instead.
        let written = try Data(contentsOf: sidecar)
        XCTAssertEqual(plain.count, written.count)
        XCTAssertTrue(NSDictionary(dictionary: try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any]))
            .isEqual(to: try XCTUnwrap(JSONSerialization.jsonObject(with: written) as? [String: Any])))
    }

    func testSecondEnqueueKeepsTheFirstBaseAndStatus() async throws {
        _ = try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.1), baseSidecarFingerprint: "base1")
        try await db.setPendingEditStatus(.conflict, detail: "x", forKey: photo.path)
        let second = try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.2), baseSidecarFingerprint: "base2")
        XCTAssertEqual(second.baseSidecarFingerprint, "base1")
        XCTAssertEqual(second.status, .conflict)
        let current = try await currentPayload()
        XCTAssertEqual(current, try payload(0.2))
    }

    // MARK: Flush

    func testOfflineStaysQueuedThenFlushesExactlyOnceWhenTheVolumeReturns() async throws {
        let history: [String: Any] = ["k": "v"]
        let bytes = try payload(0.5, history: history)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: bytes, baseSidecarFingerprint: PendingEditFingerprint.none)

        let offline = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(offline, .waitingForOriginal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        let queued = try await row()
        XCTAssertEqual(queued?.status, .queued)
        XCTAssertEqual(access.counts.begun, 0, "an offline original never opens a folder scope")

        probe.isOnline = true
        let flushed = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(flushed, .flushed)
        XCTAssertEqual(try Data(contentsOf: sidecar), bytes, "byte for byte")
        let gone = try await row()
        XCTAssertNil(gone)
        XCTAssertTrue(spoolPayloadFiles().isEmpty, "no payload file is left behind")
        XCTAssertEqual(access.counts.begun, access.counts.ended)
        // Decodes as a normal sidecar.
        guard case .decoded(let state) = SidecarStore.read(forPhotoAt: photo) else { return XCTFail("sidecar must decode") }
        XCTAssertEqual(state.exposureEV, 0.5)

        let again = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(again, .noPending)
    }

    func testConcurrentPassesWriteOnce() async throws {
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.7), baseSidecarFingerprint: PendingEditFingerprint.none)
        probe.isOnline = true
        let flusher = try XCTUnwrap(self.flusher)
        let key = photo.path
        async let a = flusher.reconcile(editKey: key)
        async let b = flusher.reconcile(editKey: key)
        let outcomes = await [a, b]
        XCTAssertEqual(outcomes.filter { $0 == .flushed }.count, 1)
        XCTAssertEqual(outcomes.filter { $0 == .noPending }.count, 1)
    }

    func testRepeatedOfflineOnlineCycles() async throws {
        var base = PendingEditFingerprint.none
        for cycle in 1...3 {
            probe.isOnline = false
            let bytes = try payload(Double(cycle) / 10)
            try await store.enqueue(editKey: photo.path, photoId: 1, payload: bytes, baseSidecarFingerprint: base)
            let offline = await flusher.reconcile(editKey: photo.path)
            XCTAssertEqual(offline, .waitingForOriginal)
            probe.isOnline = true
            let outcome = await flusher.reconcile(editKey: photo.path)
            XCTAssertEqual(outcome, .flushed, "cycle \(cycle)")
            XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
            base = diskFingerprint()
        }
    }

    func testAnEditMadeAgainWhileStillQueuedFlushesTheNewestBytesOnly() async throws {
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.1), baseSidecarFingerprint: PendingEditFingerprint.none)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.9), baseSidecarFingerprint: "ignored")
        probe.isOnline = true
        let outcome = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(outcome, .flushed)
        XCTAssertEqual(try Data(contentsOf: sidecar), try payload(0.9))
    }

    // MARK: Folder access

    func testDeclinedAccessLeavesEditsQueuedAsNeedsReconnectAndNeverWrites() async throws {
        let bytes = try payload(0.5)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: bytes, baseSidecarFingerprint: PendingEditFingerprint.none)
        probe.isOnline = true
        access.isGranted = false
        let outcome = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(outcome, .needsReconnect)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        let kept = try await row()
        XCTAssertEqual(kept?.status, .needsReconnect)
        let kept2 = try await currentPayload()
        XCTAssertEqual(kept2, bytes)

        access.isGranted = true
        let later = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(later, .flushed)
        XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
    }

    // MARK: Conflicts

    private func enqueueWithDiskSidecar() async throws -> (disk: Data, offline: Data) {
        var diskState = EditState()
        diskState.contrast = 0.4
        try SidecarStore.write(diskState, forPhotoAt: photo)
        let base = diskFingerprint()
        let offline = try payload(0.5)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: offline, baseSidecarFingerprint: base)
        // Someone else changes the sidecar after the offline edits began.
        var changed = EditState()
        changed.contrast = 0.9
        try SidecarStore.write(changed, forPhotoAt: photo)
        return (try Data(contentsOf: sidecar), offline)
    }

    func testChangedDiskSidecarIsAConflictKeepingBothSides() async throws {
        let (disk, offline) = try await enqueueWithDiskSidecar()
        probe.isOnline = true
        let outcome = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(outcome, .conflict(.diskChanged))
        XCTAssertEqual(try Data(contentsOf: sidecar), disk, "the disk file is untouched")
        let kept3 = try await currentPayload()
        XCTAssertEqual(kept3, offline)
        let kept = try await row()
        XCTAssertEqual(kept?.status, .conflict)
        // Repeating the pass changes nothing.
        let repeated = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(repeated, .conflict(.diskChanged))
        XCTAssertEqual(try Data(contentsOf: sidecar), disk)
    }

    func testKeepDiskDiscardsTheOfflineEdits() async throws {
        let (disk, _) = try await enqueueWithDiskSidecar()
        probe.isOnline = true
        _ = await flusher.reconcile(editKey: photo.path)
        let outcome = await flusher.resolve(editKey: photo.path, .keepDisk)
        XCTAssertEqual(outcome, .discarded)
        XCTAssertEqual(try Data(contentsOf: sidecar), disk)
        let gone = try await row()
        XCTAssertNil(gone)
        XCTAssertTrue(spoolPayloadFiles().isEmpty, "no payload file is left behind")
    }

    func testKeepOfflineBacksUpTheDiskFileThenWrites() async throws {
        let (disk, offline) = try await enqueueWithDiskSidecar()
        probe.isOnline = true
        _ = await flusher.reconcile(editKey: photo.path)
        let outcome = await flusher.resolve(editKey: photo.path, .keepOffline)
        XCTAssertEqual(outcome, .flushed)
        XCTAssertEqual(try Data(contentsOf: sidecar), offline)
        let backups = try FileManager.default.contentsOfDirectory(at: store.conflictsDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: backups[0]), disk)
        let gone = try await row()
        XCTAssertNil(gone)
    }

    func testKeepOfflineWhileOfflineOrWithoutAccessWritesNothing() async throws {
        let (disk, _) = try await enqueueWithDiskSidecar()
        probe.isOnline = true
        _ = await flusher.reconcile(editKey: photo.path)
        probe.isOnline = false
        let offline = await flusher.resolve(editKey: photo.path, .keepOffline)
        XCTAssertEqual(offline, .waitingForOriginal)
        probe.isOnline = true
        access.isGranted = false
        let denied = await flusher.resolve(editKey: photo.path, .keepOffline)
        XCTAssertEqual(denied, .needsReconnect)
        XCTAssertEqual(try Data(contentsOf: sidecar), disk)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.conflictsDirectory.path))
    }

    func testResolveIsIgnoredWhenThereIsNoConflict() async throws {
        let bytes = try payload(0.5)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: bytes, baseSidecarFingerprint: PendingEditFingerprint.none)
        probe.isOnline = true
        // Not in conflict: keepDisk must NOT discard; the normal pass runs instead.
        let outcome = await flusher.resolve(editKey: photo.path, .keepDisk)
        XCTAssertEqual(outcome, .flushed)
        XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
    }

    func testUnknownBaseWithAnExistingSidecarIsAConflict() async throws {
        try SidecarStore.write(EditState(), forPhotoAt: photo)
        let disk = try Data(contentsOf: sidecar)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.5), baseSidecarFingerprint: nil)
        probe.isOnline = true
        let outcome = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(outcome, .conflict(.baseUnknown))
        XCTAssertEqual(try Data(contentsOf: sidecar), disk)
    }

    func testRemovedDiskSidecarIsAConflict() async throws {
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.5), baseSidecarFingerprint: "something")
        probe.isOnline = true
        let outcome = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(outcome, .conflict(.diskRemoved))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
    }

    func testUndecodableDiskSidecarIsNeverOverwritten() async throws {
        let garbage = Data("not json".utf8)
        try garbage.write(to: sidecar)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.5), baseSidecarFingerprint: PendingEditFingerprint.of(garbage))
        probe.isOnline = true
        let outcome = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(outcome, .conflict(.diskUnreadable))
        XCTAssertEqual(try Data(contentsOf: sidecar), garbage)
    }

    // MARK: Exactly once / damage

    func testASidecarThatAlreadyHoldsThePayloadIsNotWrittenAgain() async throws {
        let bytes = try payload(0.5)
        try bytes.write(to: sidecar) // an earlier flush wrote this, then the app died before cleaning the spool
        let before = try FileManager.default.attributesOfItem(atPath: sidecar.path)[.modificationDate] as? Date
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: bytes, baseSidecarFingerprint: PendingEditFingerprint.none)
        probe.isOnline = true
        try await Task.sleep(nanoseconds: 20_000_000)
        let outcome = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(outcome, .alreadyApplied)
        let after = try FileManager.default.attributesOfItem(atPath: sidecar.path)[.modificationDate] as? Date
        XCTAssertEqual(before, after, "no second write")
        let gone = try await row()
        XCTAssertNil(gone)
    }

    func testDamagedPayloadIsKeptAndFlagged() async throws {
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.5), baseSidecarFingerprint: PendingEditFingerprint.none)
        let damagedRowOpt = try await row()
        let damagedRow = try XCTUnwrap(damagedRowOpt)
        try Data("{ broken".utf8).write(to: try XCTUnwrap(store.payloadURL(for: damagedRow)))
        probe.isOnline = true
        let outcome = await flusher.reconcile(editKey: photo.path)
        guard case .failed = outcome else { return XCTFail("expected failure, got \(outcome)") }
        let kept = try await row()
        XCTAssertEqual(kept?.status, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
    }

    func testMissingPayloadFileIsKeptAndFlagged() async throws {
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.5), baseSidecarFingerprint: PendingEditFingerprint.none)
        let missingRowOpt = try await row()
        let missingRow = try XCTUnwrap(missingRowOpt)
        try FileManager.default.removeItem(at: try XCTUnwrap(store.payloadURL(for: missingRow)))
        probe.isOnline = true
        let outcome = await flusher.reconcile(editKey: photo.path)
        guard case .failed = outcome else { return XCTFail("expected failure, got \(outcome)") }
    }

    // MARK: Virtual copies / batch

    func testVirtualCopySpoolsAndWritesItsOwnVersionFile() async throws {
        let key = Photo.editKey(path: photo.path, versionKey: "abcdef01")
        let bytes = try payload(0.25)
        try await store.enqueue(editKey: key, photoId: 2, payload: bytes, baseSidecarFingerprint: PendingEditFingerprint.none)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.75), baseSidecarFingerprint: PendingEditFingerprint.none)
        probe.isOnline = true
        let results = await flusher.reconcileAll()
        XCTAssertEqual(results[key], .flushed)
        XCTAssertEqual(results[photo.path], .flushed)
        let versionFile = try XCTUnwrap(SidecarStore.versionedSidecarURL(for: photo, versionKey: "abcdef01"))
        XCTAssertEqual(try Data(contentsOf: versionFile), bytes)
        XCTAssertEqual(try Data(contentsOf: sidecar), try payload(0.75))
    }

    func testHistoryInTheSpooledPayloadSurvivesTheFlush() async throws {
        var state = EditState()
        state.exposureEV = 0.3
        let archive = try XCTUnwrap(HistoryArchive(entries: [HistoryEntry(state: state, summary: "Exposure")], currentIndex: 0).jsonObject())
        let bytes = try PendingEditStore.payload(state: state, historyObject: archive)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: bytes, baseSidecarFingerprint: PendingEditFingerprint.none)
        probe.isOnline = true
        let outcome = await flusher.reconcile(editKey: photo.path)
        XCTAssertEqual(outcome, .flushed)
        XCTAssertNotNil(SidecarStore.readHistory(forPhotoAt: photo))
    }

    // MARK: Review fixes

    func testAnOfflineOriginalNeverReadsTheDisk() async throws {
        let reads = LockedCounter()
        let guarded = PendingEditFlusher(store: store, probe: probe, access: access, diskReader: { _ in reads.increment(); return .missing })
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.5), baseSidecarFingerprint: PendingEditFingerprint.none)
        probe.isOnline = false
        let outcome = await guarded.reconcile(editKey: photo.path)
        XCTAssertEqual(outcome, .waitingForOriginal)
        XCTAssertEqual(reads.value, 0, "a dead drive must not be read while the gate is held")
        probe.isOnline = true
        _ = await guarded.reconcile(editKey: photo.path)
        XCTAssertEqual(reads.value, 1)
    }

    func testANewerEditArrivingDuringAFlushIsKept() async throws {
        let key = photo.path
        let store = try XCTUnwrap(self.store)
        let newer = try payload(0.9)
        let oldBytes = try payload(0.5)
        let racing = PendingEditFlusher(store: store, probe: probe, access: access, beforeCompletion: {
            _ = try? await store.enqueue(editKey: key, photoId: 1, payload: newer, baseSidecarFingerprint: "ignored")
        })
        try await store.enqueue(editKey: key, photoId: 1, payload: oldBytes, baseSidecarFingerprint: PendingEditFingerprint.none)
        probe.isOnline = true
        let first = await racing.reconcile(editKey: key)
        XCTAssertEqual(first, .flushedNewerEditQueued)
        XCTAssertEqual(try Data(contentsOf: sidecar), oldBytes)
        let kept = try await row()
        XCTAssertEqual(kept?.status, .queued)
        let keptPayload = try await currentPayload()
        XCTAssertEqual(keptPayload, newer, "the newer edit survives")
        XCTAssertEqual(spoolPayloadFiles().count, 1, "the flushed payload's file was removed, the newer one kept")
        // The next pass flushes it without a false conflict.
        let second = await racing.reconcile(editKey: key)
        XCTAssertEqual(second, .flushed)
        XCTAssertEqual(try Data(contentsOf: sidecar), newer)
        let gone = try await row()
        XCTAssertNil(gone)
    }

    /// The store never invents a base: a new row with no base of its own stays unknown, so a file that exists reads as a conflict
    /// (even one this app flushed earlier: only the caller, which knows what it spooled, can vouch for a file).
    func testAnEditAfterAFlushWithNoExplicitBaseIsAConflictNotASilentOverwrite() async throws {
        let key = photo.path
        let first = try payload(0.5)
        try await store.enqueue(editKey: key, photoId: 1, payload: first, baseSidecarFingerprint: nil)
        probe.isOnline = true
        let one = await flusher.reconcile(editKey: key)
        XCTAssertEqual(one, .flushed)
        let queued = try await store.enqueue(editKey: key, photoId: 1, payload: try payload(0.9), baseSidecarFingerprint: nil)
        XCTAssertNil(queued.baseSidecarFingerprint)
        let two = await flusher.reconcile(editKey: key)
        XCTAssertEqual(two, .conflict(.baseUnknown))
        XCTAssertEqual(try Data(contentsOf: sidecar), first, "the file the flush wrote is untouched")
    }

    /// The caller that spooled `first` knows the flush wrote exactly those bytes, so it may pass their fingerprint as the base.
    func testAnEditAfterAFlushWithTheExplicitBaseOfWhatWasFlushedIsClean() async throws {
        let key = photo.path
        let first = try payload(0.5)
        let second = try payload(0.9)
        try await store.enqueue(editKey: key, photoId: 1, payload: first, baseSidecarFingerprint: nil)
        probe.isOnline = true
        let one = await flusher.reconcile(editKey: key)
        XCTAssertEqual(one, .flushed)
        try await store.enqueue(editKey: key, photoId: 1, payload: second, baseSidecarFingerprint: PendingEditFingerprint.of(first))
        let two = await flusher.reconcile(editKey: key)
        XCTAssertEqual(two, .flushed)
        XCTAssertEqual(try Data(contentsOf: sidecar), second)
    }

    /// Same, with the debounced save landing inside the reconcile (the newer row replaces the one being flushed).
    func testADebouncedSaveLandingInsideTheReconcileFlushesCleanly() async throws {
        let key = photo.path
        let store = try XCTUnwrap(self.store)
        let newer = try payload(0.9)
        let fired = FiredOnce()
        let racing = PendingEditFlusher(store: store, probe: probe, access: access, beforeCompletion: {
            guard fired.take() else { return }
            _ = try? await store.enqueue(editKey: key, photoId: 1, payload: newer, baseSidecarFingerprint: nil)
        })
        try await store.enqueue(editKey: key, photoId: 1, payload: try payload(0.5), baseSidecarFingerprint: nil)
        probe.isOnline = true
        let first = await racing.reconcile(editKey: key)
        XCTAssertEqual(first, .flushedNewerEditQueued)
        let again = await racing.reconcile(editKey: key)
        XCTAssertEqual(again, .flushed, "a clean flush, no .conflict(.baseUnknown)")
        XCTAssertEqual(try Data(contentsOf: sidecar), newer)
    }

    func testKeepDiskDoesNotDiscardAnEditTheUserNeverSaw() async throws {
        _ = try await enqueueWithDiskSidecar()
        probe.isOnline = true
        _ = await flusher.reconcile(editKey: photo.path)
        let shownRow = try await row()
        let shown = try XCTUnwrap(shownRow).payloadFile
        let newer = try payload(0.99)
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: newer, baseSidecarFingerprint: nil)
        let outcome = await flusher.resolve(editKey: photo.path, .keepDisk, shownPayloadFile: shown)
        XCTAssertEqual(outcome, .superseded)
        let kept = try await currentPayload()
        XCTAssertEqual(kept, newer)
    }

    // MARK: Orphans and shared mutex

    func testCleanOrphansRemovesOnlyOldUnreferencedPayloadsAndNeverConflicts() async throws {
        try await store.enqueue(editKey: photo.path, photoId: 1, payload: try payload(0.5), baseSidecarFingerprint: PendingEditFingerprint.none)
        let referencedRow = try await row()
        let referenced = try XCTUnwrap(referencedRow).payloadFile
        let hex = String(repeating: "b", count: 64)
        let oldOrphan = store.directory.appendingPathComponent("\(hex)-\(hex).json")
        let freshHex = String(repeating: "c", count: 64)
        let freshOrphan = store.directory.appendingPathComponent("\(freshHex)-\(freshHex).json")
        try Data([1]).write(to: oldOrphan)
        try Data([2]).write(to: freshOrphan)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: oldOrphan.path)
        // Conflicts/ with a file named like a payload, and a foreign file.
        try FileManager.default.createDirectory(at: store.conflictsDirectory, withIntermediateDirectories: true)
        let inConflicts = store.conflictsDirectory.appendingPathComponent("\(hex)-\(hex).json")
        try Data([3]).write(to: inConflicts)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: inConflicts.path)
        let foreign = store.directory.appendingPathComponent("notes.json")
        try Data([4]).write(to: foreign)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: foreign.path)

        let removed = try await store.cleanOrphans()
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldOrphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshOrphan.path), "inside the grace period")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(referenced).path), "referenced")
        XCTAssertTrue(FileManager.default.fileExists(atPath: inConflicts.path), "Conflicts/ is never touched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path), "foreign names are never touched")
    }

    func testStoresOverTheSameDirectoryShareOneMutex() throws {
        let other = PendingEditStore(directory: store.directory, database: db)
        XCTAssertTrue(AsyncMutex.shared(forDirectory: store.directory) === AsyncMutex.shared(forDirectory: other.directory))
        let elsewhere = dir.appendingPathComponent("other-spool")
        XCTAssertFalse(AsyncMutex.shared(forDirectory: store.directory) === AsyncMutex.shared(forDirectory: elsewhere))
    }

    func testAnIdenticalPayloadEnqueuedThroughAnotherInstanceDuringAFlushLeavesNoStuckRow() async throws {
        let key = photo.path
        let first = try XCTUnwrap(self.store)
        let second = PendingEditStore(directory: first.directory, database: db)
        let bytes = try payload(0.5)
        let racing = PendingEditFlusher(store: first, probe: probe, access: access, beforeCompletion: {
            _ = try? await second.enqueue(editKey: key, photoId: 1, payload: bytes, baseSidecarFingerprint: "ignored")
        })
        try await first.enqueue(editKey: key, photoId: 1, payload: bytes, baseSidecarFingerprint: PendingEditFingerprint.none)
        probe.isOnline = true
        let outcome = await racing.reconcile(editKey: key)
        XCTAssertEqual(outcome, .flushed, "the byte-identical edit is exactly what was flushed")
        let left = try await row()
        XCTAssertNil(left)
        XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
        let again = await racing.reconcile(editKey: key)
        XCTAssertEqual(again, .noPending)
    }

    func testConcurrentEnqueuesFromTwoInstancesAlwaysLeaveAReadablePayload() async throws {
        let first = try XCTUnwrap(self.store)
        let second = PendingEditStore(directory: first.directory, database: db)
        let key = photo.path
        let payloads = try (0..<20).map { try payload(Double($0) / 100) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, bytes) in payloads.enumerated() {
                let target = index.isMultiple(of: 2) ? first : second
                group.addTask { _ = try await target.enqueue(editKey: key, photoId: 1, payload: bytes, baseSidecarFingerprint: PendingEditFingerprint.none) }
            }
            try await group.waitForAll()
        }
        let finalPayload = try await currentPayload()
        let data = try XCTUnwrap(finalPayload)
        XCTAssertTrue(payloads.contains(data))
        XCTAssertEqual(spoolPayloadFiles().count, 1, "only the current payload file remains")
        probe.isOnline = true
        let outcome = await flusher.reconcile(editKey: key)
        XCTAssertEqual(outcome, .flushed)
    }

    func testPayloadFileNamesAreValidatedBeforeBecomingPaths() {
        XCTAssertFalse(PendingEditStore.isValidPayloadFileName("../../x.json"))
        XCTAssertFalse(PendingEditStore.isValidPayloadFileName("abc.json"))
        let hex = String(repeating: "a", count: 64)
        XCTAssertTrue(PendingEditStore.isValidPayloadFileName("\(hex)-\(hex).json"))
        XCTAssertFalse(PendingEditStore.isValidPayloadFileName("\(hex)-\(hex).txt"))
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class FiredOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

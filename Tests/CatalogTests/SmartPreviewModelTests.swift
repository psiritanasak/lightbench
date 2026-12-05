import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

/// Smart Previews batch 5, the queue runner and the model that owns it: build, skip-current, discard, cap, delete all, the availability
/// snapshot, build-on-import, the single offline-edit flusher and its feedback. Real files in a temp folder; offline photos live under a
/// `/Volumes` name that cannot exist.
@MainActor
final class SmartPreviewModelTests: XCTestCase {
    private var dir: URL!
    private var db: CatalogDatabase!
    private var catalog: CatalogModel!
    private var suite: String!
    private var defaults: UserDefaults!
    private let ghostVolume = "/Volumes/PA_NoSuchVolume_\(UUID().uuidString.prefix(8))"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sp-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = try CatalogDatabase(inMemory: true)
        suite = "SmartPreviewModelTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        catalog = CatalogModel(database: db, defaults: defaults)
        catalog.smartPreviews.store = SmartPreviewStore(directory: dir.appendingPathComponent("previews"))
        catalog.installSmartPreviewQueueIfNeeded()
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    /// A suspension point: `wait()` parks the caller until `open()`.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var opened = false
        var isWaiting: Bool { lock.lock(); defer { lock.unlock() }; return continuation != nil }
        func wait() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if opened { lock.unlock(); c.resume() } else { continuation = c; lock.unlock() }
            }
        }
        func open() {
            lock.lock()
            opened = true
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume()
        }
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("condition not reached"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private final class Locked: @unchecked Sendable {
        private let lock = NSLock()
        private var count: Int
        init(_ value: Int) { count = value }
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private func writeJPEG(_ name: String, width: Int = 800, height: Int = 600) throws -> URL {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let url = dir.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func importPhotos(_ urls: [URL]) async throws -> [Photo] {
        _ = try await db.importPhotos(at: urls)
        return try await db.allPhotos()
    }

    private func insertOfflinePhoto(_ name: String) async throws -> Photo {
        let photo = Photo(id: nil, path: "\(ghostVolume)/\(name)", filename: name, fileSize: nil, importedAt: Date())
        try await db.dbQueue.write { database in var row = photo; try row.insert(database) }
        return try await db.allPhotos().first { $0.filename == name }!
    }

    private func previews() async -> [SmartPreviewRecord] { (try? await db.allSmartPreviews()) ?? [] }

    private func waitUntilIdle(timeout: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while catalog.smartPreviewQueueBusy || (catalog.smartPreviews.queue?.isBusy ?? false) {
            if Date() > deadline { XCTFail("queue did not finish"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
    }

    // MARK: Queue runner

    func testRunnerProcessesJobsOneAtATimeAndReportsOnceWhenTheRunEnds() async throws {
        var active = 0
        var peak = 0
        var seen: [Int64] = []
        let queue = SmartPreviewQueue { job in
            active += 1
            peak = max(peak, active)
            seen.append(job.ownerID)
            try? await Task.sleep(nanoseconds: 5_000_000)
            active -= 1
            return .built
        }
        var finished: [(Int, Bool)] = []
        queue.onFinished = { state, automatic in finished.append((state.built, automatic)) }
        let jobs = (1...4).map { SmartPreviewTarget(ownerID: Int64($0), path: "/p/\($0).jpg", filename: "\($0).jpg") }
        XCTAssertEqual(queue.enqueue(jobs, automatic: true), 4)
        while queue.isBusy { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(seen, [1, 2, 3, 4])
        XCTAssertEqual(peak, 1, "single worker")
        XCTAssertEqual(finished.count, 1)
        XCTAssertEqual(finished.first?.0, 4)
        XCTAssertEqual(finished.first?.1, true)
    }

    func testRunnerPauseHoldsBackJobsAndResumeContinues() async throws {
        var seen: [Int64] = []
        let queue = SmartPreviewQueue { job in
            seen.append(job.ownerID)
            try? await Task.sleep(nanoseconds: 20_000_000)
            return .built
        }
        var finishedCount = 0
        queue.onFinished = { _, _ in finishedCount += 1 }
        let jobs = (1...3).map { SmartPreviewTarget(ownerID: Int64($0), path: "/p/\($0).jpg", filename: "\($0).jpg") }
        queue.enqueue(jobs, automatic: false)
        try await Task.sleep(nanoseconds: 5_000_000)
        queue.pause()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(seen, [1], "the job in flight finished; nothing new started while paused")
        XCTAssertTrue(queue.state.isPaused)
        XCTAssertEqual(finishedCount, 0)
        queue.resume()
        while queue.isBusy { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(seen, [1, 2, 3])
        XCTAssertEqual(finishedCount, 1)
    }

    func testRunnerCancelNeverInterruptsTheJobInFlightAndDropsTheRest() async throws {
        var seen: [Int64] = []
        let queue = SmartPreviewQueue { job in
            seen.append(job.ownerID)
            try? await Task.sleep(nanoseconds: 40_000_000)
            return .built
        }
        var summary: SmartPreviewQueueState?
        queue.onFinished = { state, _ in summary = state }
        queue.enqueue((1...4).map { SmartPreviewTarget(ownerID: Int64($0), path: "/p", filename: "\($0)") }, automatic: false)
        try await Task.sleep(nanoseconds: 10_000_000)
        queue.cancel()
        while queue.isBusy { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(seen, [1])
        XCTAssertEqual(summary?.built, 1)
        XCTAssertEqual(summary?.droppedByCancel, 3)
        XCTAssertEqual(summary.flatMap { SmartPreviewFeedback.summary($0, automatic: false)?.kind }, .warning)
    }

    func testAManualEnqueueIntoAnAutomaticRunMakesTheWholeRunManual() async throws {
        let queue = SmartPreviewQueue { _ in
            try? await Task.sleep(nanoseconds: 30_000_000)
            return .built
        }
        var automaticFlag: Bool?
        queue.onFinished = { _, automatic in automaticFlag = automatic }
        queue.enqueue([SmartPreviewTarget(ownerID: 1, path: "/p", filename: "1")], automatic: true)
        queue.enqueue([SmartPreviewTarget(ownerID: 2, path: "/p", filename: "2")], automatic: false)
        while queue.isBusy { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(automaticFlag, false)
    }

    // MARK: Build, skip, discard

    func testBuildCreatesARowAndAFileAndASecondBuildIsAlreadyCurrent() async throws {
        let photos = try await importPhotos([try writeJPEG("a.jpg")])
        let photo = try XCTUnwrap(photos.first)
        XCTAssertEqual(catalog.buildSmartPreviews(for: photos, automatic: false), 1)
        try await waitUntilIdle()
        let record = try await db.smartPreview(forOwnerID: try XCTUnwrap(photo.id))
        let row = try XCTUnwrap(record)
        XCTAssertTrue(catalog.smartPreviews.store.isIntact(row))
        XCTAssertTrue(catalog.smartPreviewSnapshot.previewOwnerIDs.contains(row.photoId))
        let firstBuild = row.builtAt

        catalog.buildSmartPreviews(for: photos, automatic: false)
        try await waitUntilIdle()
        let again = try await db.smartPreview(forOwnerID: try XCTUnwrap(photo.id))
        XCTAssertEqual(again?.builtAt, firstBuild, "a current preview is skipped, not rebuilt")
        let kinds = catalog.postedFeedback.map(\.kind)
        XCTAssertEqual(kinds, [.done, .nothingToDo])
    }

    func testChangingThePreferenceLongEdgeAffectsNewBuildsOnly() async throws {
        catalog.preferences.smartPreviewLongEdge = 2048
        let photos = try await importPhotos([try writeJPEG("big.jpg", width: 3000, height: 2000)])
        catalog.buildSmartPreviews(for: photos, automatic: false)
        try await waitUntilIdle()
        let row = try await db.smartPreview(forOwnerID: try XCTUnwrap(photos.first?.id))
        XCTAssertEqual(row?.longEdge, 2048)
    }

    func testAnOfflinePhotoIsSkippedAndReportedAsNotBuilt() async throws {
        let ghost = try await insertOfflinePhoto("ghost.jpg")
        catalog.buildSmartPreviews(for: [ghost], automatic: false)
        try await waitUntilIdle()
        let row = try await db.smartPreview(forOwnerID: try XCTUnwrap(ghost.id))
        XCTAssertNil(row)
        XCTAssertEqual(catalog.postedFeedback.map(\.kind), [.incomplete], "nothing written for a photo that was asked for: an alert")
    }

    func testAVirtualCopyAndItsMasterBuildOnePreview() async throws {
        let photos = try await importPhotos([try writeJPEG("m.jpg")])
        let master = try XCTUnwrap(photos.first)
        var copy = master
        copy.id = nil
        copy.masterId = master.id
        copy.versionKey = "ab12cd34"
        copy.versionName = "Copy 1"
        let copyRow = copy
        try await db.dbQueue.write { database in var row = copyRow; try row.insert(database) }
        let all = try await db.allPhotos()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(catalog.buildSmartPreviews(for: all, automatic: false), 1)
        try await waitUntilIdle()
        let awaited1 = await previews()
        XCTAssertEqual(awaited1.count, 1)
    }

    func testDiscardRemovesTheRowAndTheFileAndSaysSoWhenThereWasNone() async throws {
        let photos = try await importPhotos([try writeJPEG("d.jpg")])
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        let rows = await previews()
        let row = try XCTUnwrap(rows.first)
        let file = try XCTUnwrap(catalog.smartPreviews.store.fileURL(forKey: row.cacheKey))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        await catalog.discardSmartPreviews(for: photos)
        let awaited2 = await previews()
        XCTAssertTrue(awaited2.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(catalog.smartPreviewSnapshot.previewOwnerIDs.contains(row.photoId))
        XCTAssertEqual(catalog.postedFeedback.last?.kind, .done)
        await catalog.discardSmartPreviews(for: photos)
        XCTAssertEqual(catalog.postedFeedback.last?.kind, .nothingToDo)
    }

    func testDeleteAllRemovesEverythingAndIsRefusedWhileBuilding() async throws {
        let photos = try await importPhotos([try writeJPEG("x.jpg"), try writeJPEG("y.jpg")])
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        let awaited3 = await previews()
        XCTAssertEqual(awaited3.count, 2)
        catalog.smartPreviewQueueBusy = true
        let refused = await catalog.deleteAllSmartPreviews()
        XCTAssertEqual(refused.kind, .error)
        let awaited4 = await previews()
        XCTAssertEqual(awaited4.count, 2)
        catalog.smartPreviewQueueBusy = false
        let done = await catalog.deleteAllSmartPreviews()
        XCTAssertEqual(done.kind, .done)
        let awaited5 = await previews()
        XCTAssertTrue(awaited5.isEmpty)
        let used = await catalog.smartPreviewBytesUsed()
        XCTAssertEqual(used, 0)
    }

    /// Three previews of 600 kB each: an OFFLINE photo's (the oldest) and two local ones.
    private func seedCapFixture() async throws -> Int64 {
        let ghost = try await insertOfflinePhoto("cap-ghost.jpg")
        let photos = try await importPhotos([try writeJPEG("c1.jpg"), try writeJPEG("c2.jpg")]).filter { $0.filename != "cap-ghost.jpg" }
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        let hex = String(repeating: "e", count: 64)
        let ghostID = try XCTUnwrap(ghost.id)
        try await db.saveSmartPreview(SmartPreviewRecord(
            photoId: ghostID, cacheKey: hex, fileSize: 1, mtime: 1, pixelWidth: 1, pixelHeight: 1, longEdge: 1,
            formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: "imageio", colorSpace: "displayP3", bytes: 600_000,
            orientationBaked: true, builtAt: Date(timeIntervalSince1970: 10)))
        let built = await previews()
        for (index, record) in built.filter({ $0.photoId != ghostID }).sorted(by: { $0.photoId < $1.photoId }).enumerated() {
            var changed = record
            changed.builtAt = Date(timeIntervalSince1970: Double(100 + index))
            changed.bytes = 600_000
            try await db.saveSmartPreview(changed)
        }
        return ghostID
    }

    func testTheCapEvictsTheOldestButKeepsTheOfflinePhotosPreviewEvenWithAnEmptyPublishedSnapshot() async throws {
        let ghostID = try await seedCapFixture()
        catalog.smartPreviewSnapshot = SmartPreviewSnapshot()   // as at launch / right after a cap change: the published picture is empty
        let all = await previews()
        XCTAssertEqual(all.count, 3)
        let none = await catalog.enforceSmartPreviewCap()
        XCTAssertEqual(none, 0, "the default cap holds three tiny previews")
        let removed = await catalog.enforceSmartPreviewCap(capBytesOverride: 1_000_000)
        XCTAssertEqual(removed, 2)
        let left = await previews()
        XCTAssertEqual(left.map(\.photoId), [ghostID], "the offline photo's preview survived: the fresh probe protected it")
    }

    func testTheCapEvictsNothingWhenNoFreshSnapshotCanBeComputed() async throws {
        _ = try await seedCapFixture()
        catalog.smartPreviews.freshSnapshotProvider = { nil }
        let removed = await catalog.enforceSmartPreviewCap(capBytesOverride: 1_000_000)
        XCTAssertEqual(removed, 0)
        let left = await previews()
        XCTAssertEqual(left.count, 3)
    }

    func testTheCapIgnoresAStalePublishedSnapshotThatSaysEverythingIsOnline() async throws {
        let ghostID = try await seedCapFixture()
        catalog.smartPreviewSnapshot = SmartPreviewSnapshot()
        let removed = await catalog.enforceSmartPreviewCap(capBytesOverride: 1_000_000)
        XCTAssertEqual(removed, 2)
        let left = await previews()
        XCTAssertEqual(left.map(\.photoId), [ghostID])
    }

    func testAnUnreachableOriginalIsNeverStatted() async throws {
        let ghost = try await insertOfflinePhoto("nostat.jpg")
        let calls = Locked(0)
        catalog.smartPreviews.statOriginal = { _ in calls.increment(); return nil }
        catalog.buildSmartPreviews(for: [ghost], automatic: false)
        try await waitUntilIdle()
        XCTAssertEqual(calls.value, 0, "an offline original is not touched after the probe says so")
        XCTAssertEqual(catalog.postedFeedback.map(\.kind), [.incomplete])
    }

    func testAReachableOriginalIsStatted() async throws {
        let photos = try await importPhotos([try writeJPEG("stat.jpg")])
        let calls = Locked(0)
        let real = catalog.smartPreviews.statOriginal
        catalog.smartPreviews.statOriginal = { path in calls.increment(); return real(path) }
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        XCTAssertEqual(calls.value, 1)
    }

    func testABuildRecordsItsOwnerEditForInFlightRefreshes() async throws {
        let photos = try await importPhotos([try writeJPEG("gen.jpg")])
        let before = catalog.smartPreviews.adjustSeq
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        XCTAssertGreaterThan(catalog.smartPreviews.adjustSeq, before, "a direct snapshot edit is recorded")
    }

    // MARK: Review fixes: refresh coalescing, eviction races, maintenance windows

    func testAnOwnerEditDuringAnInFlightRefreshIsReappliedAndTheRefreshsOfflineIdsStillLand() async throws {
        let gate = Gate()
        catalog.smartPreviews.freshSnapshotProvider = {
            await gate.wait()
            return SmartPreviewSnapshot(offlinePhotoIDs: [9], previewOwnerIDs: [], pending: [:])
        }
        let refresh = Task { await catalog.refreshSmartPreviewSnapshot() }
        try await waitUntil { gate.isWaiting }
        catalog.adjustPreviewOwners(insert: 42)
        gate.open()
        let published = await refresh.value
        XCTAssertTrue(published, "a refresh is never just discarded because an edit happened meanwhile")
        XCTAssertEqual(catalog.smartPreviewSnapshot.offlinePhotoIDs, [9], "the fresh offline ids landed")
        XCTAssertTrue(catalog.smartPreviewSnapshot.previewOwnerIDs.contains(42), "and the new owner is still there")
        XCTAssertTrue(catalog.smartPreviews.adjustLog.isEmpty, "the log is pruned when no refresh is running")
    }

    func testARemovalDuringAnInFlightRefreshIsReappliedToo() async throws {
        let gate = Gate()
        catalog.smartPreviews.freshSnapshotProvider = {
            await gate.wait()
            return SmartPreviewSnapshot(offlinePhotoIDs: [], previewOwnerIDs: [7, 8], pending: [:])
        }
        let refresh = Task { await catalog.refreshSmartPreviewSnapshot() }
        try await waitUntil { gate.isWaiting }
        catalog.adjustPreviewOwners(remove: [7])
        gate.open()
        _ = await refresh.value
        XCTAssertEqual(catalog.smartPreviewSnapshot.previewOwnerIDs, [8])
    }

    // Pins the LOG entries only: the published result is also protected by `snapshotGeneration` (each discard / delete-all refreshes after
    // itself), so a result-level assertion would pass without the log. The log is the second line of defence.
    func testDiscardAndDeleteAllLogTheirOwnerRemovalsForARefreshAlreadyRunning() async throws {
        let photos = try await importPhotos([try writeJPEG("lg1.jpg"), try writeJPEG("lg2.jpg")])
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        let first = try XCTUnwrap(photos[0].id), second = try XCTUnwrap(photos[1].id)
        let gate = Gate()
        let calls = Locked(0)
        catalog.smartPreviews.freshSnapshotProvider = {
            calls.increment()
            if calls.value == 1 { await gate.wait() }
            return SmartPreviewSnapshot(offlinePhotoIDs: [], previewOwnerIDs: [first, second], pending: [:])
        }
        let running = Task { await catalog.refreshSmartPreviewSnapshot() }
        try await waitUntil { gate.isWaiting }
        await catalog.discardSmartPreviews(for: [photos[0]])
        XCTAssertTrue(catalog.smartPreviews.adjustLog.contains { $0.remove.contains(first) }, "the discard is in the owner-edit log")
        let result = await catalog.deleteAllSmartPreviews()
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(catalog.smartPreviews.adjustLog.contains { $0.remove.contains(second) }, "so is Delete All")
        gate.open()
        _ = await running.value
    }

    func testAPreviewRebuiltDuringTheCapsProbeWaitIsNeverEvicted() async throws {
        let ghostID = try await seedCapFixture()
        let gate = Gate()
        catalog.smartPreviews.freshSnapshotProvider = {
            await gate.wait()
            return SmartPreviewSnapshot(offlinePhotoIDs: [ghostID], previewOwnerIDs: [], pending: [:])
        }
        let eviction = Task { await catalog.enforceSmartPreviewCap(capBytesOverride: 1_000_000) }
        try await waitUntil { gate.isWaiting }
        // While it waits, the OLDEST local preview is rebuilt: same owner, a NEW key and a new file.
        let locals = (await previews()).filter { $0.photoId != ghostID }.sorted { $0.builtAt < $1.builtAt }
        let rebuilt = try XCTUnwrap(locals.first)
        let newKey = String(repeating: "f", count: 64)
        _ = try catalog.smartPreviews.store.write(Data([1, 2, 3]), forKey: newKey)
        var row = rebuilt
        row.cacheKey = newKey
        row.bytes = 3
        row.builtAt = Date()
        try await db.saveSmartPreview(row)
        gate.open()
        _ = await eviction.value
        let left = await previews()
        let survivor = try XCTUnwrap(left.first { $0.photoId == rebuilt.photoId })
        XCTAssertEqual(survivor.cacheKey, newKey, "the new row was not deleted by owner")
        let file = try XCTUnwrap(catalog.smartPreviews.store.fileURL(forKey: newKey))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "its HEIC is not orphaned or removed")
        XCTAssertTrue(left.contains { $0.photoId == ghostID })
    }

    func testRemovalSkipsAnyKeyACurrentRowStillReferences() async throws {
        let photos = try await importPhotos([try writeJPEG("keep.jpg")])
        let owner = try XCTUnwrap(photos.first?.id)
        let kept = String(repeating: "1", count: 64)
        let loose = String(repeating: "2", count: 64)
        let store = catalog.smartPreviews.store
        let keptURL = try store.write(Data([1]), forKey: kept)
        let looseURL = try store.write(Data([2]), forKey: loose)
        try await db.saveSmartPreview(SmartPreviewRecord(
            photoId: owner, cacheKey: kept, fileSize: 1, mtime: 1, pixelWidth: 1, pixelHeight: 1, longEdge: 1,
            formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: "imageio", colorSpace: "displayP3", bytes: 1,
            orientationBaked: true, builtAt: Date()))
        await catalog.removeStoreFiles(keys: [kept, loose])
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptURL.path), "a current row still refers to it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: looseURL.path))
    }

    func testAGarbageCollectionSkippedWhileTheQueueRunsHappensWhenItFinishes() async throws {
        let strayKey = String(repeating: "4", count: 64)
        let stray = try catalog.smartPreviews.store.write(Data([9]), forKey: strayKey)
        catalog.smartPreviewQueueBusy = true
        let skipped = await catalog.collectSmartPreviewGarbage()
        XCTAssertEqual(skipped, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path), "a busy queue defers it")
        XCTAssertTrue(catalog.smartPreviews.garbageCollectionSkippedWhileBusy)
        catalog.smartPreviewQueueBusy = false
        await catalog.smartPreviewHousekeepingAfterRun()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path), "the run's end collected it")
        XCTAssertFalse(catalog.smartPreviews.garbageCollectionSkippedWhileBusy)
    }

    /// Housekeeping that runs while the queue is STILL busy (another run started) must not collect, and must keep the flag for the run
    /// that finishes later.
    func testHousekeepingWhileTheQueueIsStillBusyDoesNotCollectAndKeepsTheFlag() async throws {
        let strayKey = String(repeating: "5", count: 64)
        let stray = try catalog.smartPreviews.store.write(Data([9]), forKey: strayKey)
        catalog.smartPreviewQueueBusy = true
        _ = await catalog.collectSmartPreviewGarbage() // skipped: sets the flag
        XCTAssertTrue(catalog.smartPreviews.garbageCollectionSkippedWhileBusy)
        await catalog.smartPreviewHousekeepingAfterRun() // the queue is busy again
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path), "no collection while a build may be writing")
        XCTAssertTrue(catalog.smartPreviews.garbageCollectionSkippedWhileBusy, "the flag waits for the run that finishes")
        catalog.smartPreviewQueueBusy = false
        await catalog.smartPreviewHousekeepingAfterRun()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertFalse(catalog.smartPreviews.garbageCollectionSkippedWhileBusy)
    }

    func testGarbageCollectionRemovesUnreferencedFilesKeepsReferencedOnesAndRespectsTmp() async throws {
        let photos = try await importPhotos([try writeJPEG("gc.jpg")])
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        let rows = await previews()
        let row = try XCTUnwrap(rows.first)
        let store = catalog.smartPreviews.store
        let strayKey = String(repeating: "3", count: 64)
        let stray = try store.write(Data([9]), forKey: strayKey)
        try FileManager.default.createDirectory(at: store.temporaryDirectory, withIntermediateDirectories: true)
        let freshTemp = store.temporaryDirectory.appendingPathComponent(".building-live.heic")
        try Data([5]).write(to: freshTemp)
        let removed = await catalog.collectSmartPreviewGarbage()
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
        let referenced = try XCTUnwrap(store.fileURL(forKey: row.cacheKey))
        XCTAssertTrue(FileManager.default.fileExists(atPath: referenced.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshTemp.path), "a recent temp file of a build in progress is kept")
    }

    func testBuildsAskedForDuringDeleteAllWaitAndRunAfterIt() async throws {
        let photos = try await importPhotos([try writeJPEG("w1.jpg"), try writeJPEG("w2.jpg")])
        catalog.buildSmartPreviews(for: [photos[0]], automatic: true)
        try await waitUntilIdle()
        let gate = Gate()
        catalog.smartPreviews.maintenanceHook = { await gate.wait() }
        let deletion = Task { await catalog.deleteAllSmartPreviews() }
        try await waitUntil { gate.isWaiting }
        XCTAssertGreaterThan(catalog.smartPreviews.maintenanceDepth, 0)
        // An import-triggered build arrives inside the window: held, not started.
        XCTAssertEqual(catalog.buildSmartPreviews(for: [photos[1]], automatic: true), 1)
        XCTAssertFalse(catalog.smartPreviews.queue?.isBusy ?? true, "nothing starts during Delete All")
        XCTAssertEqual(catalog.smartPreviews.deferredBuilds.count, 1)
        gate.open()
        let result = await deletion.value
        XCTAssertEqual(result.kind, .done)
        try await waitUntilIdle()
        let rows = await previews()
        XCTAssertEqual(rows.map(\.photoId), [try XCTUnwrap(photos[1].id)], "the held build ran after the deletion; the deleted one is gone")
        let row = try XCTUnwrap(rows.first)
        XCTAssertTrue(catalog.smartPreviews.store.isIntact(row), "and its file was not removed by the Delete All that came first")
    }

    func testDiscardHoldsBuildsOffAndIsRefusedWhileTheQueueRuns() async throws {
        let photos = try await importPhotos([try writeJPEG("h1.jpg")])
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        catalog.smartPreviewQueueBusy = true
        await catalog.discardSmartPreviews(for: photos)
        XCTAssertEqual(catalog.postedFeedback.last?.kind, .error)
        let kept = await previews()
        XCTAssertEqual(kept.count, 1)
        catalog.smartPreviewQueueBusy = false
        let gate = Gate()
        catalog.smartPreviews.maintenanceHook = { await gate.wait() }
        let discard = Task { await catalog.discardSmartPreviews(for: photos) }
        try await waitUntil { gate.isWaiting }
        catalog.buildSmartPreviews(for: photos, automatic: true)
        XCTAssertFalse(catalog.smartPreviews.queue?.isBusy ?? true)
        gate.open()
        await discard.value
        try await waitUntilIdle()
        let rebuilt = await previews()
        XCTAssertEqual(rebuilt.count, 1, "discarded, then the held build made a new one")
    }

    // MARK: Snapshot

    func testSnapshotMarksPhotosOnAMissingVolumeOfflineAndLocalOnesOnline() async throws {
        let local = try await importPhotos([try writeJPEG("here.jpg")])
        let ghost = try await insertOfflinePhoto("away.jpg")
        await catalog.refreshSmartPreviewSnapshot()
        let snapshot = catalog.smartPreviewSnapshot
        XCTAssertTrue(snapshot.isOffline(ghost))
        XCTAssertFalse(snapshot.isOffline(try XCTUnwrap(local.first)))
        XCTAssertEqual(snapshot.badge(for: ghost), .offline)
        XCTAssertNil(snapshot.badge(for: try XCTUnwrap(local.first)))
        XCTAssertEqual(snapshot.offlineCount(ids: [ghost.id, local.first?.id].compactMap { $0 }), 1)
    }

    func testSnapshotIgnoresAPreviewWhoseFileIsGoneOrFromAnOldFormat() async throws {
        let photos = try await importPhotos([try writeJPEG("s.jpg")])
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        await catalog.refreshSmartPreviewSnapshot()
        XCTAssertEqual(catalog.smartPreviewSnapshot.previewOwnerIDs.count, 1)
        let rows = await previews()
        let row = try XCTUnwrap(rows.first)
        catalog.smartPreviews.store.remove(key: row.cacheKey)
        await catalog.refreshSmartPreviewSnapshot()
        XCTAssertTrue(catalog.smartPreviewSnapshot.previewOwnerIDs.isEmpty, "the file is gone: not usable")
    }

    func testTheAvailabilityFilterReadsTheSnapshotInDisplayedPhotos() async throws {
        let local = try await importPhotos([try writeJPEG("l.jpg")])
        let ghost = try await insertOfflinePhoto("g.jpg")
        await catalog.refresh()
        await catalog.refreshSmartPreviewSnapshot()
        XCTAssertEqual(catalog.displayedPhotos.count, 2)
        catalog.availabilityFilter = .offline
        XCTAssertEqual(catalog.displayedPhotos.compactMap(\.id), [try XCTUnwrap(ghost.id)])
        XCTAssertTrue(catalog.libraryFilterState.isAvailabilityActive)
        catalog.clearFiltersKeepingSort()
        XCTAssertEqual(catalog.availabilityFilter, .all)
        XCTAssertEqual(catalog.displayedPhotos.count, 2)
        _ = local
    }

    func testTheActionTargetCountsOfflinePhotosFromTheSnapshot() async throws {
        let ghost = try await insertOfflinePhoto("t.jpg")
        let local = try await importPhotos([try writeJPEG("t2.jpg")])
        await catalog.refresh()
        await catalog.refreshSmartPreviewSnapshot()
        let localPhoto = try XCTUnwrap(local.first { $0.filename == "t2.jpg" })
        let ids = [ghost.id, localPhoto.id].compactMap { $0 }
        let item = StackGridItem(photo: ghost, role: .plain, stackID: nil, visibleMembers: [], hiddenMemberCount: 0, isCover: false)
        let target = PhotoActionTarget.forCell(
            item, isMissing: false, offlineCount: catalog.smartPreviewSnapshot.offlineCount(ids: StackSelection.ids(for: item)),
            selection: [], selectionTarget: .empty, openEditKey: nil)
        XCTAssertEqual(target.offlineCount, 1)
        let context = PhotoActionContext(mode: .library)
        XCTAssertFalse(PhotoActionMenu.isEnabled(.export, target: target, context: context), "the only photo is offline")
        XCTAssertFalse(PhotoActionMenu.isEnabled(.buildSmartPreviews, target: target, context: context))
        XCTAssertEqual(catalog.smartPreviewSnapshot.offlineCount(ids: ids), 1)
    }

    // MARK: Build on import

    func testBuildOnImportRunsOnlyWithThePreferenceAndOnlyForNewPhotos() async throws {
        let first = try await importPhotos([try writeJPEG("i1.jpg")])
        let before = Set(first.compactMap(\.id))
        let more = try await importPhotos([try writeJPEG("i2.jpg")])
        XCTAssertEqual(more.count, 2)
        await catalog.smartPreviewsAfterImport(newerThan: before)
        XCTAssertFalse(catalog.smartPreviewQueueBusy, "the preference is off by default")
        let awaited10 = await previews()
        XCTAssertTrue(awaited10.isEmpty)

        catalog.preferences.smartPreviewsBuildOnImport = true
        await catalog.smartPreviewsAfterImport(newerThan: Set(more.compactMap(\.id)))
        let awaited11 = await previews()
        XCTAssertTrue(awaited11.isEmpty, "nothing new")
        await catalog.smartPreviewsAfterImport(newerThan: before)
        try await waitUntilIdle()
        let rows = await previews()
        XCTAssertEqual(rows.count, 1, "only the new photo")
        XCTAssertTrue(catalog.postedFeedback.isEmpty, "an automatic run is silent on success")
    }

    // MARK: The one flusher

    func testThereIsOneFlusherAndOneStore() {
        let first = catalog.offlineEditsFlusher()
        XCTAssertNotNil(first)
        XCTAssertTrue(first === catalog.offlineEditsFlusher())
        XCTAssertEqual(catalog.offlineEditsStore()?.directory, catalog.offlineEditsStore()?.directory)
    }

    func testAPassWithNothingSpooledIsSilentButAManualOneSaysSo() async throws {
        await catalog.runOfflineEditsPass(manual: false)
        XCTAssertTrue(catalog.postedFeedback.isEmpty)
        await catalog.runOfflineEditsPass(manual: true)
        XCTAssertEqual(catalog.postedFeedback.map(\.kind), [.nothingToDo])
    }

    func testAConflictingSpoolEntryIsAnAlertAndTheRowShowsOnTheSnapshot() async throws {
        let photos = try await importPhotos([try writeJPEG("c.jpg")])
        let photo = try XCTUnwrap(photos.first)
        // A sidecar exists that the offline edit did not start from.
        var disk = EditState()
        disk.exposureEV = 1
        try SidecarStore.write(disk, forPhotoAt: URL(fileURLWithPath: photo.path))
        defer { try? FileManager.default.removeItem(at: SidecarStore.sidecarURL(for: URL(fileURLWithPath: photo.path))) }
        catalog.activeFolders = [dir.path]   // the catalog holds access to this folder, so the pass can reach the conflict rule
        var offline = EditState()
        offline.contrast = 0.4
        let store = try XCTUnwrap(catalog.offlineEditsStore())
        try await store.enqueue(
            editKey: photo.editKey, photoId: photo.id, payload: try PendingEditStore.payload(state: offline, historyObject: nil),
            baseSidecarFingerprint: PendingEditFingerprint.none)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        await catalog.runOfflineEditsPass(manual: false)
        XCTAssertEqual(catalog.postedFeedback.map(\.kind), [.incomplete])
        XCTAssertEqual(catalog.smartPreviewSnapshot.pendingStatus(for: photo), .conflict)
        // The same unresolved conflict is not announced again by an automatic pass.
        await catalog.runOfflineEditsPass(manual: false)
        XCTAssertEqual(catalog.postedFeedback.count, 1)
        await catalog.runOfflineEditsPass(manual: true)
        XCTAssertEqual(catalog.postedFeedback.count, 2)
        let onDisk = try Data(contentsOf: SidecarStore.sidecarURL(for: URL(fileURLWithPath: photo.path)))
        XCTAssertTrue(String(decoding: onDisk, as: UTF8.self).contains("exposureEV"), "the disk file was never overwritten")
    }

    func testCleanOrphansQuarantinesInsteadOfDeleting() async throws {
        let store = try XCTUnwrap(catalog.offlineEditsStore())
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let hex = String(repeating: "d", count: 64)
        let orphan = store.directory.appendingPathComponent("\(hex)-\(hex).json")
        try Data([9]).write(to: orphan)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: orphan.path)
        await catalog.cleanOfflineEditsOrphans()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        let kept = store.directory.appendingPathComponent("Quarantine").appendingPathComponent(orphan.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: kept), Data([9]), "moved, never deleted")
    }

    // MARK: Source pins

    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    func testLaunchPassesTheRestoreReportToTheSmartPreviewStartAndTheStartIsSkippedUnderTests() throws {
        let model = try source("Sources/UI/CatalogModel.swift")
        XCTAssertTrue(model.contains("startSmartPreviews(restoreReport: restoreReport)"))
        XCTAssertTrue(model.contains("if !CatalogDatabase.isRunningUnderXCTest { await MainActor.run { self?.startSmartPreviews"))
        let ext = try source("Sources/UI/CatalogModel+SmartPreviews.swift")
        XCTAssertTrue(ext.contains("SpoolCleanupPolicy.shouldCleanOrphans(\n            restoreReport: restoreReport"))
        XCTAssertTrue(ext.contains("didMountNotification"))
    }

    func testTheBackgroundPassNeverPromptsAndNeverCreatesASecondFlusher() throws {
        let ext = try source("Sources/UI/CatalogModel+SmartPreviews.swift")
        let code = ext.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        for forbidden in ["NSOpenPanel", "resolveOrRequest", "requestFolderAccess"] {
            XCTAssertFalse(code.contains(forbidden), forbidden)
        }
        XCTAssertEqual(ext.components(separatedBy: "PendingEditFlusher(").count - 1, 1, "exactly one construction site")
        let all = ["Sources/UI/CatalogModel.swift", "Sources/UI/ContentView.swift", "Sources/App/PhotoAppApp.swift"]
        for file in all { XCTAssertFalse(try source(file).contains("PendingEditFlusher("), file) }
    }

    func testCancelOnTheActivityRowReachesTheQueue() throws {
        XCTAssertTrue(try source("Sources/UI/ContentView.swift").contains("if kind == .smartPreviews { catalog.cancelSmartPreviews() }"))
    }
}

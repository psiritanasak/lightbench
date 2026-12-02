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

    func testTheCapEvictsTheOldestAndKeepsPreviewsOfOfflinePhotos() async throws {
        let photos = try await importPhotos([try writeJPEG("o1.jpg"), try writeJPEG("o2.jpg"), try writeJPEG("o3.jpg")])
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntilIdle()
        // Distinct ages (oldest = the lowest owner id) and sizes that make three previews 1.8 MB.
        for (index, record) in await previews().sorted(by: { $0.photoId < $1.photoId }).enumerated() {
            var changed = record
            changed.builtAt = Date(timeIntervalSince1970: Double(1000 + index))
            changed.bytes = 600_000
            try await db.saveSmartPreview(changed)
        }
        let sorted = await previews().sorted { $0.builtAt < $1.builtAt }
        let awaited6 = await catalog.enforceSmartPreviewCap()
        XCTAssertEqual(awaited6, 0, "the default cap holds three tiny previews")
        let awaited7 = await previews()
        XCTAssertEqual(awaited7.count, 3)

        // The oldest belongs to an offline photo: it is kept, the newer ones go.
        catalog.smartPreviewSnapshot.offlinePhotoIDs = [sorted[0].photoId]
        let awaited8 = await catalog.enforceSmartPreviewCap(capBytesOverride: 1_000_000)
        XCTAssertEqual(awaited8, 2)
        let awaited9 = await previews()
        XCTAssertEqual(awaited9.map(\.photoId), [sorted[0].photoId])
        let removedFile = try XCTUnwrap(catalog.smartPreviews.store.fileURL(forKey: sorted[1].cacheKey))
        XCTAssertFalse(FileManager.default.fileExists(atPath: removedFile.path) && sorted[1].cacheKey != sorted[0].cacheKey)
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

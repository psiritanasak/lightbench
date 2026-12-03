import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

// MARK: - Doubles

private final class StubProbe: OriginalAvailabilityProbe, @unchecked Sendable {
    private let lock = NSLock()
    private var answer: OriginalAvailability = .unreachable(.volumeOffline)
    var current: OriginalAvailability {
        get { lock.lock(); defer { lock.unlock() }; return answer }
        set { lock.lock(); answer = newValue; lock.unlock() }
    }
    func availability(ofFileAtPath path: String) async -> OriginalAvailability { current }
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

/// Records every call: a preview session must never reach the folder-access panel.
private final class RecordingFolderAccess: SidecarFolderAccessing {
    var requests = 0
    var resolves = 0
    /// True = report the drive as away (what the real access does for an unmounted volume).
    var driveAway = false
    /// Runs on every resolve (the load resolves just before it reads the saved history): lets a test change the file in between.
    var onResolve: (() -> Void)?
    func resolvedURL(for folder: URL) -> URL? { resolves += 1; onResolve?(); return nil }
    func resolveOrRequest(for folder: URL, message: String) -> SidecarFolderAccess.Outcome {
        requests += 1
        if driveAway { return .failed(SidecarFolderAccess.VolumeAwayError(volumeName: "Card", folderName: folder.lastPathComponent)) }
        return .declined
    }
}

// MARK: - Tests

@MainActor
final class SmartPreviewEditingTests: XCTestCase {
    private var dir: URL!
    private var folder: URL!
    private var probe: StubProbe!
    private var access: StubAccess!
    private var folderAccess: RecordingFolderAccess!
    private var db: CatalogDatabase!
    private var env: SmartPreviewEnvironment!
    private var doc: ImageDocumentModel!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sp-edit-\(UUID().uuidString)", isDirectory: true)
        folder = dir.appendingPathComponent("Offline", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        probe = StubProbe()
        access = StubAccess()
        folderAccess = RecordingFolderAccess()
        db = try CatalogDatabase(inMemory: true)
        let spool = PendingEditStore(directory: dir.appendingPathComponent("spool"), database: db)
        env = SmartPreviewEnvironment(
            database: db, store: SmartPreviewStore(directory: dir.appendingPathComponent("store")), spool: spool,
            flusher: PendingEditFlusher(store: spool, probe: probe, access: access), probe: probe,
            retryTimeout: 0.01, pollInterval: .milliseconds(20))
        doc = ImageDocumentModel(folderAccess: folderAccess)
        doc.smartPreviews = env
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Fixtures

    private func writeJPEG(to url: URL, width: Int, height: Int, orientation: Int? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [:]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    /// A catalog photo whose file is NOT on disk (its drive is "offline"), optionally with a built preview.
    private func makePhoto(
        name: String = "IMG_9.jpg", withPreview: Bool = true, previewSize: (Int, Int) = (64, 32), orientation: Int? = nil, baked: Bool = true
    ) async throws -> Photo {
        let path = folder.appendingPathComponent(name).path
        let photo = try await db.dbQueue.write { database -> Photo in
            var row = Photo(path: path, filename: name, importedAt: Date())
            try row.insert(database)
            return row
        }
        guard withPreview, let id = photo.id else { return photo }
        let scratch = dir.appendingPathComponent("scratch-\(UUID().uuidString).jpg")
        try writeJPEG(to: scratch, width: previewSize.0, height: previewSize.1, orientation: orientation)
        let data = try Data(contentsOf: scratch)
        let key = SmartPreviewRecord.cacheKey(
            path: photo.path, fileSize: 1000, mtime: 5, formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: "imageio")
        try env.store.write(data, forKey: key)
        try await db.saveSmartPreview(SmartPreviewRecord(
            photoId: id, cacheKey: key, fileSize: 1000, mtime: 5, pixelWidth: previewSize.0, pixelHeight: previewSize.1,
            longEdge: 2560, formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: "imageio",
            colorSpace: "displayP3", bytes: Int64(data.count), orientationBaked: baked, builtAt: Date()))
        return photo
    }

    private func sidecar(of photo: Photo) -> URL { SidecarStore.sidecarURL(for: URL(fileURLWithPath: photo.path)) }

    private func spooledState(_ photo: Photo) async throws -> EditState? {
        let spool = env.spool
        guard let row = try await spool.pendingEdit(forEditKey: photo.editKey), let data = spool.payloadData(for: row) else { return nil }
        return try JSONDecoder().decode(EditState.self, from: data)
    }

    // MARK: Load branching

    func testOfflineOriginalWithAPreviewOpensTheShortPreview() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        XCTAssertNil(doc.loadErrorMessage)
        XCTAssertEqual(doc.currentImage?.extent.size, CGSize(width: 64, height: 32))
        XCTAssertFalse(doc.currentRawOrientationIsUp, "the RAW eyedropper's fast path stays off on a preview")
        XCTAssertFalse(doc.isLoadInFlight)
        XCTAssertEqual(folderAccess.requests, 0)
    }

    func testReachableOriginalOpensTheOriginalEvenWhenAPreviewExists() async throws {
        let photo = try await makePhoto()
        try writeJPEG(to: URL(fileURLWithPath: photo.path), width: 40, height: 20)
        probe.current = .reachable
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.currentImage?.extent.size, CGSize(width: 40, height: 20), "a preview is never preferred over a reachable original")
    }

    func testOfflineWithoutAPreviewIsRefusedWithTheReason() async throws {
        let photo = try await makePhoto(withPreview: false)
        await doc.load(photo: photo)
        XCTAssertNil(doc.currentImage)
        XCTAssertTrue(doc.loadErrorMessage?.contains("no Smart Preview") == true, doc.loadErrorMessage ?? "nil")
        XCTAssertFalse(doc.isLoadInFlight)
    }

    func testAMissingFileOnAMountedDriveIsNotEditedFromAPreview() async throws {
        let photo = try await makePhoto()
        probe.current = .unreachable(.fileMissing)
        await doc.load(photo: photo)
        XCTAssertNil(doc.currentImage)
        XCTAssertNotNil(doc.loadErrorMessage)
        XCTAssertEqual(doc.sourceKind, .original)
    }

    func testWithoutAnEnvironmentTheOldPathIsUntouched() async throws {
        doc.smartPreviews = nil
        let photo = try await makePhoto()
        try writeJPEG(to: URL(fileURLWithPath: photo.path), width: 24, height: 12)
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.currentImage?.extent.size, CGSize(width: 24, height: 12))
    }

    func testABakedPreviewIsNotRotatedAgainButAnUnbakedOneIs() async throws {
        let baked = try await makePhoto(name: "baked.jpg", previewSize: (64, 32), orientation: 6, baked: true)
        await doc.load(photo: baked)
        XCTAssertEqual(doc.currentImage?.extent.size, CGSize(width: 64, height: 32), "orientationBaked: the tag is ignored")
        let unbaked = try await makePhoto(name: "unbaked.jpg", previewSize: (64, 32), orientation: 6, baked: false)
        await doc.load(photo: unbaked)
        XCTAssertEqual(doc.currentImage?.extent.size, CGSize(width: 32, height: 64), "not baked: the file's own orientation applies")
    }

    func testAnUnreadablePreviewFileIsRefusedNotShownBlank() async throws {
        let photo = try await makePhoto()
        let fetched = try await db.smartPreview(forOwnerID: try XCTUnwrap(photo.id))
        let record = try XCTUnwrap(fetched)
        try Data("not an image, same size as nothing".utf8).write(to: try XCTUnwrap(env.store.fileURL(forKey: record.cacheKey)))
        await doc.load(photo: photo)
        XCTAssertNil(doc.currentImage)
        XCTAssertNotNil(doc.loadErrorMessage, "a damaged preview file never opens a blank editor")
    }

    // MARK: Save routing

    func testASaveOnAPreviewGoesToTheSpoolAndNeverTheOfflineFolder() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        doc.editState.exposureEV = 1
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        let spooled = try await spooledState(photo)
        XCTAssertEqual(spooled?.exposureEV, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar(of: photo).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "the offline folder is never created or touched")
        XCTAssertEqual(doc.sidecarSaveStatus, .waitingForOriginal(edits: 1))
        XCTAssertEqual(folderAccess.requests, 0, "no folder-access panel for a preview session")
        let row = try await env.spool.pendingEdit(forEditKey: photo.editKey)
        XCTAssertNil(row?.baseSidecarFingerprint, "the sidecar was not read, so its base is unknown")
    }

    func testTheSpoolHoldsTheHistoryToo() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        doc.editState.exposureEV = 1
        doc.saveSidecarNowForTesting()
        doc.editState.contrast = 0.4
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        let fetchedRow = try await env.spool.pendingEdit(forEditKey: photo.editKey)
        let row = try XCTUnwrap(fetchedRow)
        let data = try XCTUnwrap(env.spool.payloadData(for: row))
        let archive = try XCTUnwrap(SidecarStore.historyArchive(fromData: data))
        XCTAssertEqual(archive.entries.count, 3, "Opened + two steps")
        XCTAssertEqual(doc.sidecarSaveStatus, .waitingForOriginal(edits: 2))
    }

    func testReopeningAPreviewRestoresTheSpooledEditsAndHistory() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        doc.editState.exposureEV = 1
        doc.saveSidecarNowForTesting()
        doc.editState.contrast = 0.4
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        let other = ImageDocumentModel(folderAccess: folderAccess)
        other.smartPreviews = env
        await other.load(photo: photo)
        XCTAssertEqual(other.editState.exposureEV, 1)
        XCTAssertEqual(other.editState.contrast, 0.4)
        XCTAssertTrue(other.canUndo, "the undo history came back with the spooled edits")
        if case .waitingForOriginal = other.sidecarSaveStatus {} else { XCTFail("chip shows waiting edits: \(other.sidecarSaveStatus)") }
    }

    func testRawNativeChangesDoNotTryToRedecodeAnOfflineOriginal() async throws {
        let photo = try await makePhoto(name: "IMG_1.NEF")
        await doc.load(photo: photo)
        doc.editState.boostAmount = 0.3
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertFalse(doc.isLoadingImage)
        XCTAssertNil(doc.loadErrorMessage, "no decode of the offline file was attempted")
        XCTAssertEqual(doc.sourceKind, .smartPreview)
    }

    // MARK: Feature gates on the model

    func testFeatureEntryPointsRefuseOnAPreviewWithTheReason() async throws {
        let photo = try await makePhoto(name: "IMG_2.NEF")
        await doc.load(photo: photo)
        XCTAssertNotNil(doc.featureReason(.rawNativeControls), "a RAW photo's RAW controls are off")
        XCTAssertNil(doc.autoCrop(aspectRatio: nil))
        XCTAssertTrue(doc.autoCropMessage?.contains("needs the original") == true)
        XCTAssertNil(doc.autoStraighten())
        XCTAssertNil(doc.autoUpright(.level))
        XCTAssertNil(doc.detectDust())
        doc.selectSubject()
        XCTAssertTrue(doc.subjectMaskMessage?.contains("needs the original") == true)
        doc.generateDepth()
        XCTAssertTrue(doc.depthMaskMessage?.contains("needs the original") == true)
        doc.setProtectSkin(true)
        XCTAssertTrue(doc.skinProtectionMessage?.contains("needs the original") == true)
        XCTAssertFalse(doc.editState.styleProtectSkin)
    }

    func testANonRawPreviewKeepsItsRawControlsGateOff() async throws {
        let photo = try await makePhoto(name: "IMG_3.jpg")
        await doc.load(photo: photo)
        XCTAssertNil(doc.featureReason(.rawNativeControls))
        XCTAssertNotNil(doc.featureReason(.autoCrop))
    }

    // MARK: Hot swap

    private func editOffline(_ photo: Photo, exposure: Double = 1) async throws {
        await doc.load(photo: photo)
        doc.editState.exposureEV = exposure
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
    }

    private func bringOriginalBack(_ photo: Photo) throws {
        try writeJPEG(to: URL(fileURLWithPath: photo.path), width: 40, height: 20)
        probe.current = .reachable
    }

    func testAnOpenPreviewNoticesTheOriginalButNeverSwapsBySelf() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        XCTAssertFalse(doc.originalAvailableToSwitch)
        try bringOriginalBack(photo)
        for _ in 0..<100 where !doc.originalAvailableToSwitch { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(doc.originalAvailableToSwitch)
        XCTAssertEqual(doc.sourceKind, .smartPreview, "offered, never swapped silently")
        XCTAssertEqual(doc.currentImage?.extent.size, CGSize(width: 64, height: 32))
    }

    func testSwitchFlushesTheSpoolThenLoadsTheOriginalKeepingHistory() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        doc.editState.contrast = 0.4
        doc.saveSidecarNowForTesting()
        try bringOriginalBack(photo)
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.currentImage?.extent.size, CGSize(width: 40, height: 20))
        XCTAssertEqual(doc.editState.exposureEV, 1)
        XCTAssertEqual(doc.editState.contrast, 0.4)
        XCTAssertEqual(doc.historyEntries.count, 3, "the undo history survived the swap")
        XCTAssertTrue(doc.canUndo)
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecar(of: photo)))
        XCTAssertEqual(onDisk.exposureEV, 1)
        let remaining = try await env.spool.pendingEdit(forEditKey: photo.editKey)
        XCTAssertNil(remaining, "the spool entry is gone after a flush")
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        XCTAssertFalse(doc.originalAvailableToSwitch)
    }

    /// The chip counts edits made since the last save that reached the file: the history kept across the Switch was flushed by it.
    func testTheWaitingChipAfterASwitchCountsOnlyEditsMadeAfterIt() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        doc.editState.contrast = 0.4
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        // The edit file loses its history key just before the load reads it (as an older file has none), so the load starts a
        // fresh history and the kept one is swapped back over it: the case where the load's own index is the wrong yardstick.
        let editFile = sidecar(of: photo)
        folderAccess.onResolve = {
            guard let data = try? Data(contentsOf: editFile),
                  var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["_history"] != nil else { return }
            object["_history"] = nil
            if let stripped = try? JSONSerialization.data(withJSONObject: object) { try? stripped.write(to: editFile) }
        }
        try bringOriginalBack(photo)
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.historyEntries.count, 3, "the kept history was put back")
        folderAccess.driveAway = true
        doc.editState.contrast = 0.7
        doc.flushPendingSidecarSave()
        await doc.waitForOfflineSavesForTesting()
        XCTAssertEqual(doc.sidecarSaveStatus, .waitingForOriginal(edits: 1), "one new edit, not the whole kept history")
    }

    func testSwitchWithNothingSpooledJustLoadsTheOriginal() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        try bringOriginalBack(photo)
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .original)
    }

    func testSwitchWhileTheOriginalIsStillOfflineStaysOnThePreviewAndSaysSo() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo)
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        XCTAssertFalse(doc.postedFeedback.isEmpty)
        let spooled = try await spooledState(photo)
        XCTAssertEqual(spooled?.exposureEV, 1, "the edits are still kept")
    }

    func testSwitchWithoutFolderPermissionKeepsTheEditsAndStays() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo)
        try bringOriginalBack(photo)
        access.isGranted = false
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        XCTAssertFalse(doc.postedFeedback.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar(of: photo).path))
        let spooled = try await spooledState(photo)
        XCTAssertNotNil(spooled)
    }

    // MARK: Conflict

    private func foreignSidecar(_ photo: Photo, exposure: Double) throws {
        var state = EditState()
        state.exposureEV = exposure
        try SidecarStore.write(state, forPhotoAt: URL(fileURLWithPath: photo.path))
    }

    func testAChangedEditFileOpensTheConflictChoiceAndWritesNothing() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        try foreignSidecar(photo, exposure: 3)
        let before = try Data(contentsOf: sidecar(of: photo))
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        let conflict = try XCTUnwrap(doc.offlineConflict)
        XCTAssertEqual(conflict.photoName, "IMG_9.jpg")
        XCTAssertFalse(conflict.reason.isEmpty)
        XCTAssertEqual(try Data(contentsOf: sidecar(of: photo)), before, "a conflict never overwrites the disk file")
        doc.dismissOfflineConflict()
        XCTAssertNil(doc.offlineConflict)
        let spooled = try await spooledState(photo)
        XCTAssertEqual(spooled?.exposureEV, 1, "dismissing keeps the offline edits")
    }

    func testKeepDiskDiscardsTheOfflineEditsAndLoadsTheDiskState() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        try foreignSidecar(photo, exposure: 3)
        await doc.switchToOriginal()
        await doc.resolveOfflineConflict(.keepDisk)
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.editState.exposureEV, 3)
        let spooled = try await spooledState(photo)
        XCTAssertNil(spooled)
        XCTAssertNil(doc.offlineConflict)
    }

    func testKeepOfflineBacksUpTheDiskFileThenWritesTheOfflineEdits() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        try foreignSidecar(photo, exposure: 3)
        await doc.switchToOriginal()
        await doc.resolveOfflineConflict(.keepOffline)
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.editState.exposureEV, 1)
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecar(of: photo)))
        XCTAssertEqual(onDisk.exposureEV, 1)
        let backups = (try? FileManager.default.contentsOfDirectory(atPath: env.spool.conflictsDirectory.path)) ?? []
        XCTAssertEqual(backups.count, 1, "the replaced file is kept in the spool's Conflicts folder")
    }

    // MARK: Review fixes

    func testReopeningRightAfterASaveRestoresTheNewestPayload() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        doc.editState.exposureEV = 1
        doc.saveSidecarNowForTesting() // queued, deliberately NOT awaited
        await doc.load(photo: photo)
        XCTAssertEqual(doc.editState.exposureEV, 1, "the load waited for the queued spool write")
        doc.editState.contrast = 0.4
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        let spooled = try await spooledState(photo)
        XCTAssertEqual(spooled?.exposureEV, 1, "the newer edit did not replace the older one")
        XCTAssertEqual(spooled?.contrast, 0.4)
    }

    func testConflictTextIsChosenByOutcome() {
        typealias R = PendingEditReconcile.ConflictReason
        let unknown = OfflineConflictText.explanation(for: R.baseUnknown)
        XCTAssertTrue(unknown.contains("unedited settings"))
        XCTAssertTrue(unknown.contains("REPLACES"))
        XCTAssertTrue(OfflineConflictText.backupNote(for: R.baseUnknown).contains("PendingEdits/Conflicts/"))
        XCTAssertFalse(OfflineConflictText.explanation(for: R.diskChanged).contains("unedited settings"))
        XCTAssertTrue(OfflineConflictText.backupNote(for: R.diskChanged).contains("PendingEdits/Conflicts/"))
        XCTAssertTrue(OfflineConflictText.backupNote(for: R.diskRemoved).contains("no saved file"))
        XCTAssertEqual(Set([R.baseUnknown, .diskChanged, .diskRemoved, .diskUnreadable].map { OfflineConflictText.explanation(for: $0) }).count, 4)
        XCTAssertTrue(SmartPreviewFeatureGate.baselineNote.contains("Edits saved with the original are not shown"))
    }

    func testAnUnreadableBaselineConflictCarriesTheBaseUnknownReason() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo)
        try bringOriginalBack(photo)
        try foreignSidecar(photo, exposure: 3)
        await doc.switchToOriginal()
        XCTAssertEqual(doc.offlineConflict?.reasonCase, .baseUnknown)
        XCTAssertEqual(doc.offlineConflict?.photo.id, photo.id)
    }

    func testOpeningAnotherPhotoMidSwitchReloadsAndAlertsNothingForTheWrongPhoto() async throws {
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_OTHER.jpg")
        try await editOffline(photo)
        try bringOriginalBack(photo)
        try writeJPEG(to: URL(fileURLWithPath: other.path), width: 30, height: 30)
        try foreignSidecar(photo, exposure: 3) // the switch would raise a conflict
        let switching = Task { await doc.switchToOriginal() }
        await doc.load(photo: other)
        await switching.value
        XCTAssertEqual(doc.currentURL?.path, other.path)
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertNil(doc.offlineConflict)
        XCTAssertTrue(doc.postedFeedback.isEmpty)
        XCTAssertEqual(doc.currentImage?.extent.size, CGSize(width: 30, height: 30))
    }

    func testEditsMadeDuringTheFlushAreFlushedBeforeTheReload() async throws {
        let spool = env.spool
        let fired = LockedFlag()
        let model = doc!
        let hooked = PendingEditFlusher(store: spool, probe: probe, access: access, beforeCompletion: {
            guard fired.setOnce() else { return }
            await MainActor.run { model.editState.contrast = 0.7 }
        })
        env.flusher = hooked
        doc.smartPreviews = env
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.editState.contrast, 0.7, "the edit typed during the flush survived the reload")
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecar(of: photo)))
        XCTAssertEqual(onDisk.contrast, 0.7, "and it was written to the file, not left behind in the spool")
        XCTAssertEqual(onDisk.exposureEV, 1)
        let remaining = try await spooledState(photo)
        XCTAssertNil(remaining)
    }

    func testEditsTypedWhileTheOriginalReloadsAreAdoptedNotStranded() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        let model = doc!
        let fired = LockedFlag()
        // `load(from:)` calls this first: an edit typed at that moment is flushed into the SPOOL (the source is still a preview).
        doc.willSwitchPhoto = {
            guard fired.setOnce() else { return }
            model.editState.contrast = 0.9
        }
        await doc.switchToOriginal()
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.editState.contrast, 0.9, "the late edit was brought in")
        XCTAssertEqual(doc.editState.exposureEV, 1)
        let leftover = try await spooledState(photo)
        XCTAssertNil(leftover, "nothing is left in the spool")
    }

    /// Keep Saved, then an edit typed during the reload: the late row was derived from the offline state, not from the file the user
    /// just chose to keep, so it must NOT be adopted over it. It stays queued and the next pass reports a conflict.
    func testKeepSavedIsNotReversedByAnEditTypedDuringTheReload() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        try foreignSidecar(photo, exposure: 3)
        let chosen = try Data(contentsOf: sidecar(of: photo))
        await doc.switchToOriginal()
        XCTAssertNotNil(doc.offlineConflict)
        let model = doc!
        let fired = LockedFlag()
        doc.willSwitchPhoto = {
            guard fired.setOnce() else { return }
            model.editState.contrast = 0.9
        }
        await doc.resolveOfflineConflict(.keepDisk)
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.editState.exposureEV, 3, "the file the user kept is what is open")
        XCTAssertNotEqual(doc.editState.contrast, 0.9)
        XCTAssertEqual(try Data(contentsOf: sidecar(of: photo)), chosen, "the kept file is untouched")
        let left = try await spooledState(photo)
        XCTAssertEqual(left?.contrast, 0.9, "the late edit stays queued, not discarded")
        let outcome = await env.flusher.reconcile(editKey: photo.editKey)
        guard case .conflict = outcome else { return XCTFail("expected a conflict, got \(outcome)") }
    }

    /// A normal switch where something else rewrites the sidecar between the flush and the reload.
    func testAnExternalChangeBetweenFlushAndReloadIsNotOverwrittenByTheLateEdit() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        let model = doc!
        let fired = LockedFlag()
        let url = sidecar(of: photo)
        doc.willSwitchPhoto = {
            guard fired.setOnce() else { return }
            var other = EditState()
            other.exposureEV = 5
            try? JSONEncoder().encode(other).write(to: url, options: .atomic)
            model.editState.contrast = 0.9
        }
        await doc.switchToOriginal()
        XCTAssertEqual(doc.editState.exposureEV, 5)
        let written = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: url))
        XCTAssertEqual(written.exposureEV, 5)
        XCTAssertEqual(written.contrast, 0, "the external file was not replaced by the late edit")
        let left = try await spooledState(photo)
        XCTAssertEqual(left?.contrast, 0.9)
        let outcome = await env.flusher.reconcile(editKey: photo.editKey)
        guard case .conflict = outcome else { return XCTFail("expected a conflict, got \(outcome)") }
    }

    func testUndoRedoAndHistoryJumpsAreOffWhileSwitching() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        let model = doc!
        var observed: [Bool] = []
        doc.willSwitchPhoto = {
            let before = model.editState
            model.undo(); model.redo(); model.revertToOriginal()
            observed.append(model.editState == before)
        }
        await doc.switchToOriginal()
        XCTAssertEqual(observed, [true], "undo, redo and revert did nothing while the switch was running")
    }

    func testTheUnreadableFileTextDoesNotPromiseAReplacement() {
        let text = OfflineConflictText.explanation(for: .diskUnreadable)
        XCTAssertTrue(text.contains("only if its bytes can be read"))
        XCTAssertTrue(OfflineConflictText.backupNote(for: .diskUnreadable).contains("left untouched"))
    }

    func testAnUnavailableOpenGivesTheLoadingFlagBack() async throws {
        let photo = try await makePhoto(withPreview: false)
        doc.markLoadingImageForTesting()
        XCTAssertTrue(doc.isLoadingImage)
        await doc.load(photo: photo)
        XCTAssertFalse(doc.isLoadingImage)
        XCTAssertFalse(doc.isLoadInFlight)
    }

    func testRetouchSpotsCannotBePlacedOnAPreview() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        XCTAssertNil(doc.addRetouchSpot())
        XCTAssertNil(doc.addRetouchSpot(atNormalized: (0.5, 0.5), radius: 0.02))
        XCTAssertTrue(doc.editState.retouchSpots.isEmpty)
        XCTAssertTrue(doc.retouchMessage?.contains("needs the original") == true)
    }

    func testPasteOnAPreviewIsSpooledAndReportedWrittenNotSkipped() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        var source = EditState()
        source.contrast = 0.5
        let result = doc.pasteSettings(source, groups: Set(SyncGroup.allCases))
        XCTAssertEqual(result, .written)
        await doc.waitForOfflineSavesForTesting()
        let spooled = try await spooledState(photo)
        XCTAssertEqual(spooled?.contrast, 0.5)
        XCTAssertEqual(folderAccess.requests, 0)
    }

    func testTheChipDoesNotPromiseWhatTheSpoolCannotKeep() {
        let status = SidecarSaveStatusPresentation.make(for: .waitingForOriginal(edits: 2), sidecarFileName: "a.photoapp.json")
        XCTAssertEqual(status?.title, "2 edits waiting for the original")
        XCTAssertFalse(status?.help.contains("Nothing is lost") == true)
    }

    // MARK: Join with the catalog's single flusher

    func testTheEditorSwitchAndABackgroundPassNeverFlushTheSameKeyTwice() async throws {
        let spool = env.spool
        let writes = FlushCounter()
        env.flusher = PendingEditFlusher(store: spool, probe: probe, access: access, afterSidecarWrite: { writes.bump() })
        doc.smartPreviews = env
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        let flusher = env.flusher
        async let background = flusher.reconcileAll()
        await doc.switchToOriginal()
        let outcomes = await background
        // Counts real WRITES of the edit file, not completions: when the background pass flushes first, the Editor's own flush may queue the
        // identical payload again and the Switch pass then completes it as `alreadyApplied` (no write). That re-queue comes from the test seam
        // `saveSidecarNowForTesting`, which leaves the debounced save armed (in production the work item clears itself when it fires). Measured: counting completions failed
        // about 2 in 14 fresh-process runs with both completions carrying the same payload fingerprint.
        XCTAssertEqual(writes.count, 1, "one instance, one gate: the key was written exactly once")
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertTrue(doc.postedFeedback.isEmpty)
        XCTAssertFalse(outcomes.values.contains { if case .conflict = $0 { return true } else { return false } })
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecar(of: photo)))
        XCTAssertEqual(onDisk.exposureEV, 1)
    }

    /// The reported repro: flush P, go offline again, reopen P on its preview (it opens at defaults: the offline sidecar cannot be
    /// read), edit. The file still holds the flushed edits, so this must end in a conflict, never a silent overwrite.
    func testReopeningAfterAFlushAndEditingFromDefaultsIsAConflictNotAnOverwrite() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        let other = try await makePhoto(name: "IMG_Y.jpg")
        await doc.load(photo: other) // closing P settles its debounced save into the spool first
        try bringOriginalBack(photo)
        let flushed = await env.flusher.reconcile(editKey: photo.editKey)
        XCTAssertEqual(flushed, .flushed)
        let saved = try Data(contentsOf: sidecar(of: photo))
        probe.current = .unreachable(.volumeOffline)
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        XCTAssertEqual(doc.editState.exposureEV, 0, "the preview opens at defaults")
        doc.editState.contrast = 0.3
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        probe.current = .reachable
        let outcome = await env.flusher.reconcile(editKey: photo.editKey)
        XCTAssertEqual(outcome, .conflict(.baseUnknown))
        XCTAssertEqual(try Data(contentsOf: sidecar(of: photo)), saved, "the saved edits were not replaced")
    }

    /// A preview session's last edit is still inside the debounce when the drive returns and the same photo is reopened: the early flush
    /// queues it on the spool chain, and the original's settle must wait for that write, or it loads the old file and the edit lands later.
    func testReopeningAPreviewPhotoWithTheDriveBackLoadsItsLastEditAndIsNotBlocked() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sourceKind, .smartPreview)
        doc.editState.exposureEV = 1 // typed, still inside the debounce
        try bringOriginalBack(photo)
        probe.current = .reachable
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.editState.exposureEV, 1, "the late edit reached the file before it was read")
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        let remaining = try await env.spool.pendingEdit(forEditKey: photo.editKey)
        XCTAssertNil(remaining)
    }

    /// Second route: the background pass flushes the row BEFORE the Editor reads the spool, which then finds nothing.
    func testAPassThatFlushedBeforeTheEditorOpenedStillLeavesAConflictForDefaultsEdits() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        let other = try await makePhoto(name: "IMG_X.jpg")
        await doc.load(photo: other) // leave P
        try bringOriginalBack(photo)
        let flushed = await env.flusher.reconcileAll()
        XCTAssertEqual(flushed[photo.editKey], .flushed)
        probe.current = .unreachable(.volumeOffline)
        await doc.load(photo: photo)
        doc.editState.contrast = 0.3
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        probe.current = .reachable
        let outcome = await env.flusher.reconcile(editKey: photo.editKey)
        XCTAssertEqual(outcome, .conflict(.baseUnknown))
    }

    func testABackgroundPassSkipsTheKeyTheEditorHasOpen() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        let outcomes = await env.flusher.reconcileAll(skipping: [photo.editKey])
        XCTAssertTrue(outcomes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar(of: photo).path), "the open photo's file was not written")
        let spooled = try await spooledState(photo)
        XCTAssertEqual(spooled?.exposureEV, 1)
    }

    /// If a pass does flush the open key anyway (it started before the preview was opened), the next preview edit is based on what
    /// that pass wrote: no false conflict.
    func testAFlushOfTheOpenKeyDoesNotMakeTheNextPreviewEditAConflict() async throws {
        let photo = try await makePhoto()
        try await editOffline(photo, exposure: 1)
        try bringOriginalBack(photo)
        let flushed = await env.flusher.reconcile(editKey: photo.editKey)
        XCTAssertEqual(flushed, .flushed)
        probe.current = .unreachable(.volumeOffline) // still looking at the preview
        doc.editState.contrast = 0.4
        doc.saveSidecarNowForTesting()
        await doc.waitForOfflineSavesForTesting()
        probe.current = .reachable
        let again = await env.flusher.reconcile(editKey: photo.editKey)
        XCTAssertEqual(again, .flushed)
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecar(of: photo)))
        XCTAssertEqual(onDisk.contrast, 0.4)
    }

    func testTheEditorBuildsNoFlusherOfItsOwn() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in ["SmartPreviewEditing", "SmartPreviewBanner", "ImageDocumentModel", "ContentView"] {
            let text = try String(contentsOf: root.appendingPathComponent("Sources/UI/\(file).swift"), encoding: .utf8)
            XCTAssertFalse(text.contains("PendingEditFlusher("), file)
            XCTAssertFalse(text.contains("PendingEditStore(directory"), file)
        }
    }

    func testTheEditorTellsTheCatalogWhenItSpoolsOrResolves() async throws {
        let calls = EditorCallCounter()
        env.didChange = { calls.bump() }
        doc.smartPreviews = env
        let photo = try await makePhoto()
        try await editOffline(photo)
        XCTAssertGreaterThan(calls.count, 0)
        let before = calls.count
        try bringOriginalBack(photo)
        await doc.switchToOriginal()
        XCTAssertGreaterThan(calls.count, before)
    }

    // MARK: Pins

    func testTheModelNeverCallsTheSidecarWriterFromThePreviewBranch() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Sources/UI/ImageDocumentModel.swift"), encoding: .utf8)
        let route = try XCTUnwrap(text.range(of: "if sourceKind == .smartPreview {")?.lowerBound)
        let firstWrite = try XCTUnwrap(text.range(of: "folderAccess.resolveOrRequest(for: folder")?.lowerBound)
        XCTAssertLessThan(route, firstWrite, "the spool branch comes before any folder access or sidecar write in saveSidecarNow")
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func setOnce() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

private final class FlushCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func bump() { lock.lock(); value += 1; lock.unlock() }
}

private final class EditorCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func bump() { lock.lock(); value += 1; lock.unlock() }
}

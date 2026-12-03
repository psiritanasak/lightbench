import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

/// An ORIGINAL session (the file is open, not a Smart Preview) whose drive is unplugged: the edits go to the same durable spool a preview
/// session uses, based on the edit file the session loaded, and a later successful direct save supersedes them.
@MainActor
final class AwayDriveEditingTests: XCTestCase {
    private final class GateFlag: @unchecked Sendable { var isOpen = false }

    private final class Probe: OriginalAvailabilityProbe, @unchecked Sendable {
        func availability(ofFileAtPath path: String) async -> OriginalAvailability { .reachable }
    }

    private final class FlusherAccess: PendingEditFolderAccess, @unchecked Sendable {
        var denied = false
        func beginAccess(toFolder folder: URL) async -> PendingEditFolderGrant {
            denied ? .denied : PendingEditFolderGrant(isGranted: true, end: {})
        }
    }
    private var flusherAccess: FlusherAccess!
    private var denyFlusherAccess: Bool { get { flusherAccess.denied } set { flusherAccess.denied = newValue } }

    /// Grants a scoped URL for the test folder, or reports the drive as away, like the real `SidecarFolderAccess` does.
    private final class Access: SidecarFolderAccessing {
        let scoped: URL
        var away = false
        /// False = the folder has no sidecar bookmark (it came in by drop / Finder-open): resolving fails and asking would open a panel.
        var hasBookmark = true
        var requests = 0
        init(_ scoped: URL) { self.scoped = scoped }
        func resolvedURL(for folder: URL) -> URL? { away || !hasBookmark ? nil : scoped }
        func resolveOrRequest(for folder: URL, message: String) -> SidecarFolderAccess.Outcome {
            requests += 1
            return away ? .failed(SidecarFolderAccess.VolumeAwayError(volumeName: "Card", folderName: folder.lastPathComponent)) : .granted(scoped)
        }
    }

    private var dir: URL!
    private var db: CatalogDatabase!
    private var env: SmartPreviewEnvironment!
    private var access: Access!
    private var doc: ImageDocumentModel!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("away-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bookmark = try dir.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        var stale = false
        let scoped = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
        access = Access(scoped)
        db = try CatalogDatabase(inMemory: true)
        let spool = PendingEditStore(directory: dir.appendingPathComponent("spool"), database: db)
        let probe = Probe()
        flusherAccess = FlusherAccess()
        env = SmartPreviewEnvironment(
            database: db, store: SmartPreviewStore(directory: dir.appendingPathComponent("store")), spool: spool,
            flusher: PendingEditFlusher(store: spool, probe: probe, access: flusherAccess), probe: probe,
            retryTimeout: 0.01, pollInterval: .milliseconds(20))
        doc = ImageDocumentModel(folderAccess: access)
        doc.smartPreviews = env
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Fixtures

    private func makePhoto(name: String = "IMG_1.jpg") async throws -> Photo {
        let url = dir.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return try await db.dbQueue.write { database -> Photo in
            var row = Photo(path: url.path, filename: name, importedAt: Date())
            try row.insert(database)
            return row
        }
    }

    private func sidecarURL(_ photo: Photo) -> URL { SidecarStore.sidecarURL(for: URL(fileURLWithPath: photo.path)) }

    /// Writes an edit file as a normal save would and returns its exact bytes.
    @discardableResult
    private func writeSidecar(_ photo: Photo, exposure: Double) throws -> Data {
        var state = EditState()
        state.exposureEV = exposure
        return try SidecarStore.write(state, forPhotoAt: URL(fileURLWithPath: photo.path))
    }

    private func row(_ photo: Photo) async throws -> PendingEdit? { try await env.spool.pendingEdit(forEditKey: photo.editKey) }

    private func spooledExposure(_ photo: Photo) async throws -> Double? {
        guard let row = try await row(photo), let data = env.spool.payloadData(for: row) else { return nil }
        return try JSONDecoder().decode(EditState.self, from: data).exposureEV
    }

    private func editAndSave(_ exposure: Double) async {
        doc.editState.exposureEV = exposure
        doc.flushPendingSidecarSave()
        await doc.waitForOfflineSavesForTesting()
    }

    // MARK: Routing

    func testAnAwaySaveQueuesTheEditsAgainstTheEditFileTheSessionLoaded() async throws {
        let photo = try await makePhoto()
        let original = try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sourceKind, .original)
        access.away = true
        await editAndSave(0.8)
        let queued = try await row(photo)
        XCTAssertEqual(queued?.baseSidecarFingerprint, PendingEditFingerprint.of(original), "the base is the file this session loaded")
        let exposure = try await spooledExposure(photo)
        XCTAssertEqual(exposure, 0.8)
        XCTAssertEqual(doc.sidecarSaveStatus, .waitingForOriginal(edits: 1))
        XCTAssertNil(doc.sidecarSaveErrorMessage, "the edits are safe: nothing to alert about")
        XCTAssertEqual(try Data(contentsOf: sidecarURL(photo)), original, "the edit file on the unreachable drive is never touched")
    }

    func testAPhotoWithNoEditFileQueuesAgainstTheNoneBase() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.5)
        let queued = try await row(photo)
        XCTAssertEqual(queued?.baseSidecarFingerprint, PendingEditFingerprint.none)
    }

    func testAnUnreadableEditFileAtLoadIsNeverQueuedAgainst() async throws {
        let photo = try await makePhoto()
        try Data("{ not json".utf8).write(to: sidecarURL(photo))
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.5)
        let queued = try await row(photo)
        XCTAssertNil(queued, "no known base: nothing may be queued against that file")
        guard case .writeFailed = doc.sidecarSaveStatus else { return XCTFail("the amber chip says the edits are not saved") }
    }

    // MARK: Reconnecting

    func testTheFlusherWritesTheQueuedEditsWhenNothingChangedOnDisk() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        let outcome = await env.flusher.reconcile(editKey: photo.editKey)
        XCTAssertEqual(outcome, .flushed)
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.8)
    }

    func testAFileChangedMeanwhileIsAConflictNeverOverwritten() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        let theirs = try writeSidecar(photo, exposure: 1.7) // changed on another machine
        let outcome = await env.flusher.reconcile(editKey: photo.editKey)
        guard case .conflict = outcome else { return XCTFail("expected a conflict, got \(outcome)") }
        XCTAssertEqual(try Data(contentsOf: sidecarURL(photo)), theirs)
    }

    func testALaterDirectSaveSupersedesTheQueuedRow() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        let queued = try await row(photo)
        XCTAssertNotNil(queued)
        access.away = false // the drive is back; the next save writes directly
        await editAndSave(0.9)
        let after = try await row(photo)
        XCTAssertNil(after, "the file now holds the latest state: the older queued payload must never be replayed over it")
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.9)
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
    }

    func testCheckAgainSavesDirectlyOnceTheDriveIsBack() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        access.away = false
        await doc.checkForOriginalNow()
        await doc.waitForOfflineSavesForTesting()
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.8)
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        let after = try await row(photo)
        XCTAssertNil(after)
    }

    func testARowThisSessionDidNotQueueIsKept() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        var other = EditState()
        other.exposureEV = 3
        try await env.spool.enqueue(
            editKey: photo.editKey, photoId: photo.id, payload: try PendingEditStore.payload(state: other, historyObject: nil),
            baseSidecarFingerprint: "someone-else")
        await editAndSave(0.4) // a normal direct save: the drive is fine
        let kept = try await row(photo)
        XCTAssertNotNil(kept, "only rows queued by this session's away saves are superseded")
    }

    // MARK: Rows this session did not queue, the background pass, closing the session

    /// A row that appears AFTER the load (another process queued it) can still be there when an away save runs. It must not be replaced.
    func testAnAwaySaveNeverReplacesARowAnotherSessionQueued() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        var theirs = EditState()
        theirs.exposureEV = 3
        await doc.load(photo: photo)
        try await env.spool.enqueue(
            editKey: photo.editKey, photoId: photo.id, payload: try PendingEditStore.payload(state: theirs, historyObject: nil),
            baseSidecarFingerprint: "their-base")
        access.away = true
        await editAndSave(0.8)
        let kept = try await row(photo)
        XCTAssertEqual(kept?.baseSidecarFingerprint, "their-base")
        let exposure = try await spooledExposure(photo)
        XCTAssertEqual(exposure, 3, "the earlier session's edits are untouched")
        XCTAssertTrue(doc.awayQueuedEditKeys.isEmpty, "this session claimed nothing")
        guard case .writeFailed = doc.sidecarSaveStatus else { return XCTFail("the chip says the new edits are not kept") }
        XCTAssertNotNil(doc.sidecarSaveErrorMessage)
    }

    func testASecondAwaySaveReplacesTheRowThisSessionQueued() async throws {
        let photo = try await makePhoto()
        let original = try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        await editAndSave(0.9)
        let queued = try await row(photo)
        XCTAssertEqual(queued?.baseSidecarFingerprint, PendingEditFingerprint.of(original), "the base stays the file the session loaded")
        let exposure = try await spooledExposure(photo)
        XCTAssertEqual(exposure, 0.9)
        XCTAssertNil(doc.sidecarSaveErrorMessage)
    }

    /// The catalog's background pass must leave the open session's queued rows alone: the session saves them itself (and a flush of
    /// "no edit file at load" would make the Editor's next save look like it meets a foreign file).
    func testTheBackgroundPassSkipsTheOpenSessionsQueuedRows() async throws {
        let photo = try await makePhoto()
        let original = try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        access.away = false
        let keys = doc.awayQueuedEditKeys
        let outcomes = await env.flusher.reconcileAll(skippingProvider: { keys })
        XCTAssertNil(outcomes[photo.editKey], "skipped")
        let still = try await row(photo)
        XCTAssertNotNil(still)
        XCTAssertEqual(try Data(contentsOf: sidecarURL(photo)), original, "the file was not written behind the Editor's back")
    }

    func testRetryingWhenTheVolumeMountsSavesDirectlyAndSupersedes() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        access.away = false
        await doc.retryAwayEditsIfReachable()
        await doc.waitForOfflineSavesForTesting()
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.8)
        let after = try await row(photo)
        XCTAssertNil(after)
        XCTAssertTrue(doc.awayQueuedEditKeys.isEmpty)
    }

    func testClosingTheSessionWithQueuedEditsAsksForAPass() async throws {
        var requests = 0
        env.requestFlushPass = { requests += 1 }
        doc.smartPreviews = env
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_2.jpg")
        await doc.load(photo: photo)
        await doc.load(photo: other) // nothing queued: no request
        XCTAssertEqual(requests, 0)
        access.away = true
        await editAndSave(0.8)
        await doc.load(photo: photo) // leaving `other` with edits queued
        XCTAssertEqual(requests, 1)
    }

    // MARK: The automatic retry never asks; a stale away enqueue stays silent

    /// A volume mounting must never bring up a panel the user did not ask for: with no sidecar bookmark the automatic retry leaves the
    /// edits queued and waits for the user's own Check Again or next edit.
    func testTheAutomaticRetryNeverOpensAPanel() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        access.away = false
        access.hasBookmark = false
        let before = access.requests
        await doc.retryAwayEditsIfReachable() // automatic
        XCTAssertEqual(access.requests, before, "no resolveOrRequest: it would have opened a panel")
        let queued = try await row(photo)
        XCTAssertNotNil(queued, "the edits stay queued")
        XCTAssertNil(doc.sidecarSaveErrorMessage)
    }

    func testTheAutomaticRetrySavesSilentlyWhenFolderAccessIsInHand() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        access.away = false
        await doc.retryAwayEditsIfReachable()
        await doc.waitForOfflineSavesForTesting()
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.8)
        XCTAssertNil(doc.sidecarSaveErrorMessage)
    }

    /// An away enqueue still waiting its turn on the spool chain when a direct save succeeds must do nothing: no row, no false chip.
    func testAnAwayEnqueueSupersededBeforeItRunsLeavesNoRowAndAnOkChip() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        doc.editState.exposureEV = 0.8
        doc.flushPendingSidecarSave() // queues the away enqueue; it cannot run before the next suspension point
        access.away = false
        doc.editState.exposureEV = 0.9
        doc.flushPendingSidecarSave() // the direct save succeeds first
        await doc.waitForOfflineSavesForTesting()
        let row = try await row(photo)
        XCTAssertNil(row)
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        XCTAssertNil(doc.sidecarSaveErrorMessage)
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.9)
    }

    /// Leaving a photo whose away save is still waiting for its turn on the spool chain must not lose that save: the load waits for it
    /// before clearing the session's queued keys.
    func testSwitchingPhotosWaitsForTheOutgoingAwaySaveToQueue() async throws {
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_2.jpg")
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        doc.appendToOfflineSaveTailForTesting { try? await Task.sleep(nanoseconds: 300_000_000) } // a slow earlier spool write
        doc.editState.exposureEV = 0.8
        doc.flushPendingSidecarSave() // the away enqueue now waits behind the slow write
        await doc.load(photo: other) // must wait for it, then clear the keys
        await doc.waitForOfflineSavesForTesting()
        let queued = try await row(photo)
        XCTAssertNotNil(queued, "the outgoing photo's last edits were queued, not dropped")
        let exposure = try await spooledExposure(photo)
        XCTAssertEqual(exposure, 0.8)
    }

    // MARK: Opening an original while a row waits in the spool

    private func queueRow(_ photo: Photo, exposure: Double, base: String) async throws {
        var state = EditState()
        state.exposureEV = exposure
        try await env.spool.enqueue(
            editKey: photo.editKey, photoId: photo.id, payload: try PendingEditStore.payload(state: state, historyObject: nil),
            baseSidecarFingerprint: base)
    }

    func testOpeningAnOriginalSettlesAWaitingRowAndLoadsItsEdits() async throws {
        let photo = try await makePhoto()
        let original = try writeSidecar(photo, exposure: 0.2)
        try await queueRow(photo, exposure: 0.9, base: PendingEditFingerprint.of(original))
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sourceKind, .original)
        XCTAssertEqual(doc.editState.exposureEV, 0.9, "the queued edits were written first, then loaded")
        let remaining = try await row(photo)
        XCTAssertNil(remaining)
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        doc.editState.exposureEV = 1.1
        doc.flushPendingSidecarSave()
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 1.1, "later saves work normally")
    }

    func testAConflictedRowOpensTheDiskFileButRefusesSavesAndKeepsTheRow() async throws {
        let photo = try await makePhoto()
        let theirs = try writeSidecar(photo, exposure: 1.7)
        try await queueRow(photo, exposure: 0.9, base: "an-older-file")
        let before = try await row(photo)
        await doc.load(photo: photo)
        XCTAssertEqual(doc.editState.exposureEV, 1.7, "the edit file on disk is shown")
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.conflict), "the chip tells the user at once")
        doc.editState.exposureEV = 2.5
        doc.flushPendingSidecarSave()
        XCTAssertEqual(try Data(contentsOf: sidecarURL(photo)), theirs, "the edit file is not overwritten")
        let after = try await row(photo)
        XCTAssertEqual(after?.payloadFile, before?.payloadFile, "the waiting row is untouched")
        XCTAssertEqual(after?.status, .conflict)
        XCTAssertNotNil(doc.sidecarSaveErrorMessage, "one alert on the user's first edit")
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.conflict))
    }

    func testABlockedSessionNeverQueuesANewRowWhenTheDriveGoesAway() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 1.7)
        try await queueRow(photo, exposure: 0.9, base: "an-older-file")
        let before = try await row(photo)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(2.5)
        let after = try await row(photo)
        XCTAssertEqual(after?.payloadFile, before?.payloadFile, "a row this session did not queue is never replaced")
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.conflict))
    }

    func testAnOrdinaryOpenWithoutARowIsUnchanged() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        XCTAssertEqual(doc.editState.exposureEV, 0.2)
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        await editAndSave(0.6)
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.6)
    }

    func testReopeningAfterTheRowIsResolvedUnblocksSaves() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 1.7)
        try await queueRow(photo, exposure: 0.9, base: "an-older-file")
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.conflict))
        try await env.spool.remove(editKey: photo.editKey) // the user resolved it elsewhere
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        await editAndSave(0.4)
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.4)
    }

    private func diskExposure(_ photo: Photo) throws -> Double {
        try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo))).exposureEV
    }

    func testReopeningTheSamePhotoFlushesTheSessionsOwnAwayRowAndIsNotBlocked() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8)
        access.away = false // the drive is back, nothing retried yet
        await doc.load(photo: photo)
        XCTAssertEqual(doc.editState.exposureEV, 0.8)
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        let remaining = try await row(photo)
        XCTAssertNil(remaining)
        XCTAssertEqual(try diskExposure(photo), 0.8)
    }

    func testAPendingEditAndTheSamePhotoReopenedWithTheDriveBackIsNotAConflict() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.8) // a row queued
        access.away = false
        doc.editState.exposureEV = 1.0 // typed, still inside the debounce
        doc.appendToOfflineSaveTailForTesting { try? await Task.sleep(nanoseconds: 300_000_000) } // the row's removal is queued behind a slow write
        await doc.load(photo: photo) // the flush saves it directly and supersedes the row; the settle must wait for that removal
        XCTAssertEqual(doc.sidecarSaveStatus, .ok, "not .refusedQueuedEdits / a conflict")
        XCTAssertEqual(doc.editState.exposureEV, 1.0)
        let remaining = try await row(photo)
        XCTAssertNil(remaining)
        XCTAssertEqual(try diskExposure(photo), 1.0)
    }

    func testTheChipsReloadUnblocksOnceTheRowIsGone() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 1.7)
        try await queueRow(photo, exposure: 0.9, base: "an-older-file")
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.conflict))
        try await env.spool.remove(editKey: photo.editKey)
        await doc.reloadCurrentPhotoFromSidecar()
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        await editAndSave(0.3)
        XCTAssertEqual(try diskExposure(photo), 0.3)
    }

    // MARK: Ways out of a blocked original

    private func openBlockedByConflict(_ photo: Photo) async throws {
        try writeSidecar(photo, exposure: 1.7)
        try await queueRow(photo, exposure: 0.9, base: "an-older-file")
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.conflict))
    }

    func testResolvingAConflictByKeepingTheOfflineEditsWritesThemAndUnblocks() async throws {
        let photo = try await makePhoto()
        try await openBlockedByConflict(photo)
        await doc.resolveQueuedEdits()
        let conflict = try XCTUnwrap(doc.offlineConflict, "the existing keep-saved / keep-offline sheet opens")
        XCTAssertEqual(conflict.editKey, photo.editKey)
        await doc.resolveOfflineConflict(.keepOffline)
        XCTAssertNil(doc.offlineConflict)
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        XCTAssertEqual(doc.editState.exposureEV, 0.9)
        XCTAssertEqual(try diskExposure(photo), 0.9)
        let remaining = try await row(photo)
        XCTAssertNil(remaining)
        await editAndSave(0.4)
        XCTAssertEqual(try diskExposure(photo), 0.4)
    }

    func testResolvingAConflictByKeepingTheSavedEditsDiscardsTheRowAndUnblocks() async throws {
        let photo = try await makePhoto()
        try await openBlockedByConflict(photo)
        await doc.resolveQueuedEdits()
        await doc.resolveOfflineConflict(.keepDisk)
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        XCTAssertEqual(doc.editState.exposureEV, 1.7)
        let remaining = try await row(photo)
        XCTAssertNil(remaining)
        await editAndSave(0.4)
        XCTAssertEqual(try diskExposure(photo), 0.4)
    }

    func testAConflictAnswerForAPhotoThatIsNoLongerOpenIsIgnored() async throws {
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_2.jpg")
        try await openBlockedByConflict(photo)
        await doc.resolveQueuedEdits()
        await doc.load(photo: other)
        await doc.resolveOfflineConflict(.keepDisk)
        let kept = try await row(photo)
        XCTAssertNotNil(kept, "an answer is never applied after the photo was closed")
    }

    func testNeedsReconnectOffersTheGrantAndSettlesOnceGranted() async throws {
        let photo = try await makePhoto()
        let original = try writeSidecar(photo, exposure: 0.2)
        try await queueRow(photo, exposure: 0.9, base: PendingEditFingerprint.of(original))
        denyFlusherAccess = true
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.needsReconnect))
        let before = access.requests
        denyFlusherAccess = false // what the user's grant achieves
        await doc.resolveQueuedEdits()
        XCTAssertEqual(access.requests, before + 1, "the user-initiated action asks for the folder")
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        XCTAssertEqual(doc.editState.exposureEV, 0.9)
        XCTAssertEqual(try diskExposure(photo), 0.9)
    }

    func testADamagedRowCanBeDiscardedAndTheSessionUnblocks() async throws {
        let photo = try await makePhoto()
        let original = try writeSidecar(photo, exposure: 0.2)
        try await queueRow(photo, exposure: 0.9, base: PendingEditFingerprint.of(original))
        let queuedRow = try await row(photo)
        let queued = try XCTUnwrap(queuedRow)
        let payload = dir.appendingPathComponent("spool").appendingPathComponent(queued.payloadFile)
        try FileManager.default.removeItem(at: payload)
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.unusable))
        await doc.discardQueuedEdits()
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
        let remaining = try await row(photo)
        XCTAssertNil(remaining)
        XCTAssertEqual(doc.editState.exposureEV, 0.2, "the file on disk is untouched")
        await editAndSave(0.4)
        XCTAssertEqual(try diskExposure(photo), 0.4)
    }

    // MARK: Round 2: warnings and safe discard

    func testTheConflictSheetWarnsWhenTheUserEditedSinceOpening() async throws {
        let photo = try await makePhoto()
        try await openBlockedByConflict(photo)
        doc.editState.exposureEV = 2.5 // in memory only: saves are refused
        await doc.resolveQueuedEdits()
        XCTAssertEqual(doc.offlineConflict?.discardsOpenEdits, true)
        doc.dismissOfflineConflict()
        XCTAssertEqual(doc.queuedRowKind, .conflict)
    }

    func testTheConflictSheetWarnsAfterUndoThenADifferentEditEvenAtTheSameHistoryIndex() async throws {
        let photo = try await makePhoto()
        await doc.load(photo: photo)
        await editAndSave(0.3)
        await editAndSave(0.6) // a persisted history of three entries
        try await queueRow(photo, exposure: 0.9, base: "an-older-file")
        await doc.load(photo: photo) // reopened over the waiting row: the persisted history is restored
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.conflict))
        XCTAssertEqual(doc.currentHistoryIndex, 2, "the restored history cursor")
        doc.undo()
        doc.editState.exposureEV = 3.5 // a different edit: the cursor is back at 2 although the state is not the opened one
        await doc.resolveQueuedEdits() // finalizes the burst
        XCTAssertEqual(doc.currentHistoryIndex, 2)
        XCTAssertEqual(doc.offlineConflict?.discardsOpenEdits, true)
    }

    func testTheConflictSheetDoesNotWarnWhenTheEditWasUndoneBackToTheOpenedState() async throws {
        let photo = try await makePhoto()
        try await openBlockedByConflict(photo)
        doc.editState.exposureEV = 2.5
        doc.flushPendingSidecarSave()
        doc.undo()
        await doc.resolveQueuedEdits()
        XCTAssertEqual(doc.offlineConflict?.discardsOpenEdits, false, "nothing differs from what a reload brings back")
    }

    func testTheConflictSheetDoesNotWarnWhenNothingWasEdited() async throws {
        let photo = try await makePhoto()
        try await openBlockedByConflict(photo)
        await doc.resolveQueuedEdits()
        XCTAssertEqual(doc.offlineConflict?.discardsOpenEdits, false)
    }

    func testAWriteFailureKeepsTheEditsAndOffersNoDiscard() async throws {
        let photo = try await makePhoto()
        let original = try writeSidecar(photo, exposure: 0.2)
        try await queueRow(photo, exposure: 0.9, base: PendingEditFingerprint.of(original))
        let before = try await row(photo)
        // A read-only folder: the flusher's atomic write cannot create its temp file, a failure with a perfectly good payload.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        await doc.load(photo: photo)
        guard case .refusedQueuedEdits(.failedToWrite) = doc.sidecarSaveStatus else {
            return XCTFail("a write failure is not 'damaged': \(doc.sidecarSaveStatus)")
        }
        await doc.discardQueuedEdits()
        let after = try await row(photo)
        XCTAssertEqual(after?.payloadFile, before?.payloadFile, "intact edits are never discarded")
    }

    func testADiscardNeverRemovesARowThatChangedSinceTheBlock() async throws {
        let photo = try await makePhoto()
        let original = try writeSidecar(photo, exposure: 0.2)
        try await queueRow(photo, exposure: 0.9, base: PendingEditFingerprint.of(original))
        let queuedRow = try await row(photo)
        let queued = try XCTUnwrap(queuedRow)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("spool").appendingPathComponent(queued.payloadFile))
        await doc.load(photo: photo)
        XCTAssertEqual(doc.sidecarSaveStatus, .refusedQueuedEdits(.unusable))
        try await queueRow(photo, exposure: 1.3, base: "a-newer-base") // another session replaced the row after the block was built
        await doc.discardQueuedEdits()
        // The newer row was not discarded: the reload settled it (the new payload inherits the row's valid base) into the edit file.
        XCTAssertEqual(try diskExposure(photo), 1.3, "the newer edits survive")
        XCTAssertEqual(doc.sidecarSaveStatus, .ok)
    }

    // MARK: Edits made to the outgoing photo while a switch is loading

    /// The UI does not stop edits during a load (the Adjust sidebar stays live until `currentImage == nil`; `isLoadInFlight` only gates
    /// menu items), so an edit between the load's first flush and its commit must still reach the OUTGOING photo's own edit file.
    func testAnEditDuringTheSwitchIsSavedToTheOutgoingPhotoNotTheIncomingOne() async throws {
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_2.jpg")
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        var fired = false
        doc.loadCommitProbeForTesting = { [doc] in
            guard !fired else { return }
            fired = true
            doc?.editState.exposureEV = 0.7
        }
        await doc.load(photo: other)
        XCTAssertTrue(fired)
        let onDisk = try JSONDecoder().decode(EditState.self, from: try Data(contentsOf: sidecarURL(photo)))
        XCTAssertEqual(onDisk.exposureEV, 0.7, "the late edit reached the outgoing photo's file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL(other).path), "never written to the incoming photo")
        XCTAssertEqual(doc.editState.exposureEV, 0, "the incoming photo shows its own state")
    }

    func testAnEditDuringTheSwitchIsQueuedForTheOutgoingPhotoWhenItsDriveIsAway() async throws {
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_2.jpg")
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        var fired = false
        doc.loadCommitProbeForTesting = { [doc] in
            guard !fired else { return }
            fired = true
            doc?.editState.exposureEV = 0.8
        }
        await doc.load(photo: other)
        await doc.waitForOfflineSavesForTesting()
        XCTAssertTrue(fired)
        let queued = try await row(photo)
        XCTAssertNotNil(queued, "the late edit was queued, not dropped by the key clearing")
        let exposure = try await spooledExposure(photo)
        XCTAssertEqual(exposure, 0.8)
    }

    /// The final loop of `load(from:)` (after the settle's own wait): the wait for the spool chain is itself a suspension point. The probe
    /// runs at the start of each pass, AFTER the settle wait, so it can park a slow link on the chain first. An edit that is saved
    /// directly while the load waits appends a NEW link past the awaited task: the loop must see the chain moved and run a second pass.
    func testASaveStartedDuringTheFinalLoopWaitIsQueuedToo() async throws {
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_2.jpg")
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.5) // a row is queued: the load's final loop waits for the chain from now on
        nonisolated(unsafe) let model = doc!
        var passes = 0
        doc.loadCommitProbeForTesting = {
            passes += 1
            guard passes == 1 else { return }
            model.appendToOfflineSaveTailForTesting { try? await Task.sleep(nanoseconds: 300_000_000) }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 50_000_000)
                model.editState.exposureEV = 0.9
                model.flushPendingSidecarSave() // saved while the load waits: a new link behind the awaited task
            }
        }
        await doc.load(photo: other)
        await doc.waitForOfflineSavesForTesting()
        XCTAssertEqual(passes, 2, "the chain moved during the wait, so the loop looked again, once")
        let exposure = try await spooledExposure(photo)
        XCTAssertEqual(exposure, 0.9, "the late edit was queued, not dropped by the commit clearing the keys")
    }

    /// A save that starts BY ITSELF during the wait (the debounced work item fires after it cleared `sidecarSaveWorkItem`) appends a
    /// new link past the task being awaited: the load must notice the chain moved even though no save is pending any more.
    func testADebouncedSaveFiringInsideTheFinalLoopWaitIsQueuedToo() async throws {
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_2.jpg")
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        await editAndSave(0.5)
        nonisolated(unsafe) let model = doc!
        var passes = 0
        doc.loadCommitProbeForTesting = {
            passes += 1
            guard passes == 1 else { return }
            // A slow link longer than the 1 s debounce: the edit's own debounced save fires inside the wait and lands behind it.
            model.appendToOfflineSaveTailForTesting { try? await Task.sleep(nanoseconds: 1_600_000_000) }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 50_000_000)
                model.editState.exposureEV = 0.9 // schedules the debounced save
            }
        }
        await doc.load(photo: other)
        await doc.waitForOfflineSavesForTesting()
        XCTAssertGreaterThanOrEqual(passes, 2)
        let exposure = try await spooledExposure(photo)
        XCTAssertEqual(exposure, 0.9)
    }
}

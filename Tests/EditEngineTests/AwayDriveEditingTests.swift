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
        func beginAccess(toFolder folder: URL) async -> PendingEditFolderGrant { PendingEditFolderGrant(isGranted: true, end: {}) }
    }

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
        env = SmartPreviewEnvironment(
            database: db, store: SmartPreviewStore(directory: dir.appendingPathComponent("store")), spool: spool,
            flusher: PendingEditFlusher(store: spool, probe: probe, access: FlusherAccess()), probe: probe,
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

    /// An original load never looks at the spool, so a row an earlier session left can be there. An away save must not replace it.
    func testAnAwaySaveNeverReplacesARowAnotherSessionQueued() async throws {
        let photo = try await makePhoto()
        try writeSidecar(photo, exposure: 0.2)
        var theirs = EditState()
        theirs.exposureEV = 3
        try await env.spool.enqueue(
            editKey: photo.editKey, photoId: photo.id, payload: try PendingEditStore.payload(state: theirs, historyObject: nil),
            baseSidecarFingerprint: "their-base")
        await doc.load(photo: photo)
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

    /// The wait for the spool chain is itself a suspension point: an edit that arrives during it is saved too.
    func testAnEditDuringTheWaitForTheSpoolChainIsQueuedToo() async throws {
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_2.jpg")
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        // The slow predecessor edits the photo (on the main actor) while the load is parked waiting for the chain.
        nonisolated(unsafe) let model = doc!
        doc.appendToOfflineSaveTailForTesting {
            try? await Task.sleep(nanoseconds: 200_000_000)
            await MainActor.run { model.editState.exposureEV = 0.9 }
        }
        var passes = 0
        doc.loadCommitProbeForTesting = { [doc] in
            passes += 1
            if passes == 1 { doc?.editState.exposureEV = 0.8 }
        }
        await doc.load(photo: other)
        await doc.waitForOfflineSavesForTesting()
        XCTAssertEqual(passes, 2, "the edit during the wait forced a second pass; a pass that left nothing pending ended the loop")
        let exposure = try await spooledExposure(photo)
        XCTAssertEqual(exposure, 0.9)
    }

    /// A save that starts BY ITSELF during the wait (the debounced work item fires after it cleared `sidecarSaveWorkItem`) appends a
    /// new link past the task being awaited: the load must notice the chain moved and wait for that link too.
    func testADebouncedSaveFiringInsideTheWaitIsQueuedToo() async throws {
        let photo = try await makePhoto()
        let other = try await makePhoto(name: "IMG_2.jpg")
        try writeSidecar(photo, exposure: 0.2)
        await doc.load(photo: photo)
        access.away = true
        nonisolated(unsafe) let model = doc!
        // The predecessor only starts once the load reached its final loop (the probe opens the gate), so the debounce cannot fire early.
        let gate = GateFlag()
        doc.appendToOfflineSaveTailForTesting {
            while !gate.isOpen { try? await Task.sleep(nanoseconds: 5_000_000) }
            await MainActor.run {
                model.editState.exposureEV = 0.9 // schedules the debounced save
                // A slow link behind the awaited task: the debounced save lands AFTER it, so it is certainly still waiting for its
                // turn when the awaited task finishes and the load resumes.
                model.appendToOfflineSaveTailForTesting { try? await Task.sleep(nanoseconds: 600_000_000) }
            }
            try? await Task.sleep(nanoseconds: 1_300_000_000) // longer than the debounce: it fires inside the wait
        }
        var passes = 0
        doc.loadCommitProbeForTesting = { [doc] in
            passes += 1
            if passes == 1 {
                doc?.editState.exposureEV = 0.8
                gate.isOpen = true
            }
        }
        await doc.load(photo: other)
        await doc.waitForOfflineSavesForTesting()
        let exposure = try await spooledExposure(photo)
        XCTAssertEqual(exposure, 0.9)
    }
}

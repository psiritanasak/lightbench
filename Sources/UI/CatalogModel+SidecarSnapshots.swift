import Foundation

/// Smart Previews: the baseline of offline editing. While a photo's original is reachable, a local copy of its edit file (and of each
/// virtual copy's edit file) is kept, so a preview can open with the saved edits after the drive is unplugged and the offline edits
/// have a known base (`SidecarSnapshotStore`, `preview_sidecar_snapshot`).
///
/// Capture points. READS (only while the original answers the bounded probe; the edit file is never read from an offline volume, and a
/// "no edit file" answer only counts if the photo itself is still there when the read ends):
/// 1. a preview build (`buildSmartPreview`, also when the build is skipped as "already current"),
/// 2. a refresh pass (`refreshSidecarSnapshots`) at launch (after the offline-edit flush, never holding up cache cleanup) and after every
///    mount / unmount settle: it re-reads each previewed photo's edit file and stores it when it differs from the baseline, which also
///    covers edits made by other machines and other tools.
/// WRITES by this app record the EXACT bytes they wrote, with no re-read (`noteSidecarWritten`): Editor saves, Paste / Undo Paste, the
/// offline-edit flush (Switch, Keep Offline, the launch / mount / manual passes). Every read and write takes a stamp from one counter
/// (`SidecarSnapshotStore.stamp`) and an older stamp never replaces a newer one for the same key.
/// Nothing here prompts: the folder permission is the existing bookmark (`SidecarPendingEditAccess`), and a folder without one is
/// skipped (the old baseline, if any, stays; a stale baseline can only produce a conflict at reconnect, never an overwrite).
extension CatalogModel {
    func sidecarSnapshotStore() -> SidecarSnapshotStore? {
        guard let database else { return nil }
        if let store = smartPreviews.sidecarSnapshots { return store }
        let store = SidecarSnapshotStore(directory: SidecarSnapshotStore.defaultDirectory(), database: database)
        smartPreviews.sidecarSnapshots = store
        return store
    }

    private func snapshotAccess() -> any PendingEditFolderAccess {
        if let injected = smartPreviews.snapshotAccess { return injected }
        let access = SidecarPendingEditAccess(isCatalogFolderActive: { [weak self] folder in self?.isFolderCovered(folder) ?? false })
        smartPreviews.snapshotAccess = access
        return access
    }

    /// What one capture found.
    struct SnapshotCaptureResult {
        var changed = 0
        /// The volume answered "not there" (offline or timed out) to this capture's probe.
        var volumeGone = false
    }

    /// Stores the baseline of the master `ownerID` and of each virtual copy of it (or only `onlyEditKey`). Returns the number of edit
    /// sets whose baseline changed. `assumeReachable` is for a caller that has just probed this very original (the build job).
    @discardableResult
    func captureSidecarSnapshots(
        ownerID: Int64, photos: [Photo]? = nil, onlyEditKey: String? = nil, assumeReachable: Bool = false
    ) async -> Int {
        guard let database else { return 0 }
        let all: [Photo]
        if let photos { all = photos } else { all = (try? await database.photos(ownerID: ownerID)) ?? [] }
        let family = all.filter { SmartPreviewRecord.ownerID(of: $0) == ownerID }
        return await captureFamily(ownerID: ownerID, family: family, onlyEditKey: onlyEditKey, assumeReachable: assumeReachable).changed
    }

    /// Reads happen off the main thread inside a non-prompting folder-access window; a failure leaves the old baseline in place.
    func captureFamily(
        ownerID: Int64, family allFamily: [Photo], onlyEditKey: String? = nil, assumeReachable: Bool = false
    ) async -> SnapshotCaptureResult {
        var result = SnapshotCaptureResult()
        guard let store = sidecarSnapshotStore() else { return result }
        let family = onlyEditKey.map { key in allFamily.filter { $0.editKey == key } } ?? allFamily
        guard let master = family.first(where: { $0.masterId == nil }) ?? family.first else { return result }
        if !assumeReachable {
            let availability = await OriginalAvailabilityGuard.resolve(path: master.path, probe: smartPreviews.probe)
            guard availability.isReachable else {
                result.volumeGone = availability == .unreachable(.volumeOffline) || availability == .unreachable(.timedOut)
                return result
            }
        }
        let folder = URL(fileURLWithPath: master.path).deletingLastPathComponent()
        let grant = await snapshotAccess().beginAccess(toFolder: folder)
        guard grant.isGranted else { return result }
        let photoURL = URL(fileURLWithPath: master.path)
        let targets = family.map { (editKey: $0.editKey, photoId: $0.id, versionKey: $0.versionKey) }
        let reads = await Task.detached(priority: .utility) { () -> [(String, Int64?, Int, SidecarSnapshotStore.DiskRead)] in
            let done = targets.map { target -> (String, Int64?, Int, SidecarSnapshotStore.DiskRead) in
                let stamp = store.stamp() // BEFORE the read: a newer save or capture outranks this one
                return (target.editKey, target.photoId, stamp, SidecarSnapshotStore.readDisk(photoURL: photoURL, versionKey: target.versionKey))
            }
            grant.end()
            return done
        }.value
        if let hook = smartPreviews.snapshotApplyHook { await hook() }
        for (editKey, photoId, stamp, read) in reads {
            if let decision = try? await store.apply(read, editKey: editKey, photoId: photoId, ownerId: ownerID, stamp: stamp), decision != .unchanged {
                result.changed += 1
            }
        }
        return result
    }

    /// This app just WROTE an edit file (`bytes` are exactly what it holds): when the photo has a Smart Preview or a baseline, record
    /// them as its baseline. `photo` is the catalog row when the caller has it (else it is looked up once by edit key). The stamp is
    /// taken here, synchronously, at the moment of the write.
    func noteSidecarWritten(url: URL, versionKey: String?, photo: Photo? = nil, bytes: Data) {
        guard let store = sidecarSnapshotStore() else { return }
        let stamp = store.stamp()
        let editKey = Photo.editKey(path: url.path, versionKey: versionKey)
        Task { [weak self] in await self?.recordWrittenSidecar(editKey: editKey, photo: photo, bytes: bytes, stamp: stamp) }
    }

    func recordWrittenSidecar(editKey: String, photo knownPhoto: Photo? = nil, bytes: Data, stamp: Int) async {
        guard let database, let store = sidecarSnapshotStore() else { return }
        let found: Photo?
        if let knownPhoto, knownPhoto.editKey == editKey { found = knownPhoto } else { found = (try? await database.photo(editKey: editKey)) ?? nil }
        guard let photo = found, let owner = SmartPreviewRecord.ownerID(of: photo) else { return }
        let hasPreview = ((try? await database.smartPreview(forOwnerID: owner)) ?? nil) != nil
        let hasBaseline = ((try? await database.sidecarSnapshot(forKey: editKey)) ?? nil) != nil
        guard hasPreview || hasBaseline else { return }
        _ = try? await store.record(bytes: bytes, editKey: editKey, photoId: photo.id, ownerId: owner, stamp: stamp)
    }

    /// The flusher's hook (`PendingEditFlusher(didWrite:)`): the stamp is taken on the flusher's thread, when the bytes are known.
    nonisolated func flushedSidecarRecorder(store: SidecarSnapshotStore) -> @Sendable (String, Data) -> Void {
        { [weak self] editKey, bytes in
            let stamp = store.stamp()
            Task { @MainActor in await self?.recordWrittenSidecar(editKey: editKey, bytes: bytes, stamp: stamp) }
        }
    }

    /// One pass over every previewed photo (single-flight; a request while one runs asks for exactly one more). Callers that must not
    /// wait for it (launch, mounts) start it with `Task { await refreshSidecarSnapshots() }`.
    func refreshSidecarSnapshots() async {
        let center = smartPreviews
        guard database != nil else { return }
        if let running = center.snapshotRefreshTask {
            center.snapshotRefreshRerun = true
            await running.value
            return
        }
        let task = Task { [weak self] in
            repeat {
                center.snapshotRefreshRerun = false
                await self?.runSidecarSnapshotPass()
            } while center.snapshotRefreshRerun
            center.snapshotRefreshTask = nil
        }
        center.snapshotRefreshTask = task
        await task.value
    }

    private func runSidecarSnapshotPass() async {
        guard let database, let store = sidecarSnapshotStore(),
              let records = try? await database.allSmartPreviews(), let photos = try? await database.allPhotos() else { return }
        // Group once, off the main actor (never previews x photos).
        let groups = await Task.detached(priority: .utility) {
            Dictionary(grouping: photos, by: { SmartPreviewRecord.ownerID(of: $0) ?? -1 })
        }.value
        var goneVolumes = Set<String>()
        for record in records {
            guard let family = groups[record.photoId],
                  let master = family.first(where: { $0.masterId == nil }) ?? family.first else { continue }
            let volume = FileSystemOriginalAvailabilityProbe.volumeKey(forPath: master.path)
            // A volume that answered "not there" is not asked again for the rest of this pass.
            if volume != "/", goneVolumes.contains(volume) { continue }
            let outcome = await captureFamily(ownerID: record.photoId, family: family)
            if outcome.volumeGone, volume != "/" { goneVolumes.insert(volume) }
        }
        _ = try? await store.cleanUp()
    }

    /// Removes baselines nothing needs (no preview and no waiting offline edit, or a photo that is gone / moved) and their files.
    func cleanUpSidecarSnapshots() async {
        _ = try? await sidecarSnapshotStore()?.cleanUp()
    }
}

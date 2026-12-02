import Foundation

/// Smart Previews: the baseline of offline editing. While a photo's original is reachable, a local copy of its edit file (and of each
/// virtual copy's edit file) is kept, so a preview can open with the saved edits after the drive is unplugged and the offline edits
/// have a known base (`SidecarSnapshotStore`, `preview_sidecar_snapshot`).
///
/// Capture points (all only while the original answers the bounded probe; the edit file is never read from an offline volume):
/// 1. a preview build (`buildSmartPreview`, also when the build is skipped as "already current"),
/// 2. every successful original-path edit save of a photo that has a preview or a baseline (`noteSidecarSaved`, debounced),
/// 3. a refresh pass at launch, after the offline-edit flush, and when a volume mounts or a run of builds ends
///    (`refreshSidecarSnapshots`): it re-reads each previewed photo's edit file and stores it when it differs from the baseline, which
///    also covers edits made elsewhere (Paste Settings, another machine, a flush that just landed).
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

    /// Stores the baseline of the master `ownerID` and of each virtual copy of it (or only `onlyEditKey`). Returns the number of edit
    /// sets whose baseline changed. `assumeReachable` is for a caller that has just probed this very original (the build job).
    /// Reads happen off the main thread inside a non-prompting folder-access window; a failure leaves the old baseline in place.
    @discardableResult
    func captureSidecarSnapshots(
        ownerID: Int64, photos: [Photo]? = nil, onlyEditKey: String? = nil, assumeReachable: Bool = false
    ) async -> Int {
        guard let database, let store = sidecarSnapshotStore() else { return 0 }
        let all: [Photo]
        if let photos { all = photos } else { all = (try? await database.allPhotos()) ?? [] }
        var family = all.filter { SmartPreviewRecord.ownerID(of: $0) == ownerID }
        if let onlyEditKey { family = family.filter { $0.editKey == onlyEditKey } }
        guard let master = family.first(where: { $0.masterId == nil }) ?? family.first else { return 0 }
        if !assumeReachable {
            let availability = await OriginalAvailabilityGuard.resolve(path: master.path, probe: smartPreviews.probe)
            guard availability.isReachable else { return 0 }
        }
        let folder = URL(fileURLWithPath: master.path).deletingLastPathComponent()
        let grant = await snapshotAccess().beginAccess(toFolder: folder)
        guard grant.isGranted else { return 0 }
        let photoURL = URL(fileURLWithPath: master.path)
        let targets = family.map { (editKey: $0.editKey, photoId: $0.id, versionKey: $0.versionKey) }
        let reads = await Task.detached(priority: .utility) { () -> [(String, Int64?, SidecarSnapshotStore.DiskRead)] in
            let result = targets.map { ($0.editKey, $0.photoId, SidecarSnapshotStore.readDisk(photoURL: photoURL, versionKey: $0.versionKey)) }
            grant.end()
            return result
        }.value
        var changed = 0
        for (editKey, photoId, read) in reads {
            if let decision = try? await store.apply(read, editKey: editKey, photoId: photoId, ownerId: ownerID), decision != .unchanged {
                changed += 1
            }
        }
        return changed
    }

    /// An original-path edit save succeeded (`ImageDocumentModel.onSidecarSaved` / `onVersionSidecarSaved`): when the photo has a Smart
    /// Preview or a baseline, refresh that edit set's baseline soon. Debounced per edit key (a slider drag saves about once a second).
    func noteSidecarSaved(url: URL, versionKey: String?) {
        guard database != nil else { return }
        let center = smartPreviews
        let editKey = Photo.editKey(path: url.path, versionKey: versionKey)
        center.snapshotSaveDebounce[editKey]?.cancel()
        center.snapshotSaveDebounce[editKey] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.smartPreviews.snapshotSaveDelay ?? 1.0) * 1_000_000_000))
            guard !Task.isCancelled, let self, let database = self.database else { return }
            self.smartPreviews.snapshotSaveDebounce[editKey] = nil
            guard let photo = (try? await database.photo(editKey: editKey)) ?? nil, let owner = SmartPreviewRecord.ownerID(of: photo) else { return }
            let hasPreview = ((try? await database.smartPreview(forOwnerID: owner)) ?? nil) != nil
            let hasBaseline = ((try? await database.sidecarSnapshot(forKey: editKey)) ?? nil) != nil
            guard hasPreview || hasBaseline else { return }
            // The edit was just written by this app, so the folder is reachable; the probe still runs (bounded) before any read.
            await self.captureSidecarSnapshots(ownerID: owner, onlyEditKey: editKey)
        }
    }

    /// One pass over every previewed photo (single-flight; a request while one runs asks for exactly one more).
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
        for record in records {
            await captureSidecarSnapshots(ownerID: record.photoId, photos: photos)
        }
        _ = try? await store.cleanUp()
    }

    /// Removes baselines nothing needs (no preview and no waiting offline edit) and their files.
    func cleanUpSidecarSnapshots() async {
        _ = try? await sidecarSnapshotStore()?.cleanUp()
    }
}

import AppKit
import Foundation

/// Smart Previews, batch 5: the one owner of the offline-edit flusher, the background build queue, the availability snapshot the UI reads
/// and the cache housekeeping. Nothing here writes next to an original, and nothing here ever shows a panel: the folder-permission prompt
/// stays with the interactive paths (`SidecarFolderAccess.resolveOrRequest`).
///
/// SEAMS for the Editor integration (batch 3):
/// - `smartPreviewProbe`: the one bounded availability probe (inject a fake in tests).
/// - `offlineEditsStore()` / `offlineEditsFlusher()`: the ONE `PendingEditStore` / `PendingEditFlusher` of the app (nil until the catalog is
///   open). The Editor enqueues edits made on a preview through the store and resolves conflicts through the flusher
///   (`resolve(.keepOffline / .keepDisk)`); it must NOT create its own flusher (the spool's mutex is per directory, but the flusher's gate
///   is per instance, so two flushers would still be two writers).
/// - `noteOfflineEditsChanged()`: call after every `enqueue` / resolution so badges and the pending count follow.
/// - `checkOfflineEditsNow()`: the manual "Check for Offline Edits" pass (reports everything, never prompts).
/// - `smartPreviewSnapshot` (published): `offlinePhotoIDs`, `previewOwnerIDs`, `pending` by edit key.
@MainActor
final class SmartPreviewsCenter {
    var queue: SmartPreviewQueue?
    var store = SmartPreviewStore.shared
    var probe: any OriginalAvailabilityProbe = FileSystemOriginalAvailabilityProbe()
    var offlineStore: PendingEditStore?
    var flusher: PendingEditFlusher?
    var passTask: Task<Void, Never>?
    var rerunRequested = false
    var manualRerunRequested = false
    /// Problems already announced this session (`OfflineEditsFeedback`).
    var announced: Set<String> = []
    var snapshotGeneration = 0
    /// Reads size and modification time of an original (blocking; run off-main). Injected by tests to prove it is not called for an offline one.
    var statOriginal: @Sendable (String) -> (size: Int64, mtime: Double)? = { path in
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return (size, modified.timeIntervalSince1970)
    }
    /// Test hook: replaces the fresh availability computation the cap uses (nil result = no fresh snapshot).
    var freshSnapshotProvider: (() async -> SmartPreviewSnapshot?)?
    var snapshotTask: Task<Void, Never>?
    var volumeObservers: [NSObjectProtocol] = []
    var volumeDebounce: Task<Void, Never>?
    var started = false
    /// Seconds to wait after a mount / unmount notification before probing (volumes settle; a by-eye number).
    var volumeSettleDelay: TimeInterval = 1.5
    var isCheckingOfflineEdits: Bool { passTask != nil }
}

extension CatalogModel {
    static let smartPreviewFeedbackTitle = SmartPreviewFeedback.title

    // MARK: - Launch

    /// Called once at launch after the catalog opened (never under XCTest). Starts the observers, the first offline-edits pass, the
    /// orphan cleanup (skipped on a launch that swapped in a restored catalog) and the first snapshot.
    func startSmartPreviews(restoreReport: CatalogRestoreReport?) {
        let center = smartPreviews
        guard !center.started, database != nil else { return }
        center.started = true
        installSmartPreviewQueueIfNeeded()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            let observer = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.volumesChanged() }
            }
            center.volumeObservers.append(observer)
        }
        let clean = SpoolCleanupPolicy.shouldCleanOrphans(
            restoreReport: restoreReport, isRunningUnderXCTest: CatalogDatabase.isRunningUnderXCTest)
        Task { [weak self] in
            guard let self else { return }
            await self.refreshSmartPreviewSnapshot()
            await self.runOfflineEditsPass(manual: false)
            if clean { await self.cleanOfflineEditsOrphans() }
            await self.enforceSmartPreviewCap()
        }
    }

    func stopSmartPreviews() {
        let center = smartPreviews
        for observer in center.volumeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        center.volumeObservers = []
        center.volumeDebounce?.cancel()
        center.started = false
    }

    /// A drive was mounted or unmounted: re-probe, and try the waiting offline edits again (a pass never prompts).
    func volumesChanged() {
        let center = smartPreviews
        center.volumeDebounce?.cancel()
        center.volumeDebounce = Task { [weak self] in
            let delay = self?.smartPreviews.volumeSettleDelay ?? 1.5
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.refreshSmartPreviewSnapshot()
            await self.runOfflineEditsPass(manual: false)
        }
    }

    // MARK: - Offline edits (the one flusher)

    func offlineEditsStore() -> PendingEditStore? {
        guard let database else { return nil }
        if let store = smartPreviews.offlineStore { return store }
        let store = PendingEditStore(directory: PendingEditStore.defaultDirectory(), database: database)
        smartPreviews.offlineStore = store
        return store
    }

    func offlineEditsFlusher() -> PendingEditFlusher? {
        if let flusher = smartPreviews.flusher { return flusher }
        guard let store = offlineEditsStore() else { return nil }
        let access = SidecarPendingEditAccess(isCatalogFolderActive: { [weak self] folder in self?.isFolderCovered(folder) ?? false })
        let flusher = PendingEditFlusher(store: store, probe: smartPreviews.probe, access: access)
        smartPreviews.flusher = flusher
        return flusher
    }

    /// The Library menu's "Check for Offline Edits": the same pass, but it reports everything it finds (a nothing-to-do toast included).
    func checkOfflineEditsNow() {
        Task { await runOfflineEditsPass(manual: true) }
    }

    /// One reconcile pass over every spooled edit set. Single-flight: a request while one runs asks for exactly one more pass after it.
    /// Never prompts. Results go through `post` (conflicts, failures and needs-reconnect are alerts, a saved set is a toast).
    func runOfflineEditsPass(manual: Bool) async {
        let center = smartPreviews
        guard let flusher = offlineEditsFlusher() else { return }
        if center.passTask != nil {
            center.rerunRequested = true
            if manual { center.manualRerunRequested = true }
            return
        }
        let task = Task { [weak self] in
            var manualPass = manual
            repeat {
                center.rerunRequested = false
                center.manualRerunRequested = false
                let outcomes = await flusher.reconcileAll()
                guard let self else { return }
                let report = OfflineEditsFeedback.make(outcomes: outcomes, alreadyAnnounced: center.announced, manual: manualPass)
                center.announced = report.announced
                for item in report.feedback { self.post(item) }
                await self.refreshSmartPreviewSnapshot()
                manualPass = center.manualRerunRequested
            } while center.rerunRequested
            center.passTask = nil
        }
        center.passTask = task
        await task.value
    }

    /// The spool's orphan payloads are MOVED to `PendingEdits/Quarantine/`, never deleted.
    func cleanOfflineEditsOrphans() async {
        guard let store = offlineEditsStore() else { return }
        let quarantine = store.directory.appendingPathComponent("Quarantine", isDirectory: true)
        _ = try? await store.cleanOrphans(quarantineDirectory: quarantine)
    }

    /// For the Editor: an edit was enqueued or resolved.
    func noteOfflineEditsChanged() {
        Task { await refreshSmartPreviewSnapshot() }
    }

    // MARK: - Snapshot

    /// Rebuilds the availability snapshot off the main thread and publishes it as one value. One bounded probe per mounted volume (never
    /// per photo), run concurrently across DISTINCT volumes only; a newer call supersedes an older one that has not published yet.
    @discardableResult
    func refreshSmartPreviewSnapshot() async -> Bool {
        let center = smartPreviews
        center.snapshotGeneration += 1
        let generation = center.snapshotGeneration
        guard let snapshot = await computeSmartPreviewSnapshot(), generation == center.snapshotGeneration else { return false }
        if snapshot != smartPreviewSnapshot { smartPreviewSnapshot = snapshot }
        return true
    }

    /// Computes a fresh snapshot (database reads + the bounded per-volume probes) off the main thread without publishing it. nil when the
    /// catalog is not open or a read failed: the caller then has NO fresh picture and must not act as if it had one.
    func computeSmartPreviewSnapshot() async -> SmartPreviewSnapshot? {
        guard let database else { return nil }
        let center = smartPreviews
        let probe = center.probe
        let store = center.store
        return await Task.detached(priority: .utility) { () -> SmartPreviewSnapshot? in
            guard let photos = try? await database.allPhotos(), let records = try? await database.allSmartPreviews(),
                  let pending = try? await database.allPendingEdits() else { return nil }
            let representatives = OfflineVolumeProbePlan.representatives(paths: photos.map(\.path))
            var answers: [String: OriginalAvailability] = [:]
            await withTaskGroup(of: (String, OriginalAvailability).self) { group in
                for representative in representatives {
                    group.addTask { (representative.volume, await OriginalAvailabilityGuard.resolve(path: representative.path, probe: probe)) }
                }
                for await (volume, answer) in group { answers[volume] = answer }
            }
            let offline = OfflineVolumeProbePlan.offlineVolumes(answers: answers)
            let usable = records.filter { $0.isCurrentFormat && store.isIntact($0) }
            return SmartPreviewSnapshot(
                offlinePhotoIDs: OfflineVolumeProbePlan.offlinePhotoIDs(photos: photos, offlineVolumes: offline),
                previewOwnerIDs: Set(usable.map(\.photoId)),
                pending: Dictionary(pending.map { ($0.editKey, $0.status) }, uniquingKeysWith: { first, _ in first }))
        }.value
    }

    /// Updates the published owner set directly (a build finished / previews were removed) and invalidates any refresh still in flight, so a
    /// stale refresh cannot publish over it.
    private func adjustPreviewOwners(insert: Int64? = nil, remove: Set<Int64> = []) {
        smartPreviews.snapshotGeneration += 1
        if let insert { smartPreviewSnapshot.previewOwnerIDs.insert(insert) }
        if !remove.isEmpty { smartPreviewSnapshot.previewOwnerIDs.subtract(remove) }
    }

    /// File removal in the store folder, off the main actor.
    private func removeStoreFiles(keys: [String]) async {
        let store = smartPreviews.store
        await Task.detached(priority: .utility) { for key in keys { store.remove(key: key) } }.value
    }

    // MARK: - Build queue

    func installSmartPreviewQueueIfNeeded() {
        let center = smartPreviews
        guard center.queue == nil else { return }
        let queue = SmartPreviewQueue { [weak self] job in
            guard let self else { return .failed("The catalog closed.") }
            return await self.buildSmartPreview(job)
        }
        queue.onChange = { [weak self] state in self?.smartPreviewQueueChanged(state) }
        queue.onFinished = { [weak self] state, automatic in self?.smartPreviewRunFinished(state, automatic: automatic) }
        center.queue = queue
    }

    /// Photo ▸ Build Smart Previews, build-on-import and the cell / bar menus all arrive here. A virtual copy builds its master's file once.
    @discardableResult
    func buildSmartPreviews(for photos: [Photo], automatic: Bool) -> Int {
        installSmartPreviewQueueIfNeeded()
        guard database != nil, let queue = smartPreviews.queue else { return 0 }
        let targets = SmartPreviewTarget.targets(of: photos)
        guard !targets.isEmpty else { return 0 }
        let accepted = queue.enqueue(targets, automatic: automatic)
        if accepted == 0, !automatic {
            post(Feedback(kind: .nothingToDo, title: Self.smartPreviewFeedbackTitle, message: "Those photos are already in the build queue."))
        }
        return accepted
    }

    func pauseSmartPreviews() { smartPreviews.queue?.pause() }
    func resumeSmartPreviews() { smartPreviews.queue?.resume() }
    func cancelSmartPreviews() { smartPreviews.queue?.cancel() }
    var smartPreviewsPaused: Bool { smartPreviews.queue?.state.isPaused ?? false }

    private func smartPreviewQueueChanged(_ state: SmartPreviewQueueState) {
        if smartPreviewQueueBusy != state.isBusy { smartPreviewQueueBusy = state.isBusy }
        if state.isBusy {
            activity.set(.smartPreviews, .buildingSmartPreviews(
                done: state.completed, total: state.total, paused: state.isPaused, stopping: state.wasCancelled))
        } else {
            activity.set(.smartPreviews, nil)
        }
    }

    private func smartPreviewRunFinished(_ state: SmartPreviewQueueState, automatic: Bool) {
        if let feedback = SmartPreviewFeedback.summary(state, automatic: automatic) { post(feedback) }
        Task {
            await refreshSmartPreviewSnapshot()
            await enforceSmartPreviewCap()
        }
    }

    /// One build job. Probes the original (bounded), reads its size and mtime off-main, decides with the pure plan, builds off-main at
    /// utility priority (a RAW decode goes through `RenderGate` inside the builder), saves the row, then removes a replaced file.
    private func buildSmartPreview(_ job: SmartPreviewTarget) async -> SmartPreviewQueueState.Outcome {
        guard let database else { return .failed("The catalog is not open.") }
        let center = smartPreviews
        let probe = center.probe
        let store = center.store
        let longEdge = preferences.smartPreviewLongEdge
        let availability = await OriginalAvailabilityGuard.resolve(path: job.path, probe: probe)
        // An unreachable original is never touched again: no stat on a dead mount.
        guard availability.isReachable else { return .originalUnavailable }
        let stat = center.statOriginal
        let original = await Task.detached(priority: .utility) { stat(job.path) }.value
        let existing = try? await database.smartPreview(forOwnerID: job.ownerID)
        let intact = existing.map { store.isIntact($0) } ?? false
        switch SmartPreviewBuildPlan.decide(existing: existing, previewFileIntact: intact, original: original, availability: availability) {
        case .alreadyCurrent: return .alreadyCurrent
        case .originalUnavailable: return .originalUnavailable
        case .unreadable: return .failed("Couldn\u{2019}t read \u{201C}\(job.filename)\u{201D}, so no Smart Preview was made.")
        case .build:
            do {
                let result = try await Task.detached(priority: .utility) {
                    try await SmartPreviewBuilder.build(ownerID: job.ownerID, path: job.path, longEdgeOverride: longEdge, store: store)
                }.value
                try await database.saveSmartPreview(result.record)
                if let existing, existing.cacheKey != result.record.cacheKey { await removeStoreFiles(keys: [existing.cacheKey]) }
                adjustPreviewOwners(insert: job.ownerID)
                return .built
            } catch {
                return .failed("\u{201C}\(job.filename)\u{201D}: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Discard, cap, delete all

    /// Photo ▸ Discard Smart Previews: removes the previews of these photos (rows, then files). Nothing is touched beside an original.
    func discardSmartPreviews(for photos: [Photo]) async {
        guard let database else { return }
        let owners = SmartPreviewTarget.targets(of: photos).map(\.ownerID)
        let records = (try? await database.allSmartPreviews()) ?? []
        let doomed = records.filter { owners.contains($0.photoId) }
        guard !doomed.isEmpty else {
            post(Feedback(kind: .nothingToDo, title: Self.smartPreviewFeedbackTitle, message: "None of those photos has a Smart Preview."))
            return
        }
        do {
            try await database.deleteSmartPreviews(forOwnerIDs: doomed.map(\.photoId))
        } catch {
            post(.error(Self.smartPreviewFeedbackTitle, "Couldn\u{2019}t discard the Smart Previews: \(error.localizedDescription)"))
            return
        }
        await removeStoreFiles(keys: doomed.map(\.cacheKey))
        await refreshSmartPreviewSnapshot()
        post(Feedback(kind: .done, title: Self.smartPreviewFeedbackTitle,
                      message: "Discarded \(doomed.count) Smart Preview\(doomed.count == 1 ? "" : "s")."))
    }

    /// Removes the oldest previews until the cache fits the Preferences cap. The previews of offline photos are kept (they are the only
    /// picture of those photos). Returns how many were removed.
    @discardableResult
    func enforceSmartPreviewCap(capBytesOverride: Int64? = nil) async -> Int {
        guard let database, let records = try? await database.allSmartPreviews() else { return 0 }
        let cap = capBytesOverride ?? SmartPreviewSettings.capBytes(megabytes: preferences.smartPreviewCapMegabytes)
        // Cheap exit first: nothing to evict, nothing to probe.
        guard !SmartPreviewEviction.plan(records: records, capBytes: cap).isEmpty else { return 0 }
        // Eviction is irreversible and must never rest on the published snapshot (empty at launch, stale just after an unmount). It uses
        // a FRESH offline set (the same bounded per-volume probe); with no fresh picture nothing is evicted this time.
        let center = smartPreviews
        let fresh: SmartPreviewSnapshot?
        if let provider = center.freshSnapshotProvider { fresh = await provider() } else { fresh = await computeSmartPreviewSnapshot() }
        guard let fresh, let allPhotos = try? await database.allPhotos() else { return 0 }
        let owners = SmartPreviewEviction.plan(records: records, capBytes: cap, protected: fresh.protectedOwners(photos: allPhotos))
        guard !owners.isEmpty else { return 0 }
        guard (try? await database.deleteSmartPreviews(forOwnerIDs: owners)) != nil else { return 0 }
        let doomed = Set(owners)
        await removeStoreFiles(keys: records.filter { doomed.contains($0.photoId) }.map(\.cacheKey))
        adjustPreviewOwners(remove: doomed)
        return owners.count
    }

    /// Preferences ▸ Delete All Smart Previews. Refused while the queue runs. Rows first, then the whole store folder.
    func deleteAllSmartPreviews() async -> Feedback {
        guard let database else { return .error(Self.smartPreviewFeedbackTitle, "The photo catalog isn\u{2019}t ready yet.") }
        guard !smartPreviewQueueBusy else {
            return .error(Self.smartPreviewFeedbackTitle, "Smart Previews are being built. Stop or finish that first.")
        }
        do { try await database.deleteAllSmartPreviews() } catch {
            return .error(Self.smartPreviewFeedbackTitle, "Couldn\u{2019}t delete the Smart Previews: \(error.localizedDescription)")
        }
        let store = smartPreviews.store
        await Task.detached(priority: .utility) { store.deleteAll() }.value
        await refreshSmartPreviewSnapshot()
        return Feedback(kind: .done, title: Self.smartPreviewFeedbackTitle, message: "Deleted every Smart Preview.")
    }

    /// Bytes used by the preview files (a directory walk: call off-main).
    func smartPreviewBytesUsed() async -> Int64 {
        let store = smartPreviews.store
        return await Task.detached(priority: .utility) { store.bytesUsed() }.value
    }

    // MARK: - Build on import

    /// After an import / drop / copy / watched-folder registration: builds previews for the photos that are new (ids not in `before`) when
    /// the preference is on. Silent on success (`automatic`); a failure still alerts.
    func smartPreviewsAfterImport(newerThan before: Set<Int64>) async {
        guard preferences.smartPreviewsBuildOnImport, let database, let all = try? await database.allPhotos() else { return }
        let fresh = all.filter { photo in photo.id.map { !before.contains($0) } ?? false }
        guard SmartPreviewAutoBuild.shouldBuild(preferenceOn: true, addedPhotoCount: fresh.count) else { return }
        buildSmartPreviews(for: fresh, automatic: true)
    }
}

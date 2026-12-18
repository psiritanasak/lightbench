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
    /// The edit keys the Editor owns right now, asked at the start of each pass (never flushed by it): the one it has open on a Smart Preview,
    /// and the ones an open original session queued while its drive was away.
    /// Installed by `SmartPreviewWiringModifier`.
    var openSessionEditKeys: @MainActor () -> Set<String> = { [] }
    /// Runs after a volume was mounted or unmounted (once folders are re-activated, before the offline-edits pass): the Editor retries the
    /// direct save of edits it queued for an original whose drive was away.
    var afterVolumeChange: (@MainActor () -> Void)?
    var passTask: Task<Void, Never>?
    var noteDebounce: Task<Void, Never>?
    var rerunRequested = false
    var manualRerunRequested = false
    /// Problems already announced this session (`OfflineEditsFeedback`).
    var announced: Set<String> = []
    var snapshotGeneration = 0
    /// Test hook: runs after a snapshot refresh has read the disk and before it applies the result (a save landing in between must win).
    var snapshotApplyHook: (@MainActor () async -> Void)?
    /// Reads size and modification time of an original (blocking; run off-main). Injected by tests to prove it is not called for an offline one.
    var statOriginal: @Sendable (String) -> (size: Int64, mtime: Double)? = { path in
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return (size, modified.timeIntervalSince1970)
    }
    /// Test hook: replaces the fresh availability computation the cap uses (nil result = no fresh snapshot).
    var freshSnapshotProvider: (() async -> SmartPreviewSnapshot?)?
    /// Direct owner-set edits since launch, so a refresh that was already running when one happened can re-apply it (`seq` increases).
    var adjustSeq = 0
    var adjustLog: [(seq: Int, insert: Int64?, remove: Set<Int64>)] = []
    /// `adjustSeq` at the start of every refresh still running.
    var refreshStarts: [Int] = []
    /// > 0 while the preview folder is being changed (discard, eviction, garbage collection, Delete All): builds are held off.
    var maintenanceDepth = 0
    /// Builds asked for during maintenance; queued when it ends.
    var deferredBuilds: [(photos: [Photo], automatic: Bool)] = []
    /// Test hook: runs right after maintenance starts (a suspension point inside the window).
    var maintenanceHook: (() async -> Void)?
    /// A garbage collection was asked for while a build ran (it refuses then): it runs when the queue next finishes.
    var garbageCollectionSkippedWhileBusy = false
    var snapshotTask: Task<Void, Never>?
    var volumeObservers: [NSObjectProtocol] = []
    var volumeDebounce: Task<Void, Never>?
    var started = false
    /// The launch catch-up ran (once per launch).
    var catchUpDone = false
    /// Photos one launch may hand to the queue (tests lower it to prove the rotation).
    var catchUpLimit = SmartPreviewCatchUp.maxPhotosPerLaunch
    /// How long a coalesced wanted-set write waits (tests shorten it so they poll instead of sleeping past a fixed timer).
    var wantedPersistDelayNanoseconds: UInt64 = 1_000_000_000
    /// Owner ids the launch catch-up handed to the queue and that have not started yet: only THEIR unreachable originals are not reported
    /// (they stay wanted). A job takes its id out when it starts; a manual build of the id, a run's end and Stop clear them.
    var catchUpOwnerIDs = Set<Int64>()
    /// A deferred persist of the wanted set is waiting (per-job outcomes coalesce their writes).
    var wantedPersistTask: Task<Void, Never>?
    /// In-memory copy of the persisted wanted set (nil = not loaded yet); every change is written straight through.
    var wantedSet: SmartPreviewWantedSet?
    /// Seconds to wait after a mount / unmount notification before probing (volumes settle; a by-eye number).
    var volumeSettleDelay: TimeInterval = 1.5
    var isCheckingOfflineEdits: Bool { passTask != nil }
    /// The baselines of offline editing (`SidecarSnapshotStore`); built lazily, injectable by tests (`CatalogModel+SidecarSnapshots`).
    var sidecarSnapshots: SidecarSnapshotStore?
    /// Folder access for reading an edit file (never prompts). nil = the real `SidecarPendingEditAccess`; tests inject their own.
    var snapshotAccess: (any PendingEditFolderAccess)?
    var snapshotRefreshTask: Task<Void, Never>?
    var snapshotRefreshRerun = false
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
            // Detached: a slow or offline volume must never hold up cap, GC and orphan cleanup.
            Task { await self.refreshSidecarSnapshots() }
            if clean { await self.cleanOfflineEditsOrphans() }
            await self.enforceSmartPreviewCap()
            await self.collectSmartPreviewGarbage()
            // After the cap and the cleanup (a catch-up before the cap would be evicted again); startSmartPreviews itself runs after the first refresh.
            await self.runSmartPreviewCatchUp()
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
            await self.reactivateInactiveFolders() // before anything reads the drive: launch no longer mounts or activates it
            center.afterVolumeChange?()
            await self.refreshSmartPreviewSnapshot()
            await self.runOfflineEditsPass(manual: false)
            await self.refreshSidecarSnapshots()
            await self.refreshMissingFolders() // a drive came or went: its folders are marked missing or offline again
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
        let recorder = sidecarSnapshotStore().map { flushedSidecarRecorder(store: $0) }
        let flusher = PendingEditFlusher(store: store, probe: smartPreviews.probe, access: access, didWrite: recorder)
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
                let outcomes = await flusher.reconcileAll(skippingProvider: {
                    await MainActor.run { center.openSessionEditKeys() }
                })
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
    /// Debounced: every spooled edit would otherwise probe every mounted volume again.
    func noteOfflineEditsChanged() {
        let center = smartPreviews
        center.noteDebounce?.cancel()
        center.noteDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshSmartPreviewSnapshot()
        }
    }

    // MARK: - Snapshot

    /// Rebuilds the availability snapshot off the main thread and publishes it as one value. One bounded probe per mounted volume (never
    /// per photo), run concurrently across DISTINCT volumes only; a newer call supersedes an older one that has not published yet.
    @discardableResult
    func refreshSmartPreviewSnapshot() async -> Bool {
        let center = smartPreviews
        center.snapshotGeneration += 1
        let generation = center.snapshotGeneration
        let startSeq = center.adjustSeq
        center.refreshStarts.append(startSeq)
        var computed = await computeSmartPreviewSnapshot()
        // Owner edits made while this refresh ran are re-applied on top of it (never discarded), so the offline set stays fresh AND the
        // new preview stays visible.
        if computed != nil {
            for entry in center.adjustLog where entry.seq > startSeq {
                if let insert = entry.insert { computed?.previewOwnerIDs.insert(insert) }
                computed?.previewOwnerIDs.subtract(entry.remove)
            }
        }
        if let index = center.refreshStarts.firstIndex(of: startSeq) { center.refreshStarts.remove(at: index) }
        if let oldest = center.refreshStarts.min() { center.adjustLog.removeAll { $0.seq <= oldest } } else { center.adjustLog.removeAll() }
        guard let snapshot = computed, generation == center.snapshotGeneration else { return false }
        if snapshot != smartPreviewSnapshot { smartPreviewSnapshot = snapshot }
        return true
    }

    /// Computes a fresh snapshot (database reads + the bounded per-volume probes) off the main thread without publishing it. nil when the
    /// catalog is not open or a read failed: the caller then has NO fresh picture and must not act as if it had one.
    func computeSmartPreviewSnapshot() async -> SmartPreviewSnapshot? {
        guard let database else { return nil }
        let center = smartPreviews
        if let provider = center.freshSnapshotProvider { return await provider() }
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

    /// Updates the published owner set directly (a build finished / previews were removed). Logged, so a refresh already in flight
    /// re-applies it instead of publishing over it.
    func adjustPreviewOwners(insert: Int64? = nil, remove: Set<Int64> = []) {
        let center = smartPreviews
        center.adjustSeq += 1
        if !center.refreshStarts.isEmpty { center.adjustLog.append((center.adjustSeq, insert, remove)) }
        if let insert { smartPreviewSnapshot.previewOwnerIDs.insert(insert) }
        if !remove.isEmpty { smartPreviewSnapshot.previewOwnerIDs.subtract(remove) }
    }

    /// File removal in the store folder, off the main actor. Any key a CURRENT row still refers to is skipped (checked right before the
    /// removal), so a preview rebuilt under the same deterministic key is never deleted from under its row.
    func removeStoreFiles(keys: [String]) async {
        guard !keys.isEmpty else { return }
        let store = smartPreviews.store
        let referenced = (try? await database?.referencedSmartPreviewKeys()) ?? nil
        // Unknown references (a failed read): remove nothing.
        guard let referenced else { return }
        let doomed = keys.filter { !referenced.contains($0) }
        await Task.detached(priority: .utility) { for key in doomed { store.remove(key: key) } }.value
    }

    /// Runs `body` with builds held off: the preview folder is being changed. Builds asked for meanwhile are queued afterwards.
    func withSmartPreviewMaintenance<T>(_ body: () async -> T) async -> T {
        let center = smartPreviews
        center.maintenanceDepth += 1
        if let hook = center.maintenanceHook { await hook() }
        let result = await body()
        center.maintenanceDepth -= 1
        if center.maintenanceDepth == 0 {
            let deferred = center.deferredBuilds
            center.deferredBuilds = []
            for item in deferred { buildSmartPreviews(for: item.photos, automatic: item.automatic) }
        }
        return result
    }

    /// Removes every file in the store no row refers to (and stale temp files). Only while no build runs; the caller holds maintenance.
    @discardableResult
    func collectSmartPreviewGarbageLocked() async -> Int {
        guard !smartPreviewQueueBusy else {
            smartPreviews.garbageCollectionSkippedWhileBusy = true
            return 0
        }
        guard let database, let keys = try? await database.referencedSmartPreviewKeys() else { return 0 }
        let store = smartPreviews.store
        let removed = await Task.detached(priority: .utility) { store.garbageCollect(referencedKeys: keys) }.value
        await cleanUpSidecarSnapshots()
        return removed
    }

    @discardableResult
    func collectSmartPreviewGarbage() async -> Int {
        await withSmartPreviewMaintenance { await collectSmartPreviewGarbageLocked() }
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
    func buildSmartPreviews(for photos: [Photo], automatic: Bool, catchUp: Bool = false) -> Int {
        installSmartPreviewQueueIfNeeded()
        guard database != nil, let queue = smartPreviews.queue else { return 0 }
        let targets = SmartPreviewTarget.targets(of: photos)
        guard !targets.isEmpty else { return 0 }
        // An automatic build is remembered as wanted until it is built, found current, fails for good or is discarded (see the launch catch-up).
        if automatic { withWantedSet { $0.add(targets.map(\.ownerID)) } }
        // The user asked for these by hand: whatever happens to them is reported, even where the catch-up had handed them over first.
        if !automatic { smartPreviews.catchUpOwnerIDs.subtract(targets.map(\.ownerID)) }
        if catchUp {
            // Quiet only for ids nobody else already asked for (queued, in flight, held or deferred): those report as their asker intended.
            let center = smartPreviews
            var others = Set(queue.state.pending.map(\.ownerID))
            if let inFlight = queue.state.inFlight { others.insert(inFlight.ownerID) }
            for item in backgroundWork.heldBuilds + center.deferredBuilds { others.formUnion(SmartPreviewTarget.targets(of: item.photos).map(\.ownerID)) }
            center.catchUpOwnerIDs.formUnion(targets.map(\.ownerID).filter { !others.contains($0) })
        }
        if automatic, backgroundWork.holdReason(for: .smartPreviews) != nil {
            // Background Tasks: held (Low Power Mode, heat, Pause all). Remembered, replayed once on release. A MANUAL build is never held.
            backgroundWork.heldBuilds.append((photos, true))
            backgroundWork.refresh()
            return targets.count
        }
        if smartPreviews.maintenanceDepth > 0 {
            // The preview folder is being changed: hold the request, it is queued when that ends. A deferred manual build changes nothing
            // about a held automatic run (the policy pause is lifted only by a REAL enqueue below).
            smartPreviews.deferredBuilds.append((photos, automatic))
            backgroundWork.reevaluate()
            return targets.count
        }
        let accepted = queue.enqueue(targets, automatic: automatic)
        if !automatic, accepted > 0, backgroundWork.policyOwnsSmartPreviewPause {
            // The user asked for these previews and they joined the run (which is now manual): lift the policy's own pause (a pause made by
            // hand is not touched). Nothing accepted = the run stays automatic and stays held.
            backgroundWork.policyOwnsSmartPreviewPause = false
            queue.resume()
        } else if accepted == 0 {
            backgroundWork.reevaluate()
        }
        if accepted == 0, !automatic {
            post(Feedback(kind: .nothingToDo, title: Self.smartPreviewFeedbackTitle, message: "Those photos are already in the build queue."))
        }
        return accepted
    }

    /// Drops the quiet ownership of every id that is not waiting in a held or deferred build: a run's end or a Stop must not forget a
    /// catch-up that is still held (Low Power Mode, a maintenance step) and replays later, or its offline originals would alert.
    func keepCatchUpOwnershipOfWaitingBuilds() {
        let center = smartPreviews
        guard !center.catchUpOwnerIDs.isEmpty else { return }
        var waiting = Set<Int64>()
        for item in backgroundWork.heldBuilds + center.deferredBuilds { waiting.formUnion(SmartPreviewTarget.targets(of: item.photos).map(\.ownerID)) }
        center.catchUpOwnerIDs.formIntersection(waiting)
    }

    /// A pause by hand takes the queue over from the policy: a later release does not resume it.
    func pauseSmartPreviews() {
        backgroundWork.policyOwnsSmartPreviewPause = false
        smartPreviews.queue?.pause()
    }
    func resumeSmartPreviews() { smartPreviews.queue?.resume() }
    func cancelSmartPreviews() {
        keepCatchUpOwnershipOfWaitingBuilds()
        smartPreviews.queue?.cancel()
    }
    var smartPreviewsPaused: Bool { smartPreviews.queue?.state.isPaused ?? false }

    private func smartPreviewQueueChanged(_ state: SmartPreviewQueueState) {
        // The policy "owns" a pause only while the queue IS paused: a resume (by anyone) or a cancel ends it.
        if !state.isPaused { backgroundWork.policyOwnsSmartPreviewPause = false }
        defer { backgroundWork.refresh() }
        if smartPreviewQueueBusy != state.isBusy { smartPreviewQueueBusy = state.isBusy }
        if state.isBusy {
            activity.set(.smartPreviews, .buildingSmartPreviews(
                done: state.completed, total: state.total, paused: state.isPaused, stopping: state.wasCancelled))
        } else {
            activity.set(.smartPreviews, nil)
        }
    }

    private func smartPreviewRunFinished(_ state: SmartPreviewQueueState, automatic: Bool) {
        keepCatchUpOwnershipOfWaitingBuilds() // the queue is empty, but a HELD or DEFERRED catch-up has not reached it yet
        flushWantedSet()
        if let feedback = SmartPreviewFeedback.summary(state, automatic: automatic) { post(feedback) }
        Task { await smartPreviewHousekeepingAfterRun() }
    }

    /// After a build run: the snapshot, the cap, and the garbage collection a busy queue made `collectSmartPreviewGarbageLocked` skip
    /// (launch housekeeping would otherwise never run in a session that starts with a build, e.g. build-on-import).
    func smartPreviewHousekeepingAfterRun() async {
        await refreshSmartPreviewSnapshot()
        await enforceSmartPreviewCap()
        if smartPreviews.garbageCollectionSkippedWhileBusy, !smartPreviewQueueBusy {
            smartPreviews.garbageCollectionSkippedWhileBusy = false
            await collectSmartPreviewGarbage()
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
        let quiet = center.catchUpOwnerIDs.remove(job.ownerID) != nil
        let availability = await OriginalAvailabilityGuard.resolve(path: job.path, probe: probe)
        // An unreachable original is never touched again: no stat on a dead mount.
        guard availability.isReachable else { return quiet ? .originalUnavailableQuiet : .originalUnavailable }
        let stat = center.statOriginal
        let original = await Task.detached(priority: .utility) { stat(job.path) }.value
        let existing = try? await database.smartPreview(forOwnerID: job.ownerID)
        let intact = existing.map { store.isIntact($0) } ?? false
        switch SmartPreviewBuildPlan.decide(existing: existing, previewFileIntact: intact, original: original, availability: availability) {
        case .alreadyCurrent:
            // Skipped as current, but the edit file may have changed since the last capture (an online edit): keep the baseline fresh.
            await captureSidecarSnapshots(ownerID: job.ownerID, assumeReachable: true)
            withWantedSet(persist: .coalesced) { $0.remove([job.ownerID]) }
            return .alreadyCurrent
        case .originalUnavailable: return quiet ? .originalUnavailableQuiet : .originalUnavailable
        case .unreadable:
            // No size or mtime to key a failure on, and an alert at every launch would be worse than dropping it: forgotten.
            withWantedSet(persist: .coalesced) { $0.remove([job.ownerID]) }
            return .failed("Couldn\u{2019}t read \u{201C}\(job.filename)\u{201D}, so no Smart Preview was made.")
        case .build:
            do {
                let result = try await Task.detached(priority: .utility) {
                    try await SmartPreviewBuilder.build(ownerID: job.ownerID, path: job.path, longEdgeOverride: longEdge, store: store)
                }.value
                try await database.saveSmartPreview(result.record)
                if let existing, existing.cacheKey != result.record.cacheKey { await removeStoreFiles(keys: [existing.cacheKey]) }
                adjustPreviewOwners(insert: job.ownerID)
                // The original is reachable right now: store the baseline of its edit file(s) the offline session will start from.
                await captureSidecarSnapshots(ownerID: job.ownerID, assumeReachable: true)
                withWantedSet(persist: .coalesced) { $0.remove([job.ownerID]); $0.dropFailures(owner: job.ownerID) }
                return .built
            } catch {
                // A permanent failure for THIS version of the original: forgotten from the wanted set and remembered, so no launch retries it
                // (or alerts again) until the file's size or modification time changes.
                // Failures are rare and a lost one would alert again at the next launch: written at once (the removal rides along).
                withWantedSet { set in
                    set.remove([job.ownerID])
                    if let original { set.recordFailure(SmartPreviewWantedSet.failureKey(owner: job.ownerID, size: original.size, mtime: original.mtime)) }
                }
                return .failed("\u{201C}\(job.filename)\u{201D}: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Discard, cap, delete all

    /// Photo ▸ Discard Smart Previews: removes the previews of these photos (rows, then files). Nothing is touched beside an original.
    /// Refused while the queue runs (a job in flight would write its row after the discard).
    func discardSmartPreviews(for photos: [Photo]) async {
        guard let database else { return }
        guard !smartPreviewQueueBusy else {
            post(.error(Self.smartPreviewFeedbackTitle, "Smart Previews are being built. Stop or finish that first."))
            return
        }
        let owners = SmartPreviewTarget.targets(of: photos).map(\.ownerID)
        withWantedSet { $0.remove(owners) } // a discard is the user's word: no relaunch builds these again
        let outcome: Feedback = await withSmartPreviewMaintenance {
            let records = (try? await database.allSmartPreviews()) ?? []
            let doomed = records.filter { owners.contains($0.photoId) }
            guard !doomed.isEmpty else {
                return Feedback(kind: .nothingToDo, title: Self.smartPreviewFeedbackTitle, message: "None of those photos has a Smart Preview.")
            }
            do {
                try await database.deleteSmartPreviews(matching: doomed.map { ($0.photoId, $0.cacheKey) })
            } catch {
                return .error(Self.smartPreviewFeedbackTitle, "Couldn\u{2019}t discard the Smart Previews: \(error.localizedDescription)")
            }
            // Logged like the cap's eviction: a refresh that read the rows before the deletion must not bring the owners back.
            adjustPreviewOwners(remove: Set(doomed.map(\.photoId)))
            await removeStoreFiles(keys: doomed.map(\.cacheKey))
            await collectSmartPreviewGarbageLocked()
            return Feedback(kind: .done, title: Self.smartPreviewFeedbackTitle,
                            message: "Discarded \(doomed.count) Smart Preview\(doomed.count == 1 ? "" : "s").")
        }
        await refreshSmartPreviewSnapshot()
        post(outcome)
    }

    /// Removes the oldest previews until the cache fits the Preferences cap. The previews of offline photos are kept (they are the only
    /// picture of those photos). Returns how many were removed.
    ///
    /// Irreversible, so: it rests on a FRESH offline set (the same bounded per-volume probe), never the published snapshot; with no fresh
    /// snapshot it evicts nothing; the rows are re-read AFTER that wait and deleted by (owner, cache key) only, so a preview rebuilt during
    /// the wait is never removed; and builds are held off while it runs.
    @discardableResult
    func enforceSmartPreviewCap(capBytesOverride: Int64? = nil) async -> Int {
        guard let database, !smartPreviewQueueBusy, let first = try? await database.allSmartPreviews() else { return 0 }
        let cap = capBytesOverride ?? SmartPreviewSettings.capBytes(megabytes: preferences.smartPreviewCapMegabytes)
        // Cheap exit first: nothing to evict, nothing to probe.
        guard !SmartPreviewEviction.plan(records: first, capBytes: cap).isEmpty else { return 0 }
        return await withSmartPreviewMaintenance {
            guard !smartPreviewQueueBusy, let fresh = await computeSmartPreviewSnapshot(),
                  let allPhotos = try? await database.allPhotos(), let records = try? await database.allSmartPreviews() else { return 0 }
            let owners = SmartPreviewEviction.plan(records: records, capBytes: cap, protected: fresh.protectedOwners(photos: allPhotos))
            guard !owners.isEmpty else { return 0 }
            let doomed = records.filter { owners.contains($0.photoId) }
            guard (try? await database.deleteSmartPreviews(matching: doomed.map { ($0.photoId, $0.cacheKey) })) != nil else { return 0 }
            await removeStoreFiles(keys: doomed.map(\.cacheKey))
            await collectSmartPreviewGarbageLocked()
            adjustPreviewOwners(remove: Set(owners))
            return owners.count
        }
    }

    /// Preferences ▸ Delete All Smart Previews. Refused while the queue runs; builds asked for during it wait until it ends. Rows first,
    /// then the whole store folder.
    func deleteAllSmartPreviews() async -> Feedback {
        guard let database else { return .error(Self.smartPreviewFeedbackTitle, "The photo catalog isn\u{2019}t ready yet.") }
        guard !smartPreviewQueueBusy else {
            return .error(Self.smartPreviewFeedbackTitle, "Smart Previews are being built. Stop or finish that first.")
        }
        let result: Feedback = await withSmartPreviewMaintenance {
            guard !smartPreviewQueueBusy else {
                return .error(Self.smartPreviewFeedbackTitle, "Smart Previews are being built. Stop or finish that first.")
            }
            let owners = Set(((try? await database.allSmartPreviews()) ?? []).map(\.photoId))
            withWantedSet { $0.removeAll() }
            do { try await database.deleteAllSmartPreviews() } catch {
                return .error(Self.smartPreviewFeedbackTitle, "Couldn\u{2019}t delete the Smart Previews: \(error.localizedDescription)")
            }
            adjustPreviewOwners(remove: owners.union(smartPreviewSnapshot.previewOwnerIDs)) // logged: see Discard
            let store = smartPreviews.store
            await Task.detached(priority: .utility) { store.deleteAll() }.value
            // Baselines go too, except those a waiting offline edit still depends on (the prune rule).
            await cleanUpSidecarSnapshots()
            return Feedback(kind: .done, title: Self.smartPreviewFeedbackTitle, message: "Deleted every Smart Preview.")
        }
        await refreshSmartPreviewSnapshot()
        return result
    }

    /// Bytes used by the preview files (a directory walk: call off-main).
    func smartPreviewBytesUsed() async -> Int64 {
        let store = smartPreviews.store
        return await Task.detached(priority: .utility) { store.bytesUsed() }.value
    }

    // MARK: - Wanted set

    enum WantedPersist { case immediate, coalesced }

    /// Changes the wanted set. `.immediate` writes it through at once (every user or queue-level change). `.coalesced` is for the per-job
    /// outcomes of a long run: the in-memory set is current at once, the write follows within a second or at the run's end (rewriting
    /// thousands of ids after EVERY photo would be quadratic work on the main actor). A quit in between only leaves an id wanted a little
    /// too long: the next launch finds it built or current and drops it. Permanent failures are never coalesced (a lost record would
    /// show the failure alert again).
    func withWantedSet(persist: WantedPersist = .immediate, _ change: (inout SmartPreviewWantedSet) -> Void) {
        var set = smartPreviews.wantedSet ?? preferences.smartPreviewWantedSet
        let before = set
        change(&set)
        smartPreviews.wantedSet = set
        guard set != before else { return }
        switch persist {
        case .immediate: flushWantedSet()
        case .coalesced:
            guard smartPreviews.wantedPersistTask == nil else { return }
            let delay = smartPreviews.wantedPersistDelayNanoseconds
            smartPreviews.wantedPersistTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled else { return }
                self?.flushWantedSet()
            }
        }
    }

    /// Writes the in-memory wanted set now and drops a pending deferred write.
    func flushWantedSet() {
        smartPreviews.wantedPersistTask?.cancel()
        smartPreviews.wantedPersistTask = nil
        if let set = smartPreviews.wantedSet, set != preferences.smartPreviewWantedSet { preferences.smartPreviewWantedSet = set }
    }

    /// True when a restore really swapped the catalog in, or failed with the old catalog lost (a fresh empty one opens); a FAILED restore that put the old catalog back keeps its ids valid.
    static func replacedCatalog(by report: CatalogRestoreReport?) -> Bool {
        report?.replacedLiveCatalog ?? false
    }

    /// The catalog was swapped for a restored or repaired one at launch: the ids and failures describe the OLD catalog, so both stored
    /// lists are cleared (a wanted id could otherwise point at an unrelated photo of the new catalog).
    func forgetSmartPreviewWantedSet() {
        smartPreviews.wantedPersistTask?.cancel()
        smartPreviews.wantedPersistTask = nil
        smartPreviews.wantedSet = SmartPreviewWantedSet()
        preferences.smartPreviewWantedSet = SmartPreviewWantedSet()
    }

    var smartPreviewWantedSet: SmartPreviewWantedSet { smartPreviews.wantedSet ?? preferences.smartPreviewWantedSet }

    // MARK: - Launch catch-up

    /// Once per launch, only with 'Build Smart Previews on import' ON: builds the previews an AUTOMATIC build was asked for and did not finish
    /// (held and lost on quit, or still waiting when the app quit): the wanted set, nothing else. Goes through the SAME automatic path as
    /// build-on-import, so the Background Tasks policy holds and replays it. The scan runs off the main actor; the queue is `.utility`
    /// priority, works between photos and can be paused or stopped. Returns how many photos it handed to the queue. Not started under
    /// XCTest (tests call it directly).
    @discardableResult
    func runSmartPreviewCatchUp() async -> Int {
        let center = smartPreviews
        guard !center.catchUpDone, preferences.smartPreviewsBuildOnImport, let database else { return 0 }
        center.catchUpDone = true
        guard !smartPreviewWantedSet.wanted.isEmpty || !smartPreviewWantedSet.failures.isEmpty else { return 0 }
        guard let photos = try? await database.allPhotos() else { return 0 }
        // Forget wanted ids and failure keys of photos that are gone from the catalog (a failure key outlives its wanted id, so a deleted
        // photo's key would otherwise stay until the 2000-key cap pushed it out). Ids that still exist are never touched.
        let existingIDs = Set(photos.compactMap(\.id))
        withWantedSet { $0.prune(existingIDs: existingIDs) }
        let wantedSet = smartPreviewWantedSet
        guard !wantedSet.wanted.isEmpty else { return 0 }
        guard let records = try? await database.allSmartPreviews(),
              let snapshot = await computeSmartPreviewSnapshot() else { return 0 }
        let capBytes = SmartPreviewSettings.capBytes(megabytes: preferences.smartPreviewCapMegabytes)
        let used = capBytes > 0 ? await smartPreviewBytesUsed() : 0
        let budget = SmartPreviewCatchUp.budget(capBytes: capBytes, bytesUsed: used, records: records)
        // The scan runs off the main actor: a failure counts only while the original is unchanged since (size and mtime; reachable
        // originals only), then the pure rule picks the photos.
        let stat = center.statOriginal
        let limit = center.catchUpLimit
        let plan: SmartPreviewCatchUp.Plan = await Task.detached(priority: .utility) {
            let failuresByOwner = wantedSet.failureKeysByOwner()
            var paths: [Int64: String] = [:]
            if !failuresByOwner.isEmpty {
                for photo in photos { if let id = photo.id, paths[id] == nil { paths[id] = photo.path } }
            }
            var skip = Set<Int64>()
            for owner in wantedSet.wanted where !snapshot.offlinePhotoIDs.contains(owner) {
                guard let keys = failuresByOwner[owner], let path = paths[owner], let now = stat(path) else { continue }
                if keys.contains(SmartPreviewWantedSet.failureKey(owner: owner, size: now.size, mtime: now.mtime)) { skip.insert(owner) }
            }
            return SmartPreviewCatchUp.plan(
                wanted: wantedSet.wanted, photos: photos, offlinePhotoIDs: snapshot.offlinePhotoIDs,
                validPreviewOwnerIDs: snapshot.previewOwnerIDs, failureSkipOwnerIDs: skip, buildOnImportPreference: true, budget: budget,
                limit: limit)
        }.value
        // The awaits above may have let the user discard or delete previews, or switch the preference off: what the set holds NOW decides.
        guard preferences.smartPreviewsBuildOnImport else { return 0 }
        let stillWanted = Set(smartPreviewWantedSet.wanted)
        let build = plan.build.filter { $0.id.map(stillWanted.contains) ?? false }
        withWantedSet { set in
            set.remove(plan.resolved)
            set.rotate(build.compactMap(\.id))
        }
        guard !build.isEmpty else { return 0 }
        return buildSmartPreviews(for: build, automatic: true, catchUp: true)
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

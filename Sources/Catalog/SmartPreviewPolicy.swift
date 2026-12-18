import Foundation

// Pure rules of Smart Previews batch 5 (build triggers, badges, filter, cache size, offline-edit passes). Foundation only: no UI, no
// file access, no database. The model (`CatalogModel+SmartPreviews`) gathers the facts and calls these.

// MARK: - Settings

/// The user's choices behind Preferences > Library > Smart Previews. Every value read from `UserDefaults` goes through `normalized...`,
/// so a stale or foreign value reads as the default.
enum SmartPreviewSettings {
    /// Long-edge choices (pixels). Only applies to previews built from now on: an existing preview is never rebuilt because this changed
    /// (discard it and build again to get the new size).
    static let longEdgeChoices = [2048, 2560, 3200]
    static let defaultLongEdge = 2560
    /// Cache size caps in megabytes; 0 = no limit. The default is a by-eye number, not measured against any real library.
    static let capChoicesMB = [0, 1024, 2048, 5120, 10240, 20480]
    static let defaultCapMB = 5120

    static func normalizedLongEdge(_ value: Int) -> Int { longEdgeChoices.contains(value) ? value : defaultLongEdge }
    static func normalizedCapMB(_ value: Int) -> Int { capChoicesMB.contains(value) ? value : defaultCapMB }
    /// The cap in bytes; `0` for "no limit".
    static func capBytes(megabytes: Int) -> Int64 { Int64(max(0, megabytes)) * 1024 * 1024 }

    static func longEdgeTitle(_ value: Int) -> String { "\(value) px" }
    static func capTitle(megabytes: Int) -> String {
        if megabytes <= 0 { return "No limit" }
        return megabytes >= 1024 ? "\(megabytes / 1024) GB" : "\(megabytes) MB"
    }
}

// MARK: - What to build

/// One photograph a build is about: the preview belongs to the OWNER (a virtual copy resolves to its master, so copies share one file).
struct SmartPreviewTarget: Equatable, Sendable {
    var ownerID: Int64
    var path: String
    var filename: String

    /// One target per owner, in the order first met. A photo without an id has no row to attach a preview to and is dropped.
    static func targets(of photos: [Photo]) -> [SmartPreviewTarget] {
        var seen = Set<Int64>()
        var result: [SmartPreviewTarget] = []
        for photo in photos {
            guard let owner = SmartPreviewRecord.ownerID(of: photo), seen.insert(owner).inserted else { continue }
            result.append(SmartPreviewTarget(ownerID: owner, path: photo.path, filename: photo.filename))
        }
        return result
    }
}

enum SmartPreviewBuildDecision: Equatable, Sendable {
    case build
    /// A current preview exists (same format, intact file, original unchanged since).
    case alreadyCurrent
    /// The original cannot be read right now (offline drive, missing file, no access): nothing to build from.
    case originalUnavailable
    /// The original could not be inspected (size / modification time unreadable).
    case unreadable
}

enum SmartPreviewBuildPlan {
    /// Rules, in order: original not reachable -> `.originalUnavailable`; no readable size/mtime -> `.unreadable`; a record of the current
    /// format whose file is intact and whose original still has the recorded size and mtime -> `.alreadyCurrent`; else `.build`.
    static func decide(
        existing: SmartPreviewRecord?, previewFileIntact: Bool, original: (size: Int64, mtime: Double)?, availability: OriginalAvailability
    ) -> SmartPreviewBuildDecision {
        guard availability.isReachable else { return .originalUnavailable }
        guard let original else { return .unreadable }
        if let existing, existing.isCurrentFormat, previewFileIntact, existing.matchesOriginal(fileSize: original.size, mtime: original.mtime) {
            return .alreadyCurrent
        }
        return .build
    }
}

/// When a build starts without the user asking for it.
enum SmartPreviewAutoBuild {
    /// Build-on-import runs only when the preference is on AND something was actually added (an import that found nothing new, or
    /// one that failed, never starts a queue).
    static func shouldBuild(preferenceOn: Bool, addedPhotoCount: Int) -> Bool { preferenceOn && addedPhotoCount > 0 }
}

// MARK: - Queue state machine

/// The build queue's bookkeeping, pure so every transition is testable. One worker takes jobs one at a time; the runner
/// (`SmartPreviewQueue`) drives it. A paused queue hands out no job (the one in flight finishes); `cancel` drops everything not yet
/// started and never interrupts the job in flight (a RAW render holds `RenderGate`, which must not see a cancellation).
struct SmartPreviewQueueState: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case idle, running, paused }

    enum Outcome: Equatable, Sendable {
        case built
        case alreadyCurrent
        case originalUnavailable
        /// An unreachable original of a photo the launch catch-up handed over: counted, never reported (it stays wanted until reachable).
        case originalUnavailableQuiet
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var pending: [SmartPreviewTarget] = []
    private(set) var inFlight: SmartPreviewTarget?
    /// Everything accepted in the current run (a run ends when the queue drains and goes idle).
    private(set) var total = 0
    private(set) var built = 0
    private(set) var alreadyCurrent = 0
    private(set) var unavailable = 0
    private(set) var quietUnavailable = 0
    private(set) var failures: [String] = []
    private(set) var wasCancelled = false
    /// Jobs dropped by `cancel` that had not started.
    private(set) var droppedByCancel = 0

    var completed: Int { built + alreadyCurrent + unavailable + quietUnavailable + failures.count }
    var isBusy: Bool { phase != .idle }
    var isPaused: Bool { phase == .paused }

    /// Adds targets not already waiting or in flight. Returns how many were accepted. A new run starts fresh counters.
    @discardableResult
    mutating func enqueue(_ targets: [SmartPreviewTarget]) -> Int {
        if phase == .idle { resetRun() }
        var known = Set(pending.map(\.ownerID))
        if let inFlight { known.insert(inFlight.ownerID) }
        var accepted = 0
        for target in targets where known.insert(target.ownerID).inserted {
            pending.append(target)
            accepted += 1
        }
        if accepted > 0, wasCancelled {
            // New work after a Cancel (the job in flight was still finishing): the run is no longer "stopped".
            wasCancelled = false
            droppedByCancel = 0
        }
        total += accepted
        if accepted > 0, phase == .idle { phase = .running }
        return accepted
    }

    /// The next job, or nil when paused, empty or one is already in flight (single worker).
    mutating func next() -> SmartPreviewTarget? {
        guard phase == .running, inFlight == nil, !pending.isEmpty else { return nil }
        let job = pending.removeFirst()
        inFlight = job
        return job
    }

    mutating func finish(_ outcome: Outcome) {
        guard inFlight != nil else { return }
        inFlight = nil
        switch outcome {
        case .built: built += 1
        case .alreadyCurrent: alreadyCurrent += 1
        case .originalUnavailable: unavailable += 1
        case .originalUnavailableQuiet: quietUnavailable += 1
        case .failed(let message): failures.append(message)
        }
        // Idle whenever nothing is left, running or paused: a pause during the last job must not leave a stuck "paused" queue.
        if pending.isEmpty { phase = .idle }
    }

    mutating func pause() {
        guard phase == .running else { return }
        phase = .paused
    }

    mutating func resume() {
        guard phase == .paused else { return }
        if pending.isEmpty, inFlight == nil { phase = .idle } else { phase = .running }
    }

    /// Drops every job that has not started. The job in flight (if any) still finishes and is counted.
    mutating func cancel() {
        guard phase != .idle else { return }
        droppedByCancel += pending.count
        // Dropped jobs leave the run's total, so done / total can still reach its end after a Cancel and a new enqueue.
        total -= pending.count
        pending = []
        wasCancelled = true
        if inFlight == nil { phase = .idle } else if phase == .paused { phase = .running }
    }

    /// True when a run just ended (idle with something counted) and its summary has not been taken.
    var hasFinishedRun: Bool { phase == .idle && (total > 0 || wasCancelled) }

    mutating func resetRun() {
        total = 0
        built = 0
        alreadyCurrent = 0
        unavailable = 0
        quietUnavailable = 0
        failures = []
        wasCancelled = false
        droppedByCancel = 0
    }

    /// Progress for the activity row: jobs finished out of the run's total.
    var progress: ActivityItem.Progress { .steps(done: completed, total: max(total, 1)) }
}

// MARK: - Cache size

enum SmartPreviewEviction {
    /// The owners whose previews to delete so the cache fits `capBytes`, oldest `builtAt` first (ties: lower owner id first). A cap of
    /// 0 or less means no limit. `protected` owners are skipped even if that leaves the cache over the cap (the previews standing in for
    /// an offline photo are the only way to see it). Pure: the caller removes rows and files.
    static func plan(records: [SmartPreviewRecord], capBytes: Int64, protected: Set<Int64> = []) -> [Int64] {
        guard capBytes > 0 else { return [] }
        var total = records.reduce(Int64(0)) { $0 + max($1.bytes, 0) }
        guard total > capBytes else { return [] }
        var removed: [Int64] = []
        let oldestFirst = records.sorted { $0.builtAt == $1.builtAt ? $0.photoId < $1.photoId : $0.builtAt < $1.builtAt }
        for record in oldestFirst where total > capBytes {
            if protected.contains(record.photoId) { continue }
            removed.append(record.photoId)
            total -= max(record.bytes, 0)
        }
        return removed
    }

    /// "412 MB" / "1.3 GB" style text for the disk-used line.
    static func sizeText(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(bytes, 0), countStyle: .file)
    }
}

// MARK: - Availability snapshot, badges and filter

/// What the grid and filmstrip show next to a photo's availability.
enum SmartPreviewBadge: Equatable, Sendable {
    /// Original reachable and a Smart Preview exists.
    case preview
    /// Original offline, a Smart Preview exists: editable.
    case offlinePreview
    /// Original offline, no Smart Preview.
    case offline

    var title: String { self == .preview ? "Preview" : "Offline" }
    var symbol: String {
        switch self {
        case .preview: return "photo.badge.checkmark"
        case .offlinePreview: return "externaldrive.badge.checkmark"
        case .offline: return "externaldrive.badge.xmark"
        }
    }
    var help: String {
        switch self {
        case .preview: return "This photo has a Smart Preview."
        case .offlinePreview: return "The original is offline. You can still edit this photo using its Smart Preview."
        case .offline: return "The original is offline and there is no Smart Preview, so this photo cannot be edited."
        }
    }
}

/// A point-in-time view of which photos are offline, which have a usable Smart Preview and which have offline edits waiting. Built
/// off-main (`SmartPreviewSnapshotBuilder`), published as one value, read by cells synchronously (a lookup, never I/O).
struct SmartPreviewSnapshot: Equatable, Sendable {
    /// Rows (masters and virtual copies) whose original's drive is offline.
    var offlinePhotoIDs: Set<Int64> = []
    /// Owners with a current-format preview whose file is intact.
    var previewOwnerIDs: Set<Int64> = []
    /// Offline edits waiting, by `Photo.editKey`.
    var pending: [String: PendingEditStatus] = [:]

    var hasAnyData: Bool { !offlinePhotoIDs.isEmpty || !previewOwnerIDs.isEmpty || !pending.isEmpty }

    func isOffline(_ photo: Photo) -> Bool { photo.id.map(offlinePhotoIDs.contains) ?? false }
    func hasPreview(_ photo: Photo) -> Bool { SmartPreviewRecord.ownerID(of: photo).map(previewOwnerIDs.contains) ?? false }
    func pendingStatus(for photo: Photo) -> PendingEditStatus? { pending[photo.editKey] }

    func badge(for photo: Photo) -> SmartPreviewBadge? {
        switch (isOffline(photo), hasPreview(photo)) {
        case (true, true): return .offlinePreview
        case (true, false): return .offline
        case (false, true): return .preview
        case (false, false): return nil
        }
    }

    /// How many of these photo ids are offline.
    func offlineCount(ids: [Int64]) -> Int { ids.filter(offlinePhotoIDs.contains).count }

    /// Photo ids whose preview must not be evicted: the offline ones (the preview is their only picture) and every owner behind them.
    func protectedOwners(photos: [Photo]) -> Set<Int64> {
        Set(photos.filter(isOffline).compactMap { SmartPreviewRecord.ownerID(of: $0) })
    }
}

/// Which photos the volume probes must cover: one representative path per mounted-volume root. Only `/Volumes/<name>` roots can be
/// offline; the startup volume (`/`) is never probed. The probe is then asked ONE question per volume (never one per photo), so a
/// dead mount costs one bounded probe, not thousands.
enum OfflineVolumeProbePlan {
    /// volume key -> the first path found on it, volumes in first-seen order.
    static func representatives(paths: [String]) -> [(volume: String, path: String)] {
        var seen = Set<String>()
        var result: [(String, String)] = []
        for path in paths {
            let volume = FileSystemOriginalAvailabilityProbe.volumeKey(forPath: path)
            guard volume != "/", seen.insert(volume).inserted else { continue }
            result.append((volume, path))
        }
        return result
    }

    /// The volumes whose representative answered "the drive is not there" (offline or timed out).
    static func offlineVolumes(answers: [String: OriginalAvailability]) -> Set<String> {
        Set(answers.filter { $0.value.isDriveOffline }.map(\.key))
    }

    /// Photo ids living on an offline volume.
    static func offlinePhotoIDs(photos: [Photo], offlineVolumes: Set<String>) -> Set<Int64> {
        guard !offlineVolumes.isEmpty else { return [] }
        var ids = Set<Int64>()
        for photo in photos {
            guard let id = photo.id else { continue }
            if offlineVolumes.contains(FileSystemOriginalAvailabilityProbe.volumeKey(forPath: photo.path)) { ids.insert(id) }
        }
        return ids
    }
}

/// The Library filter "Has Smart Preview / Offline".
enum LibraryAvailabilityFilter: String, CaseIterable, Identifiable, Sendable, Codable {
    case all, hasSmartPreview, offline

    var id: Self { self }

    var label: String {
        switch self {
        case .all: return "Any Availability"
        case .hasSmartPreview: return "Has Smart Preview"
        case .offline: return "Offline"
        }
    }

    func matches(_ photo: Photo, snapshot: SmartPreviewSnapshot) -> Bool {
        switch self {
        case .all: return true
        case .hasSmartPreview: return snapshot.hasPreview(photo)
        case .offline: return snapshot.isOffline(photo)
        }
    }
}

// MARK: - Menu gate

enum SmartPreviewGate {
    /// Build is useful when at least one target's original is reachable.
    static func canBuild(visibleCount: Int, offlineCount: Int) -> Bool { visibleCount > 0 && offlineCount < visibleCount }
    /// Export works on whatever is reachable (offline photos are reported as not written); only a selection that is ALL offline has
    /// nothing to export.
    static func canExport(visibleCount: Int, offlineCount: Int) -> Bool { offlineCount < max(visibleCount, 1) }
    /// A merge needs every frame's pixels, so ONE offline photo blocks it.
    static func canMerge(offlineCount: Int) -> Bool { offlineCount == 0 }
}

// MARK: - Spool cleanup guard

enum SpoolCleanupPolicy {
    /// The offline-edit spool's orphan cleanup must not run on a launch that swapped in a restored catalog: that catalog has no
    /// `pending_edit` rows for the payload files in the spool, so real offline edits would look like orphans. Any restore report
    /// (restored or failed) skips it for this launch, and the check is conservative: unknown means skip.
    static func shouldCleanOrphans(restoreReport: CatalogRestoreReport?, isRunningUnderXCTest: Bool) -> Bool {
        restoreReport == nil && !isRunningUnderXCTest
    }
}

// MARK: - Offline edits: what a pass reports

/// Turns the flusher's per-photo outcomes into results the window shows. A conflict or a failure (an edit that was NOT written) is
/// alert-class; "needs reconnect" is too; a pass that only waits for a drive says nothing. A problem already announced this session is
/// not announced again by an automatic pass (a volume that mounts every few minutes must not re-raise the same alert); a manual
/// "Check for offline edits" always reports everything.
enum OfflineEditsFeedback {
    static let title = "Offline Edits"

    struct Report: Equatable, Sendable {
        var feedback: [Feedback]
        /// Problem keys now announced (`editKey|reason`).
        var announced: Set<String>
    }

    static func make(
        outcomes: [String: PendingEditOutcome], alreadyAnnounced: Set<String>, manual: Bool
    ) -> Report {
        var announced = alreadyAnnounced
        var written = 0
        var waiting = 0
        var conflicts: [String] = []
        var reconnect: [String] = []
        var failed: [String] = []
        func name(_ key: String) -> String { URL(fileURLWithPath: Photo.splitEditKey(key).path).lastPathComponent }
        for (key, outcome) in outcomes.sorted(by: { $0.key < $1.key }) {
            switch outcome {
            case .flushed, .flushedNewerEditQueued, .alreadyApplied: written += 1
            case .waitingForOriginal: waiting += 1
            case .conflict(let reason):
                if manual || announced.insert("\(key)|conflict").inserted { conflicts.append("\(name(key)): \(reason.message)") }
            case .needsReconnect:
                if manual || announced.insert("\(key)|reconnect").inserted { reconnect.append(name(key)) }
            case .failed(let message):
                if manual || announced.insert("\(key)|failed").inserted { failed.append("\(name(key)): \(message)") }
            case .noPending, .discarded, .superseded: break
            }
        }
        var items: [Feedback] = []
        let problems = conflicts.count + reconnect.count + failed.count
        if problems > 0 {
            var lines: [String] = []
            if !conflicts.isEmpty {
                lines.append("Edits made while offline were NOT saved because the saved edits changed meanwhile (both versions are kept, nothing was overwritten):")
                lines.append(contentsOf: conflicts)
            }
            if !reconnect.isEmpty {
                lines.append("These photos are back, but this app has no permission to save into their folder yet. Reconnect the folder to save the offline edits: " + reconnect.joined(separator: ", ") + ".")
            }
            if !failed.isEmpty {
                lines.append("These offline edits could not be saved and will be retried:")
                lines.append(contentsOf: failed)
            }
            items.append(Feedback(kind: .incomplete, title: title, message: lines.joined(separator: "\n")))
        }
        if written > 0 {
            items.append(Feedback(kind: .done, title: title,
                                  message: "Saved the offline edits of \(written) photo\(written == 1 ? "" : "s") now that the original is back."))
        } else if manual, problems == 0 {
            items.append(Feedback(kind: .nothingToDo, title: title, message: waiting > 0
                ? "\(waiting) photo\(waiting == 1 ? " has" : "s have") offline edits waiting for the drive to come back."
                : "There are no offline edits to save."))
        }
        return Report(feedback: items, announced: announced)
    }
}

// MARK: - Build run summary

enum SmartPreviewFeedback {
    static let title = "Smart Previews"

    /// One result for a finished run. `automatic` (build-on-import) stays silent on plain success but never hides a problem.
    /// `state.quietUnavailable` (jobs the launch catch-up handed over whose original is offline): neither counted as not written nor
    /// mentioned (they stay wanted until reachable); `state.unavailable` (every other job) is reported exactly as before.
    static func summary(_ state: SmartPreviewQueueState, automatic: Bool) -> Feedback? {
        let notWritten = state.unavailable + state.failures.count
        let kind = FeedbackClassifier.batch(
            written: state.built, unchanged: state.alreadyCurrent + state.quietUnavailable, notWritten: notWritten,
            caveats: state.wasCancelled ? 1 : 0)
        if automatic, kind == .done || kind == .nothingToDo { return nil }
        var parts: [String] = []
        if state.built > 0 { parts.append("Built \(state.built) Smart Preview\(state.built == 1 ? "" : "s").") }
        if state.alreadyCurrent > 0 { parts.append("\(state.alreadyCurrent) already up to date.") }
        if state.unavailable > 0 {
            parts.append("\(state.unavailable) skipped because the original is offline or cannot be read.")
        }
        if !state.failures.isEmpty {
            parts.append("\(state.failures.count) could not be built:")
            parts.append(contentsOf: state.failures.prefix(5))
            if state.failures.count > 5 { parts.append("and \(state.failures.count - 5) more.") }
        }
        if state.wasCancelled { parts.append("Stopped: \(state.droppedByCancel) not started.") }
        if parts.isEmpty { parts.append("Nothing to build.") }
        return Feedback(kind: kind, title: title, message: parts.joined(separator: state.failures.isEmpty ? " " : "\n"))
    }
}

// MARK: - Pending-edit chip

extension PendingEditStatus {
    /// The short text of the chip on a cell with offline edits waiting.
    var chipTitle: String {
        switch self {
        case .queued: return "Edits waiting"
        case .needsReconnect: return "Reconnect folder"
        case .conflict: return "Edit conflict"
        case .failed: return "Edit not saved"
        }
    }

    /// True when the user has to do something (the chip is drawn in the warning colour).
    var needsAttention: Bool { self != .queued }

    var chipHelp: String {
        switch self {
        case .queued: return "Edits made while the original was offline are waiting to be saved when it is back."
        case .needsReconnect: return "The original is back, but this app needs permission to save into its folder."
        case .conflict: return "The saved edits changed while you edited offline. Both versions are kept until you choose."
        case .failed: return "The offline edits could not be saved yet and will be tried again."
        }
    }
}

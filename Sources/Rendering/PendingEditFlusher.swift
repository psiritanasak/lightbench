import Foundation

/// A folder-access answer that was obtained WITHOUT showing anything to the user.
struct PendingEditFolderGrant: Sendable {
    let isGranted: Bool
    /// Ends the access window (`stopAccessingSecurityScopedResource` when this call started one). Called exactly once.
    let end: @Sendable () -> Void

    static let denied = PendingEditFolderGrant(isGranted: false, end: {})
}

/// Resolves access to a sidecar's folder for a BACKGROUND reconcile. Contract: never prompts (no `NSOpenPanel`, no
/// `resolveOrRequest`); a stale or missing bookmark is simply `denied`, and the edits stay queued as `needsReconnect`.
protocol PendingEditFolderAccess: Sendable {
    func beginAccess(toFolder folder: URL) async -> PendingEditFolderGrant
}

/// What one reconcile did.
enum PendingEditOutcome: Equatable, Sendable {
    case noPending
    /// The original is still offline: nothing was touched.
    case waitingForOriginal
    case needsReconnect
    /// The offline edits were written to the sidecar and the spool entry removed.
    case flushed
    /// The sidecar already held the spooled bytes; the spool entry was removed without writing.
    case alreadyApplied
    case conflict(PendingEditReconcile.ConflictReason)
    /// The write (or a payload read) failed; kept for the next pass.
    case failed(String)
    /// The user chose `keepDisk`: the spool entry was discarded.
    case discarded
}

/// Carries a spooled edit set back to its real sidecar once the original is reachable again, under
/// `PendingEditReconcile`'s rules. An actor: two passes (a launch pass and a volume-mounted notification) can never both write.
///
/// Never prompts, never writes anything but the one sidecar named by the edit key (and, on `keepOffline`, a backup copy of the
/// sidecar it replaces inside the spool's Conflicts folder). The payload is written byte for byte and read back to verify.
actor PendingEditFlusher {
    private let store: PendingEditStore
    private let probe: any OriginalAvailabilityProbe
    private let access: any PendingEditFolderAccess

    init(store: PendingEditStore, probe: any OriginalAvailabilityProbe = FileSystemOriginalAvailabilityProbe(), access: any PendingEditFolderAccess) {
        self.store = store
        self.probe = probe
        self.access = access
    }

    /// One pass over every spooled edit set, in key order.
    func reconcileAll() async -> [String: PendingEditOutcome] {
        var result: [String: PendingEditOutcome] = [:]
        guard let rows = try? await store.allPendingEdits() else { return result }
        for row in rows { result[row.editKey] = await reconcile(editKey: row.editKey) }
        return result
    }

    // An actor does not serialise across `await`: two passes would interleave and both write. This gate makes each pass (and each
    // resolution) run to completion before the next starts, so a spooled edit set is flushed exactly once.
    private var gateHeld = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireGate() async {
        if gateHeld {
            await withCheckedContinuation { gateWaiters.append($0) }
        } else {
            gateHeld = true
        }
    }

    private func releaseGate() {
        if gateWaiters.isEmpty { gateHeld = false } else { gateWaiters.removeFirst().resume() }
    }

    func reconcile(editKey: String) async -> PendingEditOutcome {
        await acquireGate()
        let outcome = await reconcileLocked(editKey: editKey)
        releaseGate()
        return outcome
    }

    private func reconcileLocked(editKey: String) async -> PendingEditOutcome {
        guard let row = try? await store.pendingEdit(forEditKey: editKey) else { return .noPending }
        let target = Photo.splitEditKey(editKey)
        let photoURL = URL(fileURLWithPath: target.path)
        guard let sidecar = SidecarStore.versionedSidecarURL(for: photoURL, versionKey: target.versionKey) else {
            return await fail(row, "The edit key is malformed.")
        }
        let payload = store.payloadData(forEditKey: editKey)
        let payloadValid = payload.map { (try? JSONDecoder().decode(EditState.self, from: $0)) != nil } ?? false

        let availability = await probe.availability(ofFileAtPath: target.path)
        // Access is only asked for once there is something to write: an offline original never opens a scope.
        var grant = PendingEditFolderGrant.denied
        if availability.isReachable, payloadValid {
            grant = await access.beginAccess(toFolder: photoURL.deletingLastPathComponent())
        }
        defer { if grant.isGranted { grant.end() } }

        let disk = Self.readDisk(sidecar)
        let facts = PendingEditReconcile.Facts(
            originalAvailable: availability.isReachable, folderAccessGranted: grant.isGranted, disk: disk,
            base: row.baseSidecarFingerprint, payloadValid: payloadValid,
            payloadFingerprint: payload.map(PendingEditFingerprint.of) ?? ""
        )
        switch PendingEditReconcile.decide(facts) {
        case .damaged:
            return await fail(row, "The spooled edit file is missing or damaged.")
        case .waitForOriginal:
            await setStatus(.queued, detail: availability.message(forFileNamed: photoURL.lastPathComponent), row)
            return .waitingForOriginal
        case .needsReconnect:
            await setStatus(.needsReconnect, detail: "Reconnect the folder to save the offline edits.", row)
            return .needsReconnect
        case .alreadyApplied:
            try? await store.remove(editKey: editKey)
            return .alreadyApplied
        case .conflict(let reason):
            await setStatus(.conflict, detail: reason.message, row)
            return .conflict(reason)
        case .write:
            guard let payload else { return await fail(row, "The spooled edit file is missing.") }
            return await write(payload, to: sidecar, row: row)
        }
    }

    /// Applies the user's answer to a conflict (only for a row currently in `.conflict`; anything else is left alone and
    /// re-evaluated normally). `keepOffline` still needs the original and folder access: it goes through the same write path with
    /// the disk sidecar backed up first.
    func resolve(editKey: String, _ resolution: PendingEditReconcile.Resolution) async -> PendingEditOutcome {
        await acquireGate()
        let outcome = await resolveLocked(editKey: editKey, resolution)
        releaseGate()
        return outcome
    }

    private func resolveLocked(editKey: String, _ resolution: PendingEditReconcile.Resolution) async -> PendingEditOutcome {
        guard let row = try? await store.pendingEdit(forEditKey: editKey), row.status == .conflict else { return await reconcileLocked(editKey: editKey) }
        switch resolution {
        case .keepDisk:
            try? await store.remove(editKey: editKey)
            return .discarded
        case .keepOffline:
            let target = Photo.splitEditKey(editKey)
            let photoURL = URL(fileURLWithPath: target.path)
            guard let sidecar = SidecarStore.versionedSidecarURL(for: photoURL, versionKey: target.versionKey),
                  let payload = store.payloadData(forEditKey: editKey),
                  (try? JSONDecoder().decode(EditState.self, from: payload)) != nil
            else { return await fail(row, "The spooled edit file is missing or damaged.") }
            let availability = await probe.availability(ofFileAtPath: target.path)
            guard availability.isReachable else { return .waitingForOriginal }
            let grant = await access.beginAccess(toFolder: photoURL.deletingLastPathComponent())
            guard grant.isGranted else {
                await setStatus(.needsReconnect, detail: "Reconnect the folder to save the offline edits.", row)
                return .needsReconnect
            }
            defer { grant.end() }
            if let existing = try? Data(contentsOf: sidecar) {
                let backup = store.conflictsDirectory.appendingPathComponent(
                    PendingEditFingerprint.of(Data(editKey.utf8)).prefix(16) + "-" + PendingEditFingerprint.of(existing).prefix(16) + ".json")
                do {
                    try FileManager.default.createDirectory(at: store.conflictsDirectory, withIntermediateDirectories: true)
                    try existing.write(to: backup, options: .atomic)
                } catch {
                    return await fail(row, "Couldn't back up the edit file on disk, so it was not replaced.")
                }
            } else if FileManager.default.fileExists(atPath: sidecar.path) {
                return await fail(row, "The edit file on disk could not be read, so it was not replaced.")
            }
            return await write(payload, to: sidecar, row: row)
        }
    }

    // MARK: - Steps

    private func write(_ payload: Data, to sidecar: URL, row: PendingEdit) async -> PendingEditOutcome {
        do {
            try payload.write(to: sidecar, options: .atomic)
            guard let back = try? Data(contentsOf: sidecar), back == payload else {
                return await fail(row, "The edit file did not read back as written.")
            }
        } catch {
            return await fail(row, "Couldn't write the edit file: \(error.localizedDescription)")
        }
        try? await store.remove(editKey: row.editKey)
        return .flushed
    }

    private func fail(_ row: PendingEdit, _ detail: String) async -> PendingEditOutcome {
        await setStatus(.failed, detail: detail, row)
        return .failed(detail)
    }

    private func setStatus(_ status: PendingEditStatus, detail: String?, _ row: PendingEdit) async {
        try? await store.database.setPendingEditStatus(status, detail: detail, forKey: row.editKey)
    }

    /// The sidecar on disk as the reconcile rules see it. Existence is checked first so an unreadable existing file is never
    /// mistaken for a missing one (`SidecarStore.ReadResult`'s data-loss rule).
    static func readDisk(_ sidecar: URL) -> PendingEditFingerprint.Disk {
        guard FileManager.default.fileExists(atPath: sidecar.path) else { return .missing }
        guard let data = try? Data(contentsOf: sidecar) else { return .undecodable(fingerprint: PendingEditFingerprint.unreadable) }
        let fingerprint = PendingEditFingerprint.of(data)
        return (try? JSONDecoder().decode(EditState.self, from: data)) != nil ? .present(fingerprint: fingerprint) : .undecodable(fingerprint: fingerprint)
    }
}

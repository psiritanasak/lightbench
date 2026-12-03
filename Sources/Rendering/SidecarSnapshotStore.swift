import Foundation

/// The baselines of offline Smart Preview editing: a local copy of each edit file (`<photo>.photoapp.json`, `_history` included)
/// as it was the last time the original was reachable, plus its `preview_sidecar_snapshot` row.
///
/// Why it exists: while the original's drive is unplugged the edit file cannot be read, so a preview would open at default settings and
/// the first offline edit would spool with an unknown base (every such photo then ended in a conflict at reconnect where "Keep Offline"
/// replaces the earlier edits). With a snapshot the Editor opens the preview from the saved edits, and the spool's base is the
/// snapshot's fingerprint, so reconnecting with an unchanged edit file is a clean write.
///
/// Lives in its OWN folder (`Application Support/PhotoApp/SidecarSnapshots`), deliberately not inside `SmartPreviews/`: that store's
/// garbage collection deletes every file in its shard folders that is not a preview, and "Delete All Smart Previews" removes the whole
/// folder, either of which would silently destroy a baseline an offline edit still needs. Files are content-addressed
/// (`<fingerprint>.json`, 64 lowercase hex) and a stored name is validated before it becomes a path component.
///
/// This type never touches a photo's real edit file for writing. Reading the real file is `readDisk`, which the CALLER runs inside a
/// folder-access window (this type does no scope handling and never prompts) and only while the original is reachable.
struct SidecarSnapshotStore: Sendable {
    let directory: URL
    let database: CatalogDatabase
    private let mutex: AsyncMutex
    private let sequencer: Sequencer

    init(directory: URL, database: CatalogDatabase) {
        self.directory = directory
        self.database = database
        self.mutex = AsyncMutex.shared(forDirectory: directory)
        self.sequencer = Sequencer.shared(forDirectory: directory)
    }

    /// Orders the captures of one edit key. Every read of the edit file (and every write the app does) takes a STAMP from one counter
    /// at the moment it happens; `apply` refuses a stamp older than one already applied for that key, so a slow read that began
    /// before a newer save can never roll the baseline back. One per directory (shared by every copy of the store).
    final class Sequencer: @unchecked Sendable {
        private let lock = NSLock()
        private var counter = 0
        private var applied: [String: Int] = [:]
        private static let registryLock = NSLock()
        nonisolated(unsafe) private static var registry: [String: Sequencer] = [:]

        static func shared(forDirectory directory: URL) -> Sequencer {
            let key = directory.standardizedFileURL.resolvingSymlinksInPath().path
            registryLock.lock()
            defer { registryLock.unlock() }
            if let existing = registry[key] { return existing }
            let created = Sequencer()
            registry[key] = created
            return created
        }

        func next() -> Int { lock.withLock { counter += 1; return counter } }

        /// True (and remembered) unless a newer stamp was already applied for `key`. The stamp is remembered when it is ACCEPTED, before the
        /// caller's database / file write: if that write then throws, an older capture is refused too and the baseline stays as it was.
        /// That is deliberate and safe (a stale or missing baseline ends in a conflict prompt at reconnect, never in a silent overwrite).
        func accept(_ key: String, stamp: Int) -> Bool {
            lock.withLock {
                if let last = applied[key], last > stamp { return false }
                applied[key] = stamp
                return true
            }
        }
    }

    /// A stamp for a read or write that is happening NOW (take it BEFORE reading the edit file, or right after writing it).
    func stamp() -> Int { sequencer.next() }

    /// The real folder; a throwaway temp folder under XCTest.
    static func defaultDirectory(isRunningUnderXCTest: Bool = CatalogDatabase.isRunningUnderXCTest) -> URL {
        if isRunningUnderXCTest {
            return FileManager.default.temporaryDirectory.appendingPathComponent(
                "PhotoApp-XCTest-sidecarsnapshots-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PhotoApp", isDirectory: true).appendingPathComponent("SidecarSnapshots", isDirectory: true)
    }

    static func fileName(forFingerprint fingerprint: String) -> String { fingerprint + ".json" }

    /// 64 lowercase hex characters plus `.json`.
    static func isValidFileName(_ name: String) -> Bool {
        guard name.hasSuffix(".json") else { return false }
        let stem = name.dropLast(5)
        return stem.utf8.count == 64 && stem.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    func fileURL(forName name: String) -> URL? {
        Self.isValidFileName(name) ? directory.appendingPathComponent(name) : nil
    }

    // MARK: Reading the real edit file

    /// What the edit file beside a reachable original holds. Blocking file I/O: call off-main, inside an active folder-access window.
    enum DiskRead: Equatable, Sendable {
        case missing
        case present(Data)
        /// Exists but is unreadable or does not decode as an edit file.
        case undecodable
        /// The photo (or its folder) was gone when the read finished, e.g. the drive was pulled after the availability probe: what was
        /// read says nothing about the edit file, so the baseline is left exactly as it was.
        case unavailable
    }

    static func readDisk(photoURL: URL, versionKey: String?) -> DiskRead {
        let read = SidecarStore.readWithData(forPhotoAt: photoURL, versionKey: versionKey)
        // Checked AFTER the read: a "missing" or unreadable edit file only counts when the photo itself is still there.
        let photoStillThere = FileManager.default.fileExists(atPath: photoURL.path)
        switch read.result {
        case .missing: return photoStillThere ? .missing : .unavailable
        case .undecodable: return photoStillThere ? .undecodable : .unavailable
        case .decoded: return read.data.map { .present($0) } ?? .undecodable
        }
    }

    // MARK: Writing a baseline

    /// Applies what `read` found as the baseline of `editKey` (`SidecarSnapshotDecision.decide`): the bytes are written
    /// (atomically, content-addressed) BEFORE the row points at them; a replaced file is deleted only when no row refers to it.
    @discardableResult
    func apply(
        _ read: DiskRead, editKey: String, photoId: Int64?, ownerId: Int64, stamp: Int? = nil, now: Date = Date()
    ) async throws -> SidecarSnapshotDecision {
        if read == .unavailable { return .unchanged }
        let stamp = stamp ?? sequencer.next()
        return try await mutex.withLock {
            // An older read arriving after a newer capture of the same key is dropped.
            guard sequencer.accept(editKey, stamp: stamp) else { return .unchanged }
            let existing = try await database.sidecarSnapshot(forKey: editKey)
            let disk: PendingEditFingerprint.Disk
            switch read {
            case .missing: disk = .missing
            case .undecodable: disk = .undecodable(fingerprint: PendingEditFingerprint.unreadable)
            case .unavailable: return .unchanged
            case .present(let data): disk = .present(fingerprint: PendingEditFingerprint.of(data))
            }
            let decision = SidecarSnapshotDecision.decide(disk: disk, existing: existing)
            switch decision {
            case .unchanged:
                // The row is right; make sure its FILE is too (repair a missing or damaged copy from the bytes just read).
                if case .present(let data) = read, let name = existing?.fileName, let url = fileURL(forName: name),
                   (try? Data(contentsOf: url)).map(PendingEditFingerprint.of) != existing?.fingerprint {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try data.write(to: url, options: .atomic)
                }
                // Keep the row's owner / photo id current (a copy's master never changes, but an id can be backfilled).
                if let existing, existing.ownerId != ownerId || (photoId != nil && existing.photoId != photoId) {
                    var row = existing
                    row.ownerId = ownerId
                    row.photoId = photoId ?? existing.photoId
                    try await database.saveSidecarSnapshot(row)
                }
            case .recordAbsent:
                try await database.saveSidecarSnapshot(SidecarSnapshot(
                    editKey: editKey, photoId: photoId, ownerId: ownerId, fileName: nil,
                    fingerprint: PendingEditFingerprint.none, capturedAt: now))
                await removeIfUnreferenced(existing?.fileName)
            case .store(let fingerprint):
                guard case .present(let data) = read else { return decision }
                let name = Self.fileName(forFingerprint: fingerprint)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: directory.appendingPathComponent(name), options: .atomic)
                try await database.saveSidecarSnapshot(SidecarSnapshot(
                    editKey: editKey, photoId: photoId, ownerId: ownerId, fileName: name, fingerprint: fingerprint, capturedAt: now))
                if existing?.fileName != name { await removeIfUnreferenced(existing?.fileName) }
            case .remove:
                _ = try await database.deleteSidecarSnapshot(forKey: editKey)
                await removeIfUnreferenced(existing?.fileName)
            }
            return decision
        }
    }

    /// Records the EXACT bytes the app itself just wrote as the edit file of `editKey` (an Editor save, a flush, Paste, Undo Paste): no
    /// re-read, so there is nothing to race and no dependence on the drive still being there. `stamp` was taken when the write finished.
    @discardableResult
    func record(
        bytes: Data, editKey: String, photoId: Int64?, ownerId: Int64, stamp: Int, now: Date = Date()
    ) async throws -> SidecarSnapshotDecision {
        let decodes = (try? JSONDecoder().decode(EditState.self, from: bytes)) != nil
        return try await apply(decodes ? .present(bytes) : .undecodable, editKey: editKey, photoId: photoId, ownerId: ownerId, stamp: stamp, now: now)
    }

    private func removeIfUnreferenced(_ name: String?) async {
        guard let name, let url = fileURL(forName: name),
              let referenced = try? await database.referencedSidecarSnapshotFiles(), !referenced.contains(name) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Reading a baseline back

    /// What the Editor may start an offline session from.
    enum Baseline: Equatable, Sendable {
        /// No row, a row whose file is missing, truncated or does not match its fingerprint, or a failed read: the base stays unknown.
        case unknown
        /// The edit file did not exist when the original was last reachable.
        case absent
        /// The edit file's exact bytes and their fingerprint (verified against the row).
        case present(bytes: Data, fingerprint: String)
    }

    /// `photoId` / `ownerId` identify the photo being opened: a row written for another catalog row (a rename moved a different photo
    /// onto this path) is `.unknown`, never that other photo's edits.
    func baseline(forEditKey editKey: String, photoId: Int64?, ownerId: Int64?) async -> Baseline {
        guard let row = (try? await database.sidecarSnapshot(forKey: editKey)) ?? nil else { return .unknown }
        guard let photoId, let ownerId, row.ownerId == ownerId, row.photoId == nil || row.photoId == photoId else { return .unknown }
        if row.isAbsentBaseline { return .absent }
        guard let name = row.fileName, let url = fileURL(forName: name) else { return .unknown }
        let expected = row.fingerprint
        return await Task.detached(priority: .userInitiated) { () -> Baseline in
            guard let data = try? Data(contentsOf: url), PendingEditFingerprint.of(data) == expected else { return .unknown }
            return .present(bytes: data, fingerprint: expected)
        }.value
    }

    // MARK: Housekeeping

    /// Removes the rows nothing needs (`CatalogDatabase.pruneSidecarSnapshots`) and then the files no row refers to that are older
    /// than `grace` (a file an in-flight `apply` just wrote is never touched). Only validly named files at the top level are
    /// considered. Returns (rows removed, files removed).
    @discardableResult
    func cleanUp(grace: TimeInterval = 600, now: Date = Date()) async throws -> (rows: Int, files: Int) {
        try await mutex.withLock {
            let rows = try await database.pruneSidecarSnapshots()
            let referenced = try await database.referencedSidecarSnapshotFiles()
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])) ?? []
            var files = 0
            for url in urls {
                let name = url.lastPathComponent
                guard Self.isValidFileName(name), !referenced.contains(name) else { continue }
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true, let modified = values?.contentModificationDate,
                      now.timeIntervalSince(modified) >= grace else { continue }
                if (try? FileManager.default.removeItem(at: url)) != nil { files += 1 }
            }
            return (rows, files)
        }
    }
}

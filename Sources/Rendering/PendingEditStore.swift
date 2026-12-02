import Foundation
import GRDB

/// A minimal FIFO async mutex: each holder runs to completion before the next starts, across `await`s.
final class AsyncMutex: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func enter() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if held { return false }
        held = true
        return true
    }

    private func enqueue(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        // The holder may have left between `enter()` and now: then nobody would resume us, so take the lock directly.
        if !held {
            held = true
            lock.unlock()
            continuation.resume()
            return
        }
        waiters.append(continuation)
        lock.unlock()
    }

    private func leave() {
        lock.lock()
        if waiters.isEmpty {
            held = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: AsyncMutex] = [:]

    /// ONE mutex per spool directory (by standardized path), so two store instances over the same folder exclude each other.
    static func shared(forDirectory directory: URL) -> AsyncMutex {
        let key = directory.standardizedFileURL.resolvingSymlinksInPath().path
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = registry[key] { return existing }
        let created = AsyncMutex()
        registry[key] = created
        return created
    }

    func acquire() async {
        if !enter() { await withCheckedContinuation { enqueue($0) } }
    }

    func release() { leave() }

    func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        if !enter() { await withCheckedContinuation { enqueue($0) } }
        defer { leave() }
        return try await body()
    }
}

/// What this process last wrote to each sidecar through a flush, keyed by spool folder + edit key. A new spool row that has no
/// recorded base of its own (the previous row was just flushed and removed) starts from this, so continued offline editing is
/// compared against the file the flush wrote, never against "unknown" (which would read as a conflict with our own write).
final class FlushedBaseRegistry: @unchecked Sendable {
    static let shared = FlushedBaseRegistry()
    private let lock = NSLock()
    private var bases: [String: String] = [:]

    private func key(_ directory: URL, _ editKey: String) -> String {
        directory.standardizedFileURL.resolvingSymlinksInPath().path + "\n" + editKey
    }
    func record(directory: URL, editKey: String, fingerprint: String) {
        lock.lock(); bases[key(directory, editKey)] = fingerprint; lock.unlock()
    }
    func base(directory: URL, editKey: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return bases[key(directory, editKey)]
    }
}

/// The spool of edits made while a photo's original was offline: payload files (the exact JSON `SidecarStore` would have
/// written, `_history` included) plus their `pending_edit` rows. Keyed by `Photo.editKey`, so a master and each virtual copy
/// spool separately.
///
/// A payload file is named after its OWN content (`<sha256(editKey)>-<sha256(payload)>.json`) and the row's `payloadFile` names
/// the current one. So a reader holds exactly the version it read, and "remove what I flushed" (`completeFlush`) is a
/// conditional write: if a newer edit replaced the row meanwhile, that newer edit is left alone. `enqueue` and the completions
/// run under one mutex shared by every copy of the store.
///
/// This type never touches a photo's real sidecar; `PendingEditFlusher` does that, under the reconcile rules. The folder is in
/// Application Support, never beside an original.
struct PendingEditStore: Sendable {
    let directory: URL
    let database: CatalogDatabase
    private let mutex: AsyncMutex

    init(directory: URL, database: CatalogDatabase) {
        self.directory = directory
        self.database = database
        self.mutex = AsyncMutex.shared(forDirectory: directory)
    }

    /// The real folder; a throwaway temp folder under XCTest.
    static func defaultDirectory(isRunningUnderXCTest: Bool = CatalogDatabase.isRunningUnderXCTest) -> URL {
        if isRunningUnderXCTest {
            return FileManager.default.temporaryDirectory.appendingPathComponent(
                "PhotoApp-XCTest-pendingedits-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PhotoApp", isDirectory: true).appendingPathComponent("PendingEdits", isDirectory: true)
    }

    /// Hashed so an edit key (a path, possibly with a unit separator) never becomes a path component.
    static func payloadFileName(forEditKey editKey: String, payload: Data) -> String {
        PendingEditFingerprint.of(Data(editKey.utf8)) + "-" + PendingEditFingerprint.of(payload) + ".json"
    }

    /// A stored file name is trusted as a path component only if it has exactly this shape (64 hex, "-", 64 hex, ".json").
    static func isValidPayloadFileName(_ name: String) -> Bool {
        let parts = name.dropLast(5).split(separator: "-", omittingEmptySubsequences: false)
        guard name.hasSuffix(".json"), parts.count == 2 else { return false }
        return parts.allSatisfy { $0.utf8.count == 64 && $0.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) } }
    }

    var conflictsDirectory: URL { directory.appendingPathComponent("Conflicts", isDirectory: true) }

    func payloadURL(for row: PendingEdit) -> URL? {
        guard Self.isValidPayloadFileName(row.payloadFile) else { return nil }
        return directory.appendingPathComponent(row.payloadFile)
    }

    /// The bytes a normal save would write for `state` + `historyObject` (see `SidecarStore.encodedData`).
    static func payload(state: EditState, historyObject: [String: Any]?) throws -> Data {
        try SidecarStore.encodedData(state, historyObject: historyObject)
    }

    /// Spools `payload` for `editKey`. The FIRST enqueue records `baseSidecarFingerprint` (what the sidecar on disk was when the
    /// offline editing began; `nil` = unknown); a later enqueue replaces the payload and keeps the original base and status, so
    /// continued editing never re-bases onto a sidecar it did not load. The new payload file is written (atomically) before the
    /// row points at it, and the file it replaces is deleted last.
    @discardableResult
    func enqueue(
        editKey: String, photoId: Int64?, payload: Data, baseSidecarFingerprint: String?, now: Date = Date()
    ) async throws -> PendingEdit {
        try await mutex.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fileName = Self.payloadFileName(forEditKey: editKey, payload: payload)
            try payload.write(to: directory.appendingPathComponent(fileName), options: .atomic)
            // Read the existing row and save the new one in ONE transaction.
            let (existing, row): (PendingEdit?, PendingEdit) = try await database.dbQueue.write { db in
                var row = PendingEdit(
                    editKey: editKey, photoId: photoId, payloadFile: fileName, baseSidecarFingerprint: baseSidecarFingerprint, updatedAt: now)
                let existing = try PendingEdit.fetchOne(db, key: editKey)
                if let existing {
                    row.baseSidecarFingerprint = existing.baseSidecarFingerprint
                    row.status = existing.status
                    row.statusDetail = existing.statusDetail
                    row.photoId = photoId ?? existing.photoId
                } else if baseSidecarFingerprint == nil {
                    row.baseSidecarFingerprint = FlushedBaseRegistry.shared.base(directory: directory, editKey: editKey)
                }
                try row.save(db)
                return (existing, row)
            }
            if let existing, existing.payloadFile != fileName, let old = payloadURL(for: existing) {
                try? FileManager.default.removeItem(at: old)
            }
            return row
        }
    }

    func payloadData(for row: PendingEdit) -> Data? {
        payloadURL(for: row).flatMap { try? Data(contentsOf: $0) }
    }

    func pendingEdit(forEditKey editKey: String) async throws -> PendingEdit? {
        try await database.pendingEdit(forKey: editKey)
    }

    func allPendingEdits() async throws -> [PendingEdit] {
        try await database.allPendingEdits()
    }

    enum Completion: Equatable, Sendable {
        /// The row (and its file) was the one this pass handled and is gone.
        case removed
        /// A newer edit replaced the row while this pass ran; it was left in place.
        case superseded
    }

    /// Called after `row`'s payload (`flushedBytes`) was written to the sidecar. If the row still names that same payload it is
    /// removed with its file. If a newer edit replaced it meanwhile, the newer row stays, its base becomes what is now on disk
    /// (what this pass wrote) and its status goes back to `queued`, so the next pass flushes it without a false conflict.
    func completeFlush(of row: PendingEdit, flushedBytes: Data) async throws -> Completion {
        try await mutex.withLock {
            let newBase = PendingEditFingerprint.of(flushedBytes)
            FlushedBaseRegistry.shared.record(directory: directory, editKey: row.editKey, fingerprint: newBase)
            let removed: Completion = try await database.dbQueue.write { db in
                guard let current = try PendingEdit.fetchOne(db, key: row.editKey) else { return .removed }
                if current.payloadFile == row.payloadFile {
                    _ = try PendingEdit.deleteOne(db, key: row.editKey)
                    return .removed
                }
                try db.execute(
                    sql: "UPDATE pending_edit SET baseSidecarFingerprint = ?, status = ?, statusDetail = NULL WHERE editKey = ?",
                    arguments: [newBase, PendingEditStatus.queued, row.editKey])
                return .superseded
            }
            if removed == .removed, let url = payloadURL(for: row) { try? FileManager.default.removeItem(at: url) }
            return removed
        }
    }

    /// Discards `row` (the user chose to keep the disk file) only if it is still the payload the caller saw; a newer edit stays.
    func discard(_ row: PendingEdit) async throws -> Completion {
        try await mutex.withLock {
            let removed: Completion = try await database.dbQueue.write { db in
                guard let current = try PendingEdit.fetchOne(db, key: row.editKey) else { return .removed }
                guard current.payloadFile == row.payloadFile else { return .superseded }
                _ = try PendingEdit.deleteOne(db, key: row.editKey)
                return .removed
            }
            if removed == .removed, let url = payloadURL(for: row) { try? FileManager.default.removeItem(at: url) }
            return removed
        }
    }

    /// Removes payload files in the spool folder that no row refers to (left by a crash between writing a file and saving its row,
    /// or by a failed delete) and are older than `grace` (so a file an in-flight enqueue just wrote is never touched). With a
    /// `quarantineDirectory` they are moved there instead of deleted. Only
    /// valid payload names at the top level are considered: `Conflicts/` and anything else is left alone. Returns the count.
    @discardableResult
    func cleanOrphans(grace: TimeInterval = 600, now: Date = Date(), quarantineDirectory: URL? = nil) async throws -> Int {
        try await mutex.withLock {
            let referenced = Set(try await database.allPendingEdits().map(\.payloadFile))
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])) ?? []
            var removed = 0
            for url in urls {
                let name = url.lastPathComponent
                guard Self.isValidPayloadFileName(name), !referenced.contains(name) else { continue }
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true, let modified = values?.contentModificationDate,
                      now.timeIntervalSince(modified) >= grace else { continue }
                if let quarantineDirectory {
                    // Moved, not deleted: a payload nothing refers to may still be the only copy of someone's offline edits (a catalog
                    // that lost its rows). `Quarantine/` is never read or cleaned by the spool.
                    try? FileManager.default.createDirectory(at: quarantineDirectory, withIntermediateDirectories: true)
                    let target = quarantineDirectory.appendingPathComponent(name)
                    // Copy first, remove the original only once the copy exists (this file's pin forbids a move call: a spool file never
                    // travels outside Application Support, and the safe order is spelled out here).
                    if (try? FileManager.default.copyItem(at: url, to: target)) != nil, (try? FileManager.default.removeItem(at: url)) != nil {
                        removed += 1
                    }
                } else if (try? FileManager.default.removeItem(at: url)) != nil {
                    removed += 1
                }
            }
            return removed
        }
    }

    /// Removes the row and its payload file unconditionally (for a caller that owns the decision, e.g. "discard everything").
    func remove(editKey: String) async throws {
        try await mutex.withLock {
            if let row = try await database.pendingEdit(forKey: editKey) {
                _ = try await database.deletePendingEdit(forKey: editKey)
                if let url = payloadURL(for: row) { try? FileManager.default.removeItem(at: url) }
            }
        }
    }
}

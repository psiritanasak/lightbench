import Foundation
import GRDB

/// What a catalog file looked like when it was inspected (read-only).
struct CatalogFileInfo: Equatable, Sendable {
    var photoCount: Int
    /// An older catalog that this build would migrate when opened (fine to restore: migrations run on the next launch).
    var needsMigration: Bool
}

/// Which backup a file is, from its name: `catalog-<yyyyMMdd-HHmmss>[-manual|-pre-migration|-before-restore|-damaged].sqlite`.
enum CatalogBackupKind: String, CaseIterable, Sendable {
    case automatic = ""
    /// Preferences ▸ Back Up Now: its own pool, so repeated manual backups can never push the daily or safety backups out.
    case manual = "-manual"
    /// Taken right before pending migrations run on the live file (a migration is the one thing that can change data in place).
    case preMigration = "-pre-migration"
    /// The catalog that a restore replaced.
    case beforeRestore = "-before-restore"
    /// An unreadable catalog a restore set aside instead of copying.
    case damaged = "-damaged"
}

/// What the launch-time restore step did; shown once after launch.
enum CatalogRestoreReport: Equatable, Sendable {
    case restored(photoCount: Int)
    /// The restore failed and the old catalog is still the live one (ids in it stay valid).
    case failed(String)
    /// The restore failed AND the live catalog is no longer the pre-restore one: either the set-aside catalog could not be put back (the app
    /// opens a fresh empty catalog) or the swap already happened before the install reported its error (the restored file is live). Either
    /// way anything keyed by the old catalog's ids (the Smart Previews wanted set) is stale. The message says which.
    case failedCatalogLost(String)

    /// True when the live catalog is no longer the one that was open before the restore step.
    var replacedLiveCatalog: Bool {
        switch self {
        case .restored, .failedCatalogLost: return true
        case .failed: return false
        }
    }

    var message: String {
        switch self {
        case .restored(let count): return "Catalog restored from backup (\(count) photo\(count == 1 ? "" : "s")). Your previous catalog was kept in the Backups folder."
        case .failed(let reason), .failedCatalogLost(let reason): return "The catalog restore didn't complete: \(reason)"
        }
    }
}

extension CatalogRestoreReport {
    static let feedbackTitle = "Catalog Backup"

    /// A restore that finished is a `.notice` (the previous catalog's whereabouts must be read); one that did not is an `.error`.
    var feedback: Feedback {
        switch self {
        case .restored: return .notice(Self.feedbackTitle, message)
        case .failed, .failedCatalogLost: return .error(Self.feedbackTitle, message)
        }
    }
}

/// Hands the launch-time restore result from `CatalogDatabase.init()` (a detached task) to `CatalogModel`, which shows it.
final class CatalogRestoreReportStore: @unchecked Sendable {
    static let shared = CatalogRestoreReportStore()
    private let lock = NSLock()
    private var report: CatalogRestoreReport?

    func set(_ new: CatalogRestoreReport) { lock.lock(); report = new; lock.unlock() }
    func take() -> CatalogRestoreReport? { lock.lock(); defer { lock.unlock() }; let taken = report; report = nil; return taken }
}

extension CatalogDatabaseError: LocalizedError {
    var errorDescription: String? { message }
}

/// Catalog backups (IMPROVEMENTS.md / docs/RELEASE.md): the catalog holds ratings, flags, labels, keywords, collections, smart collections,
/// presets, faces and the rename log — but NOT edits (those live in `.photoapp.json` sidecars next to the photos) and NOT folder permissions
/// (security-scoped bookmarks live in UserDefaults). A backup therefore restores fully on the SAME Mac; on a new Mac the folders must be
/// imported / granted again.
///
/// Every copy goes through SQLite's online backup API (`DatabaseQueue.backup`), never `FileManager` on the live file, built in a scratch
/// location first, validated, and only then published — so a half-written or damaged file can never be mistaken for a backup.
extension CatalogDatabase {
    static let backupsFolderName = "Backups"
    static let pendingRestoreFileName = "catalog.restore-pending.sqlite"
    /// An automatic backup is skipped when any backup is newer than this.
    static let automaticBackupInterval: TimeInterval = 20 * 3600
    static let defaultBackupsToKeep = 5

    static func backupsDirectory(in catalogDirectory: URL) -> URL {
        catalogDirectory.appendingPathComponent(backupsFolderName, isDirectory: true)
    }

    // MARK: Naming

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    static func backupFileName(_ kind: CatalogBackupKind, at date: Date) -> String {
        "catalog-\(stampFormatter.string(from: date))\(kind.rawValue).sqlite"
    }

    /// The kind and timestamp encoded in a backup file name, or nil if it is not one of ours.
    static func parseBackupFileName(_ name: String) -> (kind: CatalogBackupKind, stamp: String)? {
        guard name.hasPrefix("catalog-"), name.hasSuffix(".sqlite") else { return nil }
        let body = String(name.dropFirst("catalog-".count).dropLast(".sqlite".count))
        for kind in CatalogBackupKind.allCases where kind != .automatic && body.hasSuffix(kind.rawValue) {
            let stamp = String(body.dropLast(kind.rawValue.count))
            return stampFormatter.date(from: stamp) == nil ? nil : (kind, stamp)
        }
        return stampFormatter.date(from: body) == nil ? nil : (.automatic, body)
    }

    // MARK: Inspect

    /// Opens `url` read-only and checks it is a healthy catalog this build can use: SQLite integrity, a `photo` table, and no migrations
    /// from a NEWER build (GRDB would otherwise open such a file and ignore the unknown ones).
    static func inspectCatalogFile(at url: URL) throws -> CatalogFileInfo {
        var configuration = Configuration()
        configuration.readonly = true
        do {
            let queue = try DatabaseQueue(path: url.path, configuration: configuration)
            return try queue.read { db in
                guard try db.tableExists("photo") else {
                    throw CatalogDatabaseError(message: "That file isn't a Lightbench catalog.")
                }
                guard try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"] else {
                    throw CatalogDatabaseError(message: "That catalog file is damaged.")
                }
                let migrator = makeMigrator()
                if try migrator.hasBeenSuperseded(db) {
                    throw CatalogDatabaseError(message: newerVersionMessage)
                }
                let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo") ?? 0
                return CatalogFileInfo(photoCount: count, needsMigration: !(try migrator.hasCompletedMigrations(db)))
            }
        } catch let error as CatalogDatabaseError {
            throw error
        } catch {
            throw CatalogDatabaseError(message: "That file isn't a readable Lightbench catalog.")
        }
    }

    static let newerVersionMessage = "This catalog was made by a newer version of Lightbench and can't be opened by this one. Update the app, or restore an older backup."

    // MARK: Snapshot

    /// Copies `source` to `destination` through the SQLite backup API: scratch file → validate → publish. The scratch file lives in `scratch`
    /// (the app's own temp directory by default), NOT beside `destination`: a sandboxed save panel only grants the one chosen file. If
    /// `destination` exists it is replaced, but only once the new copy is complete (a failed copy restores the old file where the file system allows).
    @discardableResult
    static func snapshot(from source: DatabaseQueue, to destination: URL, scratch: URL = FileManager.default.temporaryDirectory,
                         replace: (URL, URL) throws -> Void = defaultReplace) throws -> CatalogFileInfo {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        let partial = scratch.appendingPathComponent("catalog-backup-\(UUID().uuidString).partial")
        defer { try? fileManager.removeItem(at: partial) }
        do {
            let target = try DatabaseQueue(path: partial.path)
            try source.backup(to: target)
        }
        let info = try inspectCatalogFile(at: partial)
        try publish(partial, as: destination, scratch: scratch, replace: replace)
        return info
    }

    /// The atomic swap `publish` tries first (a seam so the fallback can be tested).
    static let defaultReplace: @Sendable (URL, URL) throws -> Void = { destination, partial in
        _ = try FileManager.default.replaceItemAt(destination, withItemAt: partial)
    }

    /// Puts `partial` at `destination`. An existing destination is never deleted before the new copy is complete: if the atomic swap is not
    /// available (a sandboxed save panel may not allow its temporary file) the old file is moved aside, the copy is made, and on failure the
    /// partial copy is removed and the old file moved back.
    private static func publish(_ partial: URL, as destination: URL, scratch: URL, replace: (URL, URL) throws -> Void) throws {
        let fileManager = FileManager.default
        var aside: URL?
        if fileManager.fileExists(atPath: destination.path) {
            do {
                try replace(destination, partial)
                return
            } catch {
                let held = scratch.appendingPathComponent("catalog-backup-previous-\(UUID().uuidString)")
                try fileManager.moveItem(at: destination, to: held)
                aside = held
            }
        }
        do {
            try fileManager.copyItem(at: partial, to: destination)
            if let aside { try? fileManager.removeItem(at: aside) }
        } catch {
            try? fileManager.removeItem(at: destination)
            if let aside { try? fileManager.moveItem(at: aside, to: destination) }
            throw error
        }
    }

    /// A consistent snapshot of THIS catalog while the app keeps running (other writes wait on the queue).
    func backUp(to destination: URL) async throws -> CatalogFileInfo {
        try await Task.detached { try Self.snapshot(from: self.dbQueue, to: destination) }.value
    }

    /// A backup straight into the Backups folder (Preferences ▸ Back Up Now): no panel, kind `.manual`, then ONLY the manual pool is pruned to
    /// `keepNewest` (daily and safety backups are never touched by it), and the file just written is never the one removed. Two clicks within
    /// one second write the same name; the later copy replaces the earlier (same content).
    func backUpIntoBackupsFolder(_ directory: URL, now: Date = Date(), keepNewest: Int, skipPrune: Bool = false) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(Self.backupFileName(.manual, at: now))
        try await backUp(to: destination)
        // `backUp` validated the file it just published, so it needs no second integrity_check.
        Self.pruneBackups(in: directory, keepNewest: keepNewest, kinds: [.manual], protecting: destination.lastPathComponent, skipPrune: skipPrune,
                          knownValid: destination)
        return destination
    }

    // MARK: Pruning

    /// Keeps the newest `keepNewest` backups of each kind in `kinds` (newest by the timestamp in the file name) and deletes the rest. The safety
    /// kinds (`-pre-migration`, `-before-restore`, `-damaged`) keep at least `safetyKeepAtLeast`, so a small "keep" preference cannot thin out
    /// the copies that exist to undo a migration or a restore. `protecting` names a file that is never removed. Files that are not ours are
    /// never touched. The newest backup of a `protectedBackupKinds` kind (daily, manual, pre-migration only) that passes `inspectCatalogFile`
    /// (`latestValidBackup`) is ALSO never removed, whatever the keep count: it may be the only copy that can restore a damaged catalog. The
    /// `-before-restore` and `-damaged` copies take no part in that protection: they are not backups to restore from. `skipPrune` (the caller
    /// passes true while the live catalog is not known to be healthy) makes the call a no-op. `knownValid` is a file the caller has just validated (the
    /// snapshot it wrote): it is accepted without another integrity check.
    @discardableResult
    static func pruneBackups(in directory: URL, keepNewest: Int, kinds: Set<CatalogBackupKind> = Set(CatalogBackupKind.allCases),
                             safetyKeepAtLeast: Int = 1, protecting: String? = nil, skipPrune: Bool = false,
                             knownValid: URL? = nil) -> [String] {
        if skipPrune { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let lastValid = latestValidBackup(in: directory, knownValid: knownValid)?.lastPathComponent
        var removed: [String] = []
        for kind in CatalogBackupKind.allCases where kinds.contains(kind) {
            let isSafetyKind = kind == .preMigration || kind == .beforeRestore || kind == .damaged
            let keep = max(1, isSafetyKind ? max(keepNewest, safetyKeepAtLeast) : keepNewest)
            let ours = names.compactMap { name -> (String, String)? in
                guard let parsed = parseBackupFileName(name), parsed.kind == kind else { return nil }
                return (name, parsed.stamp)
            }.sorted { $0.1 > $1.1 }
            for (name, _) in ours.dropFirst(keep) where name != protecting && name != lastValid {
                if (try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))) != nil { removed.append(name) }
            }
        }
        return removed
    }

    /// The kinds whose newest valid file is protected from pruning and offered by `latestValidBackup`: a backup the user (or the launch
    /// routine) took on purpose. `-before-restore` and `-damaged` are leftovers of a restore, not backups to fall back on.
    static let protectedBackupKinds: Set<CatalogBackupKind> = [.automatic, .manual, .preMigration]

    /// The newest backup file of a `protectedBackupKinds` kind in `directory` (by the timestamp in its name, ties broken by name) that passes
    /// `inspectCatalogFile`, or nil. `knownValid` (a file the caller has just validated) is accepted without inspecting it again.
    static func latestValidBackup(in directory: URL, knownValid: URL? = nil) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let ours = names.compactMap { name -> (String, String)? in
            guard let parsed = parseBackupFileName(name), protectedBackupKinds.contains(parsed.kind) else { return nil }
            return (name, parsed.stamp)
        }.sorted { ($0.1, $0.0) > ($1.1, $1.0) }
        for (name, _) in ours {
            let url = directory.appendingPathComponent(name)
            if let knownValid, knownValid.lastPathComponent == name, knownValid.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL {
                return url
            }
            if (try? inspectCatalogFile(at: url)) != nil { return url }
        }
        return nil
    }

    // MARK: Launch

    /// A crash mid-write leaves a "hot" `-journal` next to the catalog. A READ-ONLY open cannot roll it back (it fails with
    /// SQLITE_READONLY_ROLLBACK), and treating the file without its journal as the catalog reads a half-written database. So before anything
    /// is copied, open the file read-write once WITHOUT migrating: SQLite rolls the journal back, nothing else is written.
    static func rollBackHotJournalIfAny(at catalogURL: URL) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: catalogURL.path),
              fileManager.fileExists(atPath: catalogURL.path + "-journal") else { return }
        if let queue = try? DatabaseQueue(path: catalogURL.path) {
            _ = try? queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sqlite_master") }
        }
    }

    /// Takes the launch-time backup BEFORE the catalog is opened with migrations: always when migrations are pending (kind `preMigration`),
    /// otherwise when no backup is newer than `automaticBackupInterval`. Best effort: it never blocks or fails a launch, and a catalog that
    /// cannot even be read is not copied (that would only duplicate the damage).
    static func launchBackup(catalogURL: URL, now: Date = Date(), keepNewest: Int = defaultBackupsToKeep) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: catalogURL.path) else { return }
        let directory = backupsDirectory(in: catalogURL.deletingLastPathComponent())
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            rollBackHotJournalIfAny(at: catalogURL)
            var configuration = Configuration()
            configuration.readonly = true
            let source = try DatabaseQueue(path: catalogURL.path, configuration: configuration)
            let pending = try source.read { try !makeMigrator().hasCompletedMigrations($0) }
            let kind: CatalogBackupKind
            if pending {
                kind = .preMigration
            } else {
                let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
                let newest = names.compactMap { parseBackupFileName($0) }.compactMap { stampFormatter.date(from: $0.stamp) }.filter { $0 <= now }.max()
                // A backup stamped in the future (clock or time zone change) must not suppress backups until that date.
                if let newest, now.timeIntervalSince(newest) < automaticBackupInterval { return }
                kind = .automatic
            }
            let written = directory.appendingPathComponent(backupFileName(kind, at: now))
            try snapshot(from: source, to: written)
            // `snapshot` validated `written`: do not run a second integrity_check on it while pruning.
            pruneBackups(in: directory, keepNewest: keepNewest, safetyKeepAtLeast: defaultBackupsToKeep, knownValid: written)
        } catch {
            // Deliberately silent: see above.
        }
    }

    // MARK: Restore

    /// Validates `backupURL` and stages a copy next to the catalog for the NEXT launch to swap in (the running app holds the catalog open and
    /// every model caches its rows, so a live swap is not safe). Returns what was found in the backup.
    @discardableResult
    static func stageRestore(from backupURL: URL, into catalogDirectory: URL) throws -> CatalogFileInfo {
        _ = try inspectCatalogFile(at: backupURL)
        var configuration = Configuration()
        configuration.readonly = true
        let source = try DatabaseQueue(path: backupURL.path, configuration: configuration)
        return try snapshot(from: source, to: catalogDirectory.appendingPathComponent(pendingRestoreFileName))
    }

    /// A cheap identity of a file (device, inode, size, modification time), used to tell whether the file at a path is still the same one
    /// after a swap that reported an error. `nil` when the file does not exist.
    struct FileIdentity: Equatable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    static func fileIdentity(at url: URL) -> FileIdentity? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
                            modifiedSeconds: Int(info.st_mtimespec.tv_sec), modifiedNanoseconds: Int(info.st_mtimespec.tv_nsec))
    }

    /// Puts the staged file in place of the catalog (a seam so a failing swap can be tested).
    static let defaultInstall: @Sendable (URL, URL) throws -> Void = { staged, catalog in
        if FileManager.default.fileExists(atPath: catalog.path) {
            _ = try FileManager.default.replaceItemAt(catalog, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: catalog)
        }
    }

    /// At launch, BEFORE the catalog is opened: if a restore is staged, set the current catalog aside (a normal `-before-restore` backup, or
    /// `-damaged` if it cannot be copied) and swap the staged file in. Any failure leaves the current catalog in place and discards the stage, unless the install swapped before it failed (see the identity check below).
    @discardableResult
    static func applyPendingRestore(in catalogDirectory: URL, now: Date = Date(),
                                    install: (_ staged: URL, _ catalog: URL) throws -> Void = defaultInstall) -> CatalogRestoreReport? {
        let fileManager = FileManager.default
        let staging = catalogDirectory.appendingPathComponent(pendingRestoreFileName)
        guard fileManager.fileExists(atPath: staging.path) else { return nil }
        let catalogURL = catalogDirectory.appendingPathComponent("catalog.sqlite")
        let journalURL = URL(fileURLWithPath: catalogURL.path + "-journal")
        var setAside: URL?
        var journalAside: URL?
        // Decided from what is on disk afterwards: a catalog that existed before and is gone now is lost, however the swap failed.
        let hadCatalog = fileManager.fileExists(atPath: catalogURL.path)
        // `replaceItemAt` can throw AFTER it swapped the files. A set-aside catalog that is moved back keeps its identity (same volume).
        let identityBefore = fileIdentity(at: catalogURL)
        do {
            let info = try inspectCatalogFile(at: staging)
            if fileManager.fileExists(atPath: catalogURL.path) {
                let directory = backupsDirectory(in: catalogDirectory)
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                do {
                    // The live file is never opened read-write here (rolling a hot journal back INTO a possibly damaged catalog writes to it):
                    // the backup is taken from a private copy, with its journal, and the copy's journal is the one rolled back.
                    let probe = fileManager.temporaryDirectory.appendingPathComponent("catalog-restore-\(UUID().uuidString)", isDirectory: true)
                    try fileManager.createDirectory(at: probe, withIntermediateDirectories: true)
                    defer { try? fileManager.removeItem(at: probe) }
                    let copy = probe.appendingPathComponent("catalog.sqlite")
                    try fileManager.copyItem(at: catalogURL, to: copy)
                    if fileManager.fileExists(atPath: journalURL.path) { try fileManager.copyItem(atPath: journalURL.path, toPath: copy.path + "-journal") }
                    rollBackHotJournalIfAny(at: copy)
                    var configuration = Configuration()
                    configuration.readonly = true
                    let current = try DatabaseQueue(path: copy.path, configuration: configuration)
                    try snapshot(from: current, to: directory.appendingPathComponent(backupFileName(.beforeRestore, at: now)))
                } catch {
                    // Unreadable current catalog (probably why the user is restoring): set it aside whole (with its journal, unrolled) instead of losing it.
                    let damaged = directory.appendingPathComponent(backupFileName(.damaged, at: now))
                    // The journal goes first, under a name that is NOT `<database>-journal` (so SQLite can never treat it as a hot journal of
                    // any file): a power loss between the two moves leaves the catalog without its journal, never the journal alone.
                    if fileManager.fileExists(atPath: journalURL.path) {
                        let aside = URL(fileURLWithPath: damaged.path + ".old.journal")
                        try fileManager.moveItem(at: journalURL, to: aside)
                        journalAside = aside
                    }
                    try fileManager.moveItem(at: catalogURL, to: damaged)
                    setAside = damaged
                }
                // A readable catalog's old journal (it was rolled back on a COPY above) must not stay beside the file that gets replaced: a
                // stale hot journal beside the restored catalog would roll old pages into it. Move it out BEFORE the swap.
                if journalAside == nil, fileManager.fileExists(atPath: journalURL.path) {
                    let aside = directory.appendingPathComponent(backupFileName(.beforeRestore, at: now) + ".old.journal")
                    try fileManager.moveItem(at: journalURL, to: aside)
                    journalAside = aside
                }
            }
            try install(staging, catalogURL)
            return .restored(photoCount: info.photoCount)
        } catch {
            try? fileManager.removeItem(at: staging)
            var restoredOriginal = true
            if let setAside, !fileManager.fileExists(atPath: catalogURL.path) {
                // The catalog was moved aside but the swap failed: put it back so the next launch finds it.
                do {
                    try fileManager.moveItem(at: setAside, to: catalogURL)
                } catch { restoredOriginal = false }
            }
            // Only reachable through the seam when something already sits at catalogURL after a set-aside: defaultInstall's
            // same-directory moveItem cannot leave a foreign file there, so that case is not treated as lost (a swap that happened and then threw is handled separately by the identity check below).
            let lost = hadCatalog && !fileManager.fileExists(atPath: catalogURL.path)
            // The install reported an error but the file at the catalog path is no longer the pre-restore one: the swap happened, the restored
            // catalog is live. Nothing is moved back beside it (the old journal would be rolled into it), and the report must not say "not changed".
            let swapped = !lost && restoredOriginal && identityBefore != nil && fileIdentity(at: catalogURL) != identityBefore
            // An old journal is never moved back beside a catalog that is gone or was replaced.
            if restoredOriginal, !lost, !swapped, let journalAside, fileManager.fileExists(atPath: journalAside.path), !fileManager.fileExists(atPath: journalURL.path) {
                // The journal belongs to the catalog that is back in place.
                try? fileManager.moveItem(at: journalAside, to: journalURL)
            }
            let reason = (error as? CatalogDatabaseError)?.message ?? error.localizedDescription
            let base = reason.hasSuffix(".") ? reason : reason + "."
            if swapped {
                return .failedCatalogLost(base + " The restore may have been partly applied, so the restored catalog may be the one now in use. Your previous catalog is in the Backups folder.")
            }
            let text = base + (!lost && restoredOriginal ? " Your current catalog was not changed." : " Your previous catalog is in the Backups folder.")
            return (lost || !restoredOriginal) ? .failedCatalogLost(text) : .failed(text)
        }
    }
}

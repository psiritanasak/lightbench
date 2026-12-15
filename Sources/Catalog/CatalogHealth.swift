import Foundation
import GRDB

/// How badly a catalog file is damaged, from the check's own message lines (see `CatalogHealth.classify`).
enum CatalogDamageKind: String, Equatable, Sendable {
    /// Only index b-trees disagree with their tables; every table row is intact and `REINDEX` can rebuild the indexes.
    case indexOnly
    /// Table / overflow / freelist pages are damaged: rows may be lost, and only a salvage or a backup helps. Also the conservative
    /// answer for any message line the classifier does not recognise.
    case data
    /// The file cannot be opened as a database at all (garbage header, not SQLite, cannot open).
    case unreadable
    /// The bytes are fine but rows reference parents that do not exist (`PRAGMA foreign_key_check`). Logical inconsistency, not byte damage,
    /// so it is its own kind: a `REINDEX` does not fix it and a salvage would drop the orphans, but "restore a backup" is not warranted by
    /// it alone either.
    case orphanedRows
    /// A hot rollback journal sits next to the file. A read-only checker cannot roll it back (and must not modify anything), so the file
    /// cannot be judged yet; opening it read-write (`CatalogDatabase.rollBackHotJournalIfAny`) resolves it, then check again.
    case hotJournal
}

enum CatalogHealthResult: Equatable, Sendable {
    case healthy
    /// `messages` is capped (`CatalogHealth.messageCap` lines, then one "... and N more" line).
    case damaged(messages: [String], kind: CatalogDamageKind)
    /// The check itself could not run (database busy / locked while the app writes, I/O or permission error, out of memory, ...). This says
    /// NOTHING about the file: it is neither healthy nor damaged, and must never be shown as damage. Try again later.
    case couldNotCheck(reason: String)
}

/// Integrity check of a catalog FILE through its own SEPARATE read-only connection (never the live `DatabaseQueue`). It never writes:
/// no repair, no journal rollback (a hot journal is reported as `.hotJournal`), no new `-journal`/`-wal` file.
enum CatalogHealth {
    static let messageCap = 20
    /// Prefix of the lines made from `PRAGMA foreign_key_check` rows (so the pure classifier can tell them apart).
    static let foreignKeyPrefix = "foreign key violation:"

    /// Shown for a file that opens as SQLite (or is empty) but has no `photo` table: a zero-byte file or some other database.
    static let noCatalogTablesMessage = "This file has no catalog tables (photo): it is empty, or it is not a Lightbench catalog."

    /// The hot-journal result depends on GRDB's open probe (`SELECT * FROM sqlite_master LIMIT 1`) throwing READONLY_ROLLBACK before
    /// `tableExists` runs: the probe is what trips over the journal, and `check` never reads past a thrown open error.
    ///
    /// `PRAGMA quick_check` (default: no index-vs-table cross-check) or, `thorough`, `PRAGMA integrity_check`; both followed by
    /// `PRAGMA foreign_key_check`. A file without a `photo` table is reported as `.unreadable` (an empty file or a non-catalog database would
    /// otherwise pass every pragma). Only CORRUPT / NOTADB errors (and a missing or non-file path) count as damage: any other error is
    /// `.couldNotCheck`.
    static func check(atPath path: String, thorough: Bool = false, duringCheck: (() -> Void)? = nil) -> CatalogHealthResult {
        var configuration = Configuration()
        configuration.readonly = true
        let fileManager = FileManager.default
        do {
            let queue = try DatabaseQueue(path: path, configuration: configuration)
            return try examine(queue, thorough: thorough, duringCheck: duringCheck)
        } catch {
            return result(for: error, path: pathState(of: path), journalExists: fileManager.fileExists(atPath: path + "-journal"))
        }
    }

    /// The same check run THROUGH the app's own open queue (`CatalogDatabase.dbQueue`), for use while the catalog is open. A second
    /// read-only connection on the live file holds a shared lock for the whole check, and the app's own queue has no busy timeout, so every
    /// app write would fail at once with SQLITE_BUSY meanwhile; through the app's queue a write simply waits its turn. Same pragmas, same
    /// classification (`examine` / `classify` / `outcome`). The path-based `check(atPath:)` is for a catalog that is not open.
    static func check(using queue: DatabaseQueue, thorough: Bool = false, duringCheck: (() -> Void)? = nil) -> CatalogHealthResult {
        do {
            return try examine(queue, thorough: thorough, duringCheck: duringCheck)
        } catch {
            return result(for: error, path: .file, journalExists: false)
        }
    }

    /// Shared body of both checks. `duringCheck` is a test hook called once inside the read transaction, after the first pragma.
    private static func examine(_ queue: DatabaseQueue, thorough: Bool, duringCheck: (() -> Void)?) throws -> CatalogHealthResult {
        var lines: [String] = []
        let hasCatalog = try queue.read { db -> Bool in
            guard try db.tableExists("photo") else { return false }
            let pragma = thorough ? "integrity_check" : "quick_check"
            let rows = try String.fetchAll(db, sql: "PRAGMA \(pragma)")
            duringCheck?()
            if rows != ["ok"] { lines += rows }
            if lines.isEmpty {
                let rows = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
                for row in rows {
                    let table: String = row[0]
                    let rowid: Int64? = row[1]
                    let parent: String = row[2]
                    lines.append("\(foreignKeyPrefix) table \(table) row \(rowid.map(String.init) ?? "?") references missing \(parent)")
                }
            }
            return true
        }
        if !hasCatalog { return .damaged(messages: [noCatalogTablesMessage], kind: .unreadable) }
        if lines.isEmpty { return .healthy }
        return .damaged(messages: capped(lines), kind: classify(lines))
    }

    private static func result(for error: Error, path: PathState, journalExists: Bool) -> CatalogHealthResult {
        switch outcome(for: error, path: path, journalExists: journalExists) {
        case .hotJournal:
            return .damaged(messages: ["A hot rollback journal is waiting to be rolled back."], kind: .hotJournal)
        case .damaged(let kind):
            return .damaged(messages: capped(["\(error)"]), kind: kind)
        case .couldNotCheck:
            return .couldNotCheck(reason: "\(error)")
        }
    }

    /// PURE: what a thrown error means. Decided ONLY by result codes: primary CORRUPT -> data, NOTADB -> unreadable, CANTOPEN on a path that
    /// is missing or is a directory -> unreadable, READONLY with a `-journal` beside the file -> hot journal. Everything else (BUSY, LOCKED,
    /// IOERR, NOMEM, PERM, READONLY without a journal, CANTOPEN on an existing file such as a permission problem, non-database errors) says
    /// nothing about the file: `.couldNotCheck`.
    enum ErrorMeaning: Equatable {
        case hotJournal
        case damaged(CatalogDamageKind)
        case couldNotCheck
    }

    /// What `lstat` says about the catalog path. `.cannotLook` (EACCES: a parent folder that cannot be entered, or any other failure) is NOT
    /// `.missing`: the file may be perfectly healthy, we just cannot see it. Only ENOENT / ENOTDIR count as missing.
    enum PathState: Equatable {
        case file
        case directory
        case missing
        case cannotLook
    }

    static func pathState(of path: String) -> PathState {
        var info = stat()
        if lstat(path, &info) == 0 {
            return (info.st_mode & S_IFMT) == S_IFDIR ? .directory : .file
        }
        return (errno == ENOENT || errno == ENOTDIR) ? .missing : .cannotLook
    }

    static func outcome(for error: Error, path: PathState, journalExists: Bool) -> ErrorMeaning {
        guard let db = error as? DatabaseError else { return .couldNotCheck }
        switch db.extendedResultCode.primaryResultCode {
        case .SQLITE_CORRUPT: return .damaged(.data)
        case .SQLITE_NOTADB: return .damaged(.unreadable)
        case .SQLITE_CANTOPEN: return (path == .missing || path == .directory) ? .damaged(.unreadable) : .couldNotCheck
        case .SQLITE_READONLY: return journalExists ? .hotJournal : .couldNotCheck
        default: return .couldNotCheck
        }
    }

    static func capped(_ lines: [String]) -> [String] {
        guard lines.count > messageCap else { return lines }
        return Array(lines.prefix(messageCap)) + ["... and \(lines.count - messageCap) more"]
    }

    /// PURE: the kind for a list of check message lines. Precedence: unreadable > data > indexOnly > orphanedRows (the worst thing found wins);
    /// an unrecognised line counts as `.data` (never understate damage). Index lines are the ones SQLite writes for an index that disagrees
    /// with its table: lines starting "wrong # of entries in index", "non-unique entry in index", or "row N missing from index". Any other
    /// line (for example "Tree N page M ..." or "Page N: ...") is `.data`.
    static func classify(_ lines: [String]) -> CatalogDamageKind {
        var rank = -1
        var kind = CatalogDamageKind.data
        func note(_ k: CatalogDamageKind, _ r: Int) { if r > rank { rank = r; kind = k } }
        for line in lines {
            let text = line.lowercased()
            if text.hasPrefix(foreignKeyPrefix) {
                note(.orphanedRows, 0)
            } else if text.hasPrefix("wrong # of entries in index") || text.hasPrefix("non-unique entry in index")
                        || (text.hasPrefix("row ") && text.contains("missing from index")) {
                note(.indexOnly, 1)
            } else if text.contains("not a database") || text.contains("cannot open") || text.contains("unable to open") {
                note(.unreadable, 3)
            } else {
                note(.data, 2)
            }
        }
        return kind
    }
}

/// PURE: does this error mean the database FILE is damaged? Decided ONLY by SQLite result codes: primary CORRUPT (11) or NOTADB (26),
/// extended codes included. Message text is never consulted (a `json_extract` on bad JSON says "malformed JSON" with a plain ERROR code), and
/// an error that is not a GRDB `DatabaseError` is never corruption. Constraint, busy/locked, disk-full and read-only errors are not.
enum CatalogErrorClassifier {
    static func isCorruption(_ error: Error) -> Bool {
        guard let db = error as? DatabaseError else { return false }
        switch db.extendedResultCode.primaryResultCode {
        case .SQLITE_CORRUPT, .SQLITE_NOTADB: return true
        default: return false
        }
    }
}

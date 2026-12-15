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
}

/// Integrity check of a catalog FILE through its own SEPARATE read-only connection (never the live `DatabaseQueue`). It never writes:
/// no repair, no journal rollback (a hot journal is reported as `.hotJournal`), no new `-journal`/`-wal` file.
enum CatalogHealth {
    static let messageCap = 20
    /// Prefix of the lines made from `PRAGMA foreign_key_check` rows (so the pure classifier can tell them apart).
    static let foreignKeyPrefix = "foreign key violation:"

    /// `PRAGMA quick_check` (default: no index-vs-table cross-check) or, `thorough`, `PRAGMA integrity_check`; both followed by
    /// `PRAGMA foreign_key_check`.
    static func check(atPath path: String, thorough: Bool = false) -> CatalogHealthResult {
        var lines: [String] = []
        var configuration = Configuration()
        configuration.readonly = true
        let journal = path + "-journal"
        do {
            let queue = try DatabaseQueue(path: path, configuration: configuration)
            try queue.read { db in
                let pragma = thorough ? "integrity_check" : "quick_check"
                let rows = try String.fetchAll(db, sql: "PRAGMA \(pragma)")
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
            }
        } catch {
            if FileManager.default.fileExists(atPath: journal), isReadOnlyRollback(error) {
                return .damaged(messages: ["A hot rollback journal is waiting to be rolled back."], kind: .hotJournal)
            }
            return .damaged(messages: capped(["\(error)"]), kind: classify(errorMessage: "\(error)", error: error))
        }
        if lines.isEmpty { return .healthy }
        return .damaged(messages: capped(lines), kind: classify(lines))
    }

    private static func isReadOnlyRollback(_ error: Error) -> Bool {
        guard let error = error as? DatabaseError else { return false }
        return error.extendedResultCode == .SQLITE_READONLY_ROLLBACK || error.resultCode == .SQLITE_READONLY
    }

    static func capped(_ lines: [String]) -> [String] {
        guard lines.count > messageCap else { return lines }
        return Array(lines.prefix(messageCap)) + ["... and \(lines.count - messageCap) more"]
    }

    /// An error thrown while opening / reading (rather than check rows): not-a-database and cannot-open are `.unreadable`, other corruption `.data`.
    private static func classify(errorMessage: String, error: Error) -> CatalogDamageKind {
        let text = errorMessage.lowercased()
        if let db = error as? DatabaseError, db.resultCode == .SQLITE_NOTADB || db.resultCode == .SQLITE_CANTOPEN { return .unreadable }
        if text.contains("not a database") || text.contains("cannot open") || text.contains("unable to open") { return .unreadable }
        return .data
    }

    /// PURE: the kind for a list of check message lines. Precedence: unreadable > data > indexOnly > orphanedRows (the worst thing found wins);
    /// an unrecognised line counts as `.data` (never understate damage). Index lines are the ones SQLite writes for an index that disagrees
    /// with its table: "wrong # of entries in index X", "row N missing from index X", "non-unique entry in index X" (also seen in integrity_check as
    /// "row N missing from index" under a "Tree N page M" heading is NOT used: the heading form is `data`).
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

/// PURE: does this error mean the database FILE is damaged (as opposed to a constraint, busy/locked, disk-full or read-only error)?
enum CatalogErrorClassifier {
    static func isCorruption(_ error: Error) -> Bool {
        if let db = error as? DatabaseError {
            switch db.extendedResultCode.primaryResultCode {
            case .SQLITE_CORRUPT, .SQLITE_NOTADB: return true
            default: break
            }
            if db.resultCode == .SQLITE_CORRUPT || db.resultCode == .SQLITE_NOTADB { return true }
            let text = (db.message ?? "").lowercased()
            return text.contains("malformed") || text.contains("not a database")
        }
        let text = "\(error)".lowercased()
        return text.contains("malformed") || text.contains("not a database")
    }
}

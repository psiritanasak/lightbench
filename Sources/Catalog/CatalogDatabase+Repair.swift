import Foundation
import GRDB

// MARK: - Results

/// What a quick repair did to a copy of the damaged catalog.
struct RepairedCatalog: Equatable, Sendable {
    /// A validated catalog (integrity ok, not from a newer build) in the caller's scratch directory. The caller stages it
    /// (`CatalogRepair.stageRepaired`) or deletes it.
    var url: URL
    var photoCount: Int
    /// What was done, in order, in plain words (for the report).
    var steps: [String]
}

enum RepairOutcome: Equatable, Sendable {
    case repaired(RepairedCatalog)
    /// The index-rebuild route cannot recover this file (the damage is in table data, or the file cannot even be copied): fall back to salvage.
    case notApplicable(String)
}

/// How much of one table made it into the new catalog.
struct SalvageTableReport: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        /// Every row that is there was copied (also: an empty table).
        case full
        /// Some rows were copied, the rest were unreadable (or rejected by the new schema).
        case partial
        /// Nothing could be read from a table that has (or may have) rows.
        case unreadable
        /// The damaged file has no such table (an older schema): nothing to copy, nothing lost.
        case notInSource
    }

    var name: String
    var kept: Int
    /// Rows known to be lost: `total - kept` when the damaged table's row count could be read, otherwise nil ("unknown").
    var lost: Int?
    var status: Status
    /// Plain-words detail, e.g. columns the damaged file did not have.
    var note: String?
}

struct SalvageReport: Equatable, Sendable {
    var perTable: [SalvageTableReport]
    /// Rows deleted from the new catalog because the row they point to was not recovered.
    var orphansRemoved: Int
    var photoCount: Int
    /// One line per kind of user-authored data (ratings and flags live on `photo`).
    var userAuthoredSummary: [String]

    /// "14 of 15 tables fully recovered; photos 212 of 230; people: unreadable"
    var summaryText: String {
        SalvageReport.summaryText(perTable: perTable, orphansRemoved: orphansRemoved)
    }

    static func displayName(of table: String) -> String {
        userAuthored.first { $0.tables.contains(table) }?.label ?? table.replacingOccurrences(of: "_", with: " ")
    }

    /// What the user typed or chose (as opposed to caches and scan results that are rebuilt). Ratings, flags, labels and virtual copies
    /// are columns / rows of `photo`.
    static let userAuthored: [(label: String, tables: [String])] = [
        ("photos, ratings, flags, labels and virtual copies", ["photo"]),
        ("keywords", ["keyword", "photo_keyword"]),
        ("collections", ["collection", "collection_photo"]),
        ("smart collections", ["smart_collection"]),
        ("presets", ["preset"]),
        ("people", ["person", "face", "face_exclusion"]),
        ("stacks", ["photo_stack", "photo_stack_member", "photo_stack_exclusion"]),
        ("titles and captions", ["photo_info"]),
        ("recently deleted", ["deleted_photo"]),
        ("rename history", ["rename_batch", "rename_entry"]),
        ("queued offline edits", ["pending_edit", "preview_sidecar_snapshot"])
    ]

    static func summaryText(perTable: [SalvageTableReport], orphansRemoved: Int) -> String {
        let counted = perTable.filter { $0.status != .notInSource }
        let full = counted.filter { $0.status == .full }.count
        var parts = ["\(full) of \(counted.count) tables fully recovered"]
        for table in counted where table.status != .full {
            let total = table.lost.map { table.kept + $0 }
            let name = table.name == "photo" ? "photos" : displayName(of: table.name)
            if table.status == .unreadable {
                parts.append("\(name): unreadable")
            } else if let total {
                parts.append(table.name == "photo" ? "photos \(table.kept) of \(total)" : "\(name): \(table.kept) of \(total) rows")
            } else {
                parts.append(table.name == "photo" ? "photos \(table.kept) recovered, rest unknown" : "\(name): partly recovered")
            }
        }
        if orphansRemoved > 0 { parts.append("\(orphansRemoved) row\(orphansRemoved == 1 ? "" : "s") that pointed to lost data removed") }
        return parts.joined(separator: "; ")
    }

    static func userAuthoredLines(perTable: [SalvageTableReport]) -> [String] {
        userAuthored.compactMap { group in
            let reports = perTable.filter { group.tables.contains($0.name) && $0.status != .notInSource }
            guard !reports.isEmpty else { return nil }
            if reports.allSatisfy({ $0.status == .full }) { return "\(group.label): fully recovered" }
            if reports.allSatisfy({ $0.status == .unreadable }) { return "\(group.label): unreadable" }
            let kept = reports.map(\.kept).reduce(0, +)
            let lost = reports.compactMap(\.lost)
            let lostText = lost.count == reports.count ? "\(lost.reduce(0, +)) rows lost" : "some rows lost"
            return "\(group.label): \(kept) rows recovered, \(lostText)"
        }
    }
}

struct SalvageOutcome: Equatable, Sendable {
    /// A validated, freshly migrated catalog holding what could be read, in the caller's scratch directory.
    var url: URL
    var report: SalvageReport
}

// MARK: - Engine

/// Catalog repair (docs: the Phase 12 plan, item 4). Both operations work on FILES, never on an open catalog, build their result in a scratch
/// directory, validate it with `inspectCatalogFile`, and leave the damaged file exactly as it was (bytes AND modification time): the file is
/// only ever opened read-only; if a hot `-journal` sits next to it (a read-only open cannot roll that back, and rolling it back would write),
/// both files are copied to scratch first and the COPY is rolled back. Staging reuses `stageRestore`, so `applyPendingRestore` at the next
/// launch swaps the result in and keeps the damaged catalog as `-damaged` / `-before-restore`.
enum CatalogRepair {
    // MARK: Quick repair

    /// Index-only damage: copy the file through the online backup API, `REINDEX`, `VACUUM INTO` a second file, validate. Whether it was
    /// index-only is decided by the outcome (a file whose TABLE data is damaged fails REINDEX / VACUUM / the integrity check), not by a classifier.
    static func quickRepair(damaged: URL, scratchDir: URL) throws -> RepairOutcome {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        let work = scratchDir.appendingPathComponent("repair-work-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }

        let source: DatabaseQueue
        do {
            source = try openReadable(damaged, work: work)
        } catch {
            return .notApplicable(describe(error, fallback: "The file could not be opened."))
        }
        // A newer build's catalog is refused, not "repaired" into an older schema.
        if (try? source.read { try CatalogDatabase.makeMigrator().hasBeenSuperseded($0) }) == true {
            throw CatalogDatabaseError(message: CatalogDatabase.newerVersionMessage)
        }

        let copy = work.appendingPathComponent("copy.sqlite")
        let compact = work.appendingPathComponent("compact.sqlite")
        do {
            let target = try DatabaseQueue(path: copy.path)
            try source.backup(to: target)
        } catch {
            return .notApplicable("The file could not be copied with SQLite's backup API (\(describe(error, fallback: "unreadable"))).")
        }
        do {
            let queue = try DatabaseQueue(path: copy.path)
            try queue.writeWithoutTransaction { try $0.execute(sql: "REINDEX") }
        } catch {
            return .notApplicable("Rebuilding the indexes failed (\(describe(error, fallback: "unreadable table data"))).")
        }
        do {
            let queue = try DatabaseQueue(path: copy.path)
            try queue.writeWithoutTransaction { try $0.execute(sql: "VACUUM INTO ?", arguments: [compact.path]) }
        } catch {
            return .notApplicable("Writing a compacted copy failed (\(describe(error, fallback: "unreadable table data"))).")
        }
        let info: CatalogFileInfo
        do {
            info = try CatalogDatabase.inspectCatalogFile(at: compact)
        } catch let error as CatalogDatabaseError {
            if error.message == CatalogDatabase.newerVersionMessage { throw error }
            return .notApplicable("The rebuilt copy did not pass the integrity check (\(error.message))")
        }
        let result = scratchDir.appendingPathComponent("repaired-\(UUID().uuidString).sqlite")
        try fileManager.moveItem(at: compact, to: result)
        return .repaired(RepairedCatalog(url: result, photoCount: info.photoCount, steps: [
            "Copied the catalog with SQLite's backup API",
            "Rebuilt every index (REINDEX)",
            "Wrote a compacted copy (VACUUM INTO)",
            "Verified the copy: integrity check passed, \(info.photoCount) photo\(info.photoCount == 1 ? "" : "s")"
        ]))
    }

    // MARK: Salvage

    /// Reads every table of the damaged file row by row into a fresh, migrated catalog. A page that cannot be read costs the rows on it, not
    /// the table and not the rest of the catalog. Throws when the file is not a readable database at all, or nothing at all could be recovered
    /// from it (no photo table).
    static func salvage(damaged: URL, scratchDir: URL) throws -> SalvageOutcome {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        let work = scratchDir.appendingPathComponent("salvage-work-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }

        let source: DatabaseQueue
        do {
            source = try openReadable(damaged, work: work)
            // Reading the schema is the minimum: without it there is nothing to recover.
            _ = try source.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sqlite_master") }
        } catch {
            throw CatalogDatabaseError(message: "That file isn't a readable catalog, so nothing could be recovered from it.")
        }
        if (try? source.read { try CatalogDatabase.makeMigrator().hasBeenSuperseded($0) }) == true {
            throw CatalogDatabaseError(message: CatalogDatabase.newerVersionMessage)
        }

        let freshURL = work.appendingPathComponent("fresh.sqlite")
        var tables: [SalvageTableReport] = []
        var orphans = 0
        do {
            let fresh = try CatalogDatabase(path: freshURL.path)
            let queue = fresh.dbQueue
            try queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA foreign_keys = OFF") }
            let names = try queue.read { try tableNamesParentsFirst($0) }
            for name in names {
                tables.append(try copyTable(name, from: source, into: queue))
            }
            try copySequences(from: source, into: queue)
            orphans = try removeOrphans(in: queue)
        }
        if let photo = tables.first(where: { $0.name == "photo" }), photo.status == .unreadable,
           tables.allSatisfy({ $0.kept == 0 }) {
            throw CatalogDatabaseError(message: "Nothing could be read from that catalog's tables.")
        }
        let info: CatalogFileInfo
        do {
            info = try CatalogDatabase.inspectCatalogFile(at: freshURL)
        } catch let error as CatalogDatabaseError {
            throw CatalogDatabaseError(message: "The recovered catalog did not pass its integrity check: \(error.message)")
        }
        let result = scratchDir.appendingPathComponent("salvaged-\(UUID().uuidString).sqlite")
        try fileManager.moveItem(at: freshURL, to: result)
        let report = SalvageReport(perTable: tables, orphansRemoved: orphans, photoCount: info.photoCount,
                                   userAuthoredSummary: SalvageReport.userAuthoredLines(perTable: tables))
        return SalvageOutcome(url: result, report: report)
    }

    // MARK: Stage

    /// Stages a validated repair result as the pending restore, exactly as a backup restore is staged (`stageRestore` re-validates it and
    /// copies it through the backup API), then deletes the scratch file. The next launch swaps it in and keeps the damaged catalog.
    @discardableResult
    static func stageRepaired(validated: URL, catalogDir: URL) throws -> CatalogFileInfo {
        let info = try CatalogDatabase.stageRestore(from: validated, into: catalogDir)
        try? FileManager.default.removeItem(at: validated)
        return info
    }

    // MARK: Internals

    /// A read-only connection that cannot change the damaged file. With a `-journal` beside it the pair is copied into `work` and the COPY is
    /// rolled back and opened, because rolling back would write to the original.
    private static func openReadable(_ file: URL, work: URL) throws -> DatabaseQueue {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: file.path) else {
            throw CatalogDatabaseError(message: "That file doesn't exist.")
        }
        var configuration = Configuration()
        configuration.readonly = true
        var target = file
        if fileManager.fileExists(atPath: file.path + "-journal") {
            target = work.appendingPathComponent("damaged-copy.sqlite")
            try fileManager.copyItem(at: file, to: target)
            try fileManager.copyItem(atPath: file.path + "-journal", toPath: target.path + "-journal")
            CatalogDatabase.rollBackHotJournalIfAny(at: target)
        }
        return try DatabaseQueue(path: target.path, configuration: configuration)
    }

    private static func describe(_ error: Error, fallback: String) -> String {
        if let error = error as? CatalogDatabaseError { return error.message }
        let text = error.localizedDescription
        return text.isEmpty ? fallback : text
    }

    private static func quoted(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    /// Every table of the NEW schema except SQLite's and GRDB's bookkeeping, parents before children (Kahn's algorithm over
    /// `foreign_key_list`; a self-reference is ignored, a cycle's remainder is appended in name order).
    private static func tableNamesParentsFirst(_ db: Database) throws -> [String] {
        let names = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' AND name NOT LIKE 'grdb\\_%' ESCAPE '\\'
            ORDER BY name
            """)
        var parents: [String: Set<String>] = [:]
        for name in names {
            let rows = try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(\(quoted(name)))")
            parents[name] = Set(rows.compactMap { $0["table"] as String? }.filter { $0 != name && names.contains($0) })
        }
        var ordered: [String] = []
        var remaining = names
        while !remaining.isEmpty {
            let ready = remaining.filter { parents[$0, default: []].isSubset(of: Set(ordered)) }
            if ready.isEmpty { ordered.append(contentsOf: remaining); break }
            ordered.append(contentsOf: ready)
            remaining.removeAll { ready.contains($0) }
        }
        return ordered
    }

    private static func columns(of table: String, _ db: Database) throws -> [String] {
        try Row.fetchAll(db, sql: "PRAGMA table_info(\(quoted(table)))").compactMap { $0["name"] as String? }
    }

    private static func copyTable(_ table: String, from source: DatabaseQueue, into fresh: DatabaseQueue) throws -> SalvageTableReport {
        let freshColumns = try fresh.read { try columns(of: table, $0) }
        // The damaged file's columns, by column intersection: an older catalog has fewer, and only what exists in BOTH is copied.
        let sourceColumns: [String]
        do {
            sourceColumns = try source.read { try columns(of: table, $0) }
        } catch {
            return SalvageTableReport(name: table, kept: 0, lost: nil, status: .unreadable, note: "The table definition could not be read.")
        }
        guard !sourceColumns.isEmpty else {
            return SalvageTableReport(name: table, kept: 0, lost: 0, status: .notInSource, note: "Not in the damaged catalog (an older version).")
        }
        let shared = freshColumns.filter { sourceColumns.contains($0) }
        var notes: [String] = []
        let missing = freshColumns.filter { !sourceColumns.contains($0) }
        if !missing.isEmpty { notes.append("Columns the old catalog did not have: \(missing.joined(separator: ", ")).") }
        let dropped = sourceColumns.filter { !freshColumns.contains($0) }
        if !dropped.isEmpty { notes.append("Columns this version no longer has: \(dropped.joined(separator: ", ")).") }
        guard !shared.isEmpty else {
            return SalvageTableReport(name: table, kept: 0, lost: 0, status: .notInSource, note: notes.joined(separator: " "))
        }

        let total = try? source.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(quoted(table))") }
        let columnList = shared.map(quoted).joined(separator: ", ")
        let selectSQL = "SELECT rowid AS \"_rid_\", \(columnList) FROM \(quoted(table)) WHERE rowid >= ? ORDER BY rowid"
        let insertSQL = "INSERT INTO \(quoted(table)) (\(columnList)) VALUES (\(shared.map { _ in "?" }.joined(separator: ", ")))"

        var kept = 0
        var rejected = 0
        var readFailed = false
        try fresh.writeWithoutTransaction { db in
            try db.inTransaction {
                let insert = try db.makeStatement(sql: insertSQL)
                var last = Int64.min // the last rowid read (or the failing one)
                var from = Int64.min // inclusive start of the next scan: after a failure it is the first reachable rowid, because a seek for `> last` lands on the unreadable leaf again
                var rounds = 0
                scan: while rounds < 10_000 {
                    rounds += 1
                    do {
                        try source.read { sdb in
                            let cursor = try Row.fetchCursor(sdb, sql: selectSQL, arguments: [from])
                            while let row = try cursor.next() {
                                let rowID: Int64 = row["_rid_"]
                                last = rowID
                                from = rowID &+ 1
                                let values: [DatabaseValue] = (1...shared.count).map { row[$0] }
                                do {
                                    try insert.execute(arguments: StatementArguments(values))
                                    kept += 1
                                } catch {
                                    rejected += 1
                                }
                            }
                        }
                        break scan
                    } catch {
                        // A page the cursor cannot read: this ends the scan at `last`. Look for the first row after the bad region.
                        readFailed = true
                        guard let next = firstReadableRowID(after: last, table: table, in: source), next > last else { break scan }
                        last = next - 1
                        from = next
                    }
                }
                return .commit
            }
        }
        let lost: Int?
        if let total { lost = max(0, total - kept) } else { lost = readFailed ? nil : rejected }
        let status: SalvageTableReport.Status
        if !readFailed && rejected == 0 && (lost ?? 0) == 0 {
            status = .full
        } else if kept > 0 {
            status = .partial
        } else {
            status = .unreadable
        }
        if rejected > 0 { notes.append("\(rejected) row\(rejected == 1 ? "" : "s") did not fit this version's schema.") }
        return SalvageTableReport(name: table, kept: kept, lost: lost, status: status, note: notes.isEmpty ? nil : notes.joined(separator: " "))
    }

    /// After a read failure at `last`: the smallest rowid beyond the unreadable region that a seek can reach. Probes by doubling the distance
    /// until a seek works, then bisects between the last failing and the first working probe. Nil when nothing further is reachable.
    private static func firstReadableRowID(after last: Int64, table: String, in source: DatabaseQueue) -> Int64? {
        func probe(_ target: Int64) -> Result<Int64?, Error> {
            Result { try source.read { try Int64.fetchOne($0, sql: "SELECT rowid FROM \(quoted(table)) WHERE rowid >= ? ORDER BY rowid LIMIT 1", arguments: [target]) } }
        }
        guard let maxRow = try? source.read({ try Int64.fetchOne($0, sql: "SELECT max(rowid) FROM \(quoted(table))") }), maxRow > last else { return nil }
        var failing = last == Int64.min ? 0 : last // the seek for `last + 1` is what just failed
        var step: Int64 = 1
        var working: Int64?
        var found: Int64?
        while true {
            let target = failing &+ step
            if target > maxRow || target < failing { return nil }
            switch probe(target) {
            case .success(let row):
                guard let row else { return nil }
                working = target
                found = row
            case .failure:
                failing = target
                step = step < Int64.max / 4 ? step * 2 : step
                continue
            }
            break
        }
        guard var high = working else { return nil }
        var result = found
        var low = failing
        while high - low > 1 {
            let mid = low + (high - low) / 2
            if case .success(let row) = probe(mid), let row {
                high = mid
                result = row
            } else {
                low = mid
            }
        }
        return result
    }

    /// AUTOINCREMENT counters: never let an id the damaged catalog already handed out be handed out again.
    private static func copySequences(from source: DatabaseQueue, into fresh: DatabaseQueue) throws {
        guard let rows = try? source.read({ try Row.fetchAll($0, sql: "SELECT name, seq FROM sqlite_sequence") }) else { return }
        try fresh.writeWithoutTransaction { db in
            for row in rows {
                guard let name: String = row["name"], let seq: Int64 = row["seq"] else { continue }
                try? db.execute(sql: "UPDATE sqlite_sequence SET seq = MAX(seq, ?) WHERE name = ?", arguments: [seq, name])
            }
        }
    }

    /// Deletes rows whose parent was not recovered (repeating, because deleting a parent can orphan its children). Returns how many.
    private static func removeOrphans(in fresh: DatabaseQueue) throws -> Int {
        var removed = 0
        for _ in 0..<20 {
            let violations = try fresh.read { db -> [(String, Int64)] in
                try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").compactMap { row in
                    guard let table: String = row["table"], let rowID: Int64 = row["rowid"] else { return nil }
                    return (table, rowID)
                }
            }
            if violations.isEmpty { break }
            try fresh.writeWithoutTransaction { db in
                try db.inTransaction {
                    for (table, rowID) in violations {
                        try db.execute(sql: "DELETE FROM \(quoted(table)) WHERE rowid = ?", arguments: [rowID])
                        removed += db.changesCount
                    }
                    return .commit
                }
            }
        }
        return removed
    }
}

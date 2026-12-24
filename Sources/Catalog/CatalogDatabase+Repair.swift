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
    /// Rows deleted from the new catalog because the row they belong to was not recovered (counted by comparing each table's row count
    /// before and after, so rows a trigger removes along with them are included). The per-table `kept`/`lost` numbers are AFTER this cleanup.
    var orphansRemoved: Int
    var photoCount: Int
    /// One line per kind of user-authored data (ratings and flags live on `photo`).
    var userAuthoredSummary: [String]
    /// Things the user must know that are not about one table (an unreadable migration history, a stopped scan, ...).
    var notes: [String] = []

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
        ("rename history", ["rename_batch", "rename_entry", "pending_rename"]),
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

enum CatalogRepairError: Error, Equatable, LocalizedError {
    /// A restore is already staged for the next launch; staging another would silently replace it.
    case restoreAlreadyPending
    /// `stageRepaired` was given a file that is not inside the scratch directory (it deletes what it stages).
    case notInScratch

    var errorDescription: String? {
        switch self {
        case .restoreAlreadyPending: return "A catalog restore is already waiting for the next launch. Relaunch first, or cancel that restore."
        case .notInScratch: return "That file isn't one this repair made."
        }
    }
}

/// Test seams (defaults do nothing / change nothing).
struct RepairHooks {
    /// Called with the path SQLite is about to open as the damaged catalog (always a copy inside the work folder).
    var sourceOpened: (URL) -> Void = { _ in }
    /// Called with the finished result file just before it is validated (a test damages it to prove the validation runs).
    var beforeValidation: (URL) throws -> Void = { _ in }
    /// Salvage gives up on a table after this many read-recovery steps and says so in the table's note.
    var maxRecoverySteps = 20_000
}

/// Catalog repair (docs: the Phase 12 plan, item 4). Both operations work on FILES, never on an open catalog, build their result in a scratch
/// directory, validate it with `inspectCatalogFile`, and leave the damaged file exactly as it was (bytes AND modification time): SQLite never
/// opens the original at all. The file (symlinks resolved) and any `-journal` / `-wal` / `-shm` beside it are COPIED into a work folder, the
/// copy recovers its own journal / WAL, and only the copy is read. Staging reuses `stageRestore`, so `applyPendingRestore` at the next
/// launch swaps the result in and keeps the damaged catalog as `-damaged` / `-before-restore`.
enum CatalogRepair {
    // MARK: Quick repair

    /// Index-only damage. Steps: copy; `PRAGMA integrity_check` on the copy must report NOTHING but index problems (anything else, such as a
    /// page that is "never used" or a damaged tree, means table rows may be unreachable and the result would silently lack them); `REINDEX`;
    /// `VACUUM INTO` a second file; validate with `inspectCatalogFile`; and finally every table's row count (full scan, indexes not used)
    /// must be at least what the copy had and `foreign_key_check` must be empty. The row-count comparison is a BACKSTOP only: it guards
    /// REINDEX / VACUUM dropping rows relative to the damaged copy and cannot see rows that are already unreachable in the copy (the
    /// integrity-check rules above are what refuse those; no test isolates the backstop). Any failure is `.notApplicable` (fall back to salvage).
    static func quickRepair(damaged: URL, scratchDir: URL, hooks: RepairHooks = RepairHooks(), liveSource: DatabaseQueue? = nil) throws -> RepairOutcome {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        let work = scratchDir.appendingPathComponent("repair-work-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }

        let source: DatabaseQueue
        do {
            source = try openCopy(of: damaged, work: work, hooks: hooks, liveSource: liveSource)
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
        let beforeCounts: [String: Int]
        do {
            let queue = try DatabaseQueue(path: copy.path)
            let rows = try queue.read { try String.fetchAll($0, sql: "PRAGMA integrity_check(100000)") }
            // SQLite returns the page-level lines of ONE problem joined by "\n" in a single row ("*** in database main ***\nFragmentation of ...
            // \nPage 75: never used"): every LINE is classified, never the row by its first words.
            let messages = rows.flatMap { $0.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) }
            var pageOwners: [Int: String]?
            for line in messages where line != "ok" {
                if isIndexOnlyIntegrityMessage(line) { continue }
                if let page = fragmentationPage(in: line) {
                    // A fragmentation line is harmless to a logical copy only on an INDEX page (REINDEX rebuilds it). On a table page it
                    // goes with rows that are silently unreachable, and neither the index checks nor the row counts below can see that.
                    if pageOwners == nil {
                        pageOwners = try queue.read { db in
                            Dictionary(try Row.fetchAll(db, sql: "SELECT pageno, name FROM dbstat").compactMap { row -> (Int, String)? in
                                guard let page: Int = row["pageno"], let name: String = row["name"] else { return nil }
                                return (page, name)
                            }, uniquingKeysWith: { first, _ in first })
                        }
                    }
                    let owner = pageOwners?[page]
                    let type = try owner.flatMap { name in try queue.read { try String.fetchOne($0, sql: "SELECT type FROM sqlite_master WHERE name = ?", arguments: [name]) } }
                    guard type == "index" else {
                        return .notApplicable("The integrity check found damage on a table page (page \(page) of \(owner ?? "an unknown b-tree")): \(line)")
                    }
                    continue
                }
                return .notApplicable("The integrity check found damage beyond the indexes (\(line)).")
            }
            // "wrong # of entries in index X" is also what a TABLE that lost rows looks like (X then has MORE entries than the table):
            // only an index with FEWER entries than its table is an index problem that a rebuild fixes.
            for message in messages where message.hasPrefix("wrong # of entries in index ") {
                let index = String(message.dropFirst("wrong # of entries in index ".count))
                let counts = try queue.read { db -> (table: Int, index: Int)? in
                    guard let owner = try String.fetchOne(db, sql: "SELECT tbl_name FROM sqlite_master WHERE type = 'index' AND name = ?", arguments: [index]) else { return nil }
                    return (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(quoted(owner)) NOT INDEXED") ?? 0,
                            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(quoted(owner)) INDEXED BY \(quoted(index))") ?? 0)
                }
                guard let counts else { return .notApplicable("The integrity check names an index (\(index)) that cannot be found.") }
                if counts.index > counts.table {
                    return .notApplicable("Index \(index) has more entries (\(counts.index)) than its table has rows (\(counts.table)): table rows are missing.")
                }
            }
            beforeCounts = try queue.read { try tableCounts($0, indexed: false) }
        } catch {
            return .notApplicable("The integrity check could not run (\(describe(error, fallback: "unreadable table data"))).")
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
        try hooks.beforeValidation(compact)
        let info: CatalogFileInfo
        do {
            info = try CatalogDatabase.inspectCatalogFile(at: compact)
        } catch let error as CatalogDatabaseError {
            if error.message == CatalogDatabase.newerVersionMessage { throw error }
            return .notApplicable("The rebuilt copy did not pass the integrity check (\(error.message))")
        }
        do {
            var configuration = Configuration()
            configuration.readonly = true
            let queue = try DatabaseQueue(path: compact.path, configuration: configuration)
            let afterCounts = try queue.read { try tableCounts($0, indexed: false) }
            for (table, count) in beforeCounts.sorted(by: { $0.key < $1.key }) where (afterCounts[table] ?? -1) < count {
                return .notApplicable("The rebuilt copy has fewer rows in \(table) (\(afterCounts[table] ?? 0) of \(count)).")
            }
            let violations = try queue.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check").count }
            if violations > 0 {
                return .notApplicable("The rebuilt copy has \(violations) row\(violations == 1 ? "" : "s") that point to missing rows.")
            }
        } catch {
            return .notApplicable("The rebuilt copy could not be checked (\(describe(error, fallback: "unreadable"))).")
        }
        let result = scratchDir.appendingPathComponent("repaired-\(UUID().uuidString).sqlite")
        try fileManager.moveItem(at: compact, to: result)
        return .repaired(RepairedCatalog(url: result, photoCount: info.photoCount, steps: [
            "Copied the catalog with SQLite's backup API",
            "Checked that only indexes were damaged",
            "Rebuilt every index (REINDEX)",
            "Wrote a compacted copy (VACUUM INTO)",
            "Verified the copy: integrity check passed, no table lost a row, \(info.photoCount) photo\(info.photoCount == 1 ? "" : "s")"
        ]))
    }

    /// The single `integrity_check` LINES an index-only inconsistency produces (a row of the pragma's result can hold several lines: split it
    /// first). "Fragmentation of N bytes reported as M on page P" is NOT in this list: it is accepted only when page P belongs to an index
    /// (`fragmentationPage(in:)` plus a `dbstat` lookup in `quickRepair`), because on a table page it goes with rows that are silently
    /// unreachable (observed: a leaf whose cell count was lowered reports only that line). Everything else ("Page N: never used",
    /// "Tree N page M ...", freelist, malformed) means pages or rows may be lost.
    static func isIndexOnlyIntegrityMessage(_ message: String) -> Bool {
        message.hasPrefix("*** in database")
            || (message.hasPrefix("row ") && message.contains(" missing from index "))
            || message.hasPrefix("wrong # of entries in index ")
            || message.hasPrefix("non-unique entry in index ")
    }

    /// The page number of a "Fragmentation of N bytes reported as M on page P" line, nil for any other line.
    static func fragmentationPage(in line: String) -> Int? {
        guard line.hasPrefix("Fragmentation of "), let range = line.range(of: " on page ", options: .backwards) else { return nil }
        return Int(line[range.upperBound...])
    }

    // MARK: Salvage

    /// Reads every table of the damaged file row by row into a fresh catalog. A page that cannot be read costs the rows on it, not the table
    /// and not the rest of the catalog; one unreadable row (a damaged overflow page) costs that row only. The fresh catalog is migrated only
    /// up to the LAST migration the damaged one had applied, the rows are copied, and the remaining migrations then run over the copied
    /// data, so conversions made by later migrations (for example Pick flags) are applied. Throws when the file is not a readable database
    /// at all, or nothing at all could be recovered.
    static func salvage(damaged: URL, scratchDir: URL, hooks: RepairHooks = RepairHooks(), liveSource: DatabaseQueue? = nil) throws -> SalvageOutcome {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        let work = scratchDir.appendingPathComponent("salvage-work-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }

        let source: DatabaseQueue
        do {
            source = try openCopy(of: damaged, work: work, hooks: hooks, liveSource: liveSource)
            // Reading the schema is the minimum: without it there is nothing to recover.
            _ = try source.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sqlite_master") }
        } catch {
            throw CatalogDatabaseError(message: "That file isn't a readable catalog, so nothing could be recovered from it.")
        }
        let migrator = CatalogDatabase.makeMigrator()
        if (try? source.read { try migrator.hasBeenSuperseded($0) }) == true {
            throw CatalogDatabaseError(message: CatalogDatabase.newerVersionMessage)
        }

        let freshURL = work.appendingPathComponent("fresh.sqlite")
        var notes: [String] = []
        var tables: [SalvageTableReport] = []
        var removedByTable: [String: Int] = [:]
        var nulled = 0
        do {
            let queue = try DatabaseQueue(path: freshURL.path)
            if let upTo = migrationTarget(of: source, migrator: migrator, notes: &notes) {
                try migrator.migrate(queue, upTo: upTo)
            } else {
                try migrator.migrate(queue)
            }
            try queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA foreign_keys = OFF") }
            let names = try queue.read { try tableNames($0) }
            for name in names {
                tables.append(try copyTable(name, from: source, into: queue, maxSteps: hooks.maxRecoverySteps))
            }
            // Rows whose parent was not recovered go BEFORE the remaining migrations (they check foreign keys) and again after them.
            var cleanup = try removeOrphans(in: queue)
            try migrator.migrate(queue)
            let second = try removeOrphans(in: queue)
            cleanup.removed.merge(second.removed, uniquingKeysWith: +)
            cleanup.nulled += second.nulled
            removedByTable = cleanup.removed
            nulled = cleanup.nulled
            try copySequences(from: source, into: queue)
        }
        for index in tables.indices {
            let removed = removedByTable[tables[index].name] ?? 0
            guard removed > 0 else { continue }
            var table = tables[index]
            table.kept = max(0, table.kept - removed)
            table.lost = table.lost.map { $0 + removed }
            let note = "\(removed) row\(removed == 1 ? "" : "s") removed because the row they belong to was not recovered."
            table.note = [table.note, note].compactMap { $0 }.joined(separator: " ")
            if table.kept == 0 { table.status = .unreadable } else if table.status == .full { table.status = .partial }
            tables[index] = table
        }
        if nulled > 0 { notes.append("\(nulled) link\(nulled == 1 ? "" : "s") to a lost row (such as a face's person) were cleared; the rows themselves were kept.") }
        if let photo = tables.first(where: { $0.name == "photo" }), photo.status == .unreadable,
           tables.allSatisfy({ $0.kept == 0 }) {
            throw CatalogDatabaseError(message: "Nothing could be read from that catalog's tables.")
        }
        try hooks.beforeValidation(freshURL)
        let info: CatalogFileInfo
        do {
            info = try CatalogDatabase.inspectCatalogFile(at: freshURL)
            var configuration = Configuration()
            configuration.readonly = true
            let check = try DatabaseQueue(path: freshURL.path, configuration: configuration)
            let violations = try check.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check").count }
            if violations > 0 { throw CatalogDatabaseError(message: "\(violations) rows still point to missing rows.") }
        } catch let error as CatalogDatabaseError {
            throw CatalogDatabaseError(message: "The recovered catalog did not pass its integrity check: \(error.message)")
        }
        let result = scratchDir.appendingPathComponent("salvaged-\(UUID().uuidString).sqlite")
        try fileManager.moveItem(at: freshURL, to: result)
        let report = SalvageReport(perTable: tables, orphansRemoved: removedByTable.values.reduce(0, +), photoCount: info.photoCount,
                                   userAuthoredSummary: SalvageReport.userAuthoredLines(perTable: tables), notes: notes)
        return SalvageOutcome(url: result, report: report)
    }

    // MARK: Stage

    /// Stages a validated repair result as the pending restore, exactly as a backup restore is staged (`stageRestore` re-validates it and
    /// copies it through the backup API), then deletes the scratch file. The file must be inside `scratchDir` (it is deleted), and a restore
    /// that is already staged is never replaced: that throws `.restoreAlreadyPending`.
    @discardableResult
    static func stageRepaired(validated: URL, scratchDir: URL, catalogDir: URL) throws -> CatalogFileInfo {
        let scratchPath = scratchDir.resolvingSymlinksInPath().standardizedFileURL.path
        let filePath = validated.resolvingSymlinksInPath().standardizedFileURL.path
        guard filePath.hasPrefix(scratchPath + "/") else { throw CatalogRepairError.notInScratch }
        let pending = catalogDir.appendingPathComponent(CatalogDatabase.pendingRestoreFileName)
        guard !FileManager.default.fileExists(atPath: pending.path) else { throw CatalogRepairError.restoreAlreadyPending }
        let info = try CatalogDatabase.stageRestore(from: validated, into: catalogDir)
        try? FileManager.default.removeItem(at: validated)
        return info
    }

    // MARK: Internals

    /// The damaged catalog as a private COPY: symlinks resolved, `-journal` / `-wal` / `-shm` copied with it, the copy opened once so SQLite
    /// rolls back a hot journal or replays a WAL ON THE COPY. The original is never opened by SQLite, so it cannot be modified.
    ///
    /// `liveSource` (the app's own open queue for that same file): the private copy is then taken through SQLite's online backup API from that
    /// queue, which is consistent while the app keeps writing (a plain file copy of a live file and its journal can be torn). If the backup
    /// API fails (a badly damaged live file) it falls back to the plain file copy below, the same path the file-only case uses.
    private static func openCopy(of file: URL, work: URL, hooks: RepairHooks, liveSource: DatabaseQueue? = nil) throws -> DatabaseQueue {
        let fileManager = FileManager.default
        if let liveSource {
            let backupCopy = work.appendingPathComponent("source.sqlite")
            do {
                let target = try DatabaseQueue(path: backupCopy.path)
                try liveSource.backup(to: target)
                let queue = try DatabaseQueue(path: backupCopy.path)
                hooks.sourceOpened(URL(fileURLWithPath: queue.path))
                return queue
            } catch {
                for suffix in ["", "-journal", "-wal", "-shm"] { try? fileManager.removeItem(atPath: backupCopy.path + suffix) }
            }
        }
        let resolved = file.resolvingSymlinksInPath()
        guard fileManager.fileExists(atPath: resolved.path) else {
            throw CatalogDatabaseError(message: "That file doesn't exist.")
        }
        let copy = work.appendingPathComponent("source.sqlite")
        try fileManager.copyItem(at: resolved, to: copy)
        for suffix in ["-journal", "-wal", "-shm"] where fileManager.fileExists(atPath: resolved.path + suffix) {
            try fileManager.copyItem(atPath: resolved.path + suffix, toPath: copy.path + suffix)
        }
        if let recovery = try? DatabaseQueue(path: copy.path) {
            _ = try? recovery.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sqlite_master") }
        }
        let queue = try DatabaseQueue(path: copy.path)
        hooks.sourceOpened(URL(fileURLWithPath: queue.path)) // the path SQLite really opened
        return queue
    }

    private static func describe(_ error: Error, fallback: String) -> String {
        if let error = error as? CatalogDatabaseError { return error.message }
        let text = error.localizedDescription
        return text.isEmpty ? fallback : text
    }

    private static func quoted(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    /// Every table except SQLite's and GRDB's bookkeeping, by name (the order does not matter: foreign keys are off during the copy and
    /// orphans are removed afterwards).
    private static func tableNames(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' AND name NOT LIKE 'grdb\\_%' ESCAPE '\\'
            ORDER BY name
            """)
    }

    /// Row counts. `indexed: false` forces a scan of the table itself (`NOT INDEXED`), because `COUNT(*)` may otherwise be answered from an
    /// index that disagrees with the table.
    private static func tableCounts(_ db: Database, indexed: Bool = true) throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for name in try tableNames(db) {
            counts[name] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(quoted(name))\(indexed ? "" : " NOT INDEXED")") ?? 0
        }
        return counts
    }

    /// The last migration the damaged catalog had applied (so the fresh one gets the SAME schema, and the later migrations run over the data),
    /// or nil with a note when its migration history cannot be read.
    private static func migrationTarget(of source: DatabaseQueue, migrator: DatabaseMigrator, notes: inout [String]) -> String? {
        let applied: Set<String>? = try? source.read { Set(try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations")) }
        guard let applied, !applied.isEmpty, let last = migrator.migrations.last(where: { applied.contains($0) }) else {
            notes.append("The damaged catalog's migration history could not be read, so it was assumed to use this version's schema. Values stored the way an older version kept them may be missing or default.")
            return nil
        }
        return last
    }

    private static func columns(of table: String, _ db: Database) throws -> [String] {
        try Row.fetchAll(db, sql: "PRAGMA table_info(\(quoted(table)))").compactMap { $0["name"] as String? }
    }

    private enum KeyProbe { case row(Int64), none, unreachable }

    private static func probeKey(_ target: Int64, table: String, in source: DatabaseQueue) -> KeyProbe {
        do {
            let row = try source.read { try Int64.fetchOne($0, sql: "SELECT rowid FROM \(quoted(table)) WHERE rowid >= ? ORDER BY rowid LIMIT 1", arguments: [target]) }
            return row.map { .row($0) } ?? .none
        } catch {
            return .unreachable
        }
    }

    private static func copyTable(_ table: String, from source: DatabaseQueue, into fresh: DatabaseQueue, maxSteps: Int) throws -> SalvageTableReport {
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

        // NOT INDEXED first: a count answered from a damaged index can be wrong. When the table scan itself fails (that is the damaged table),
        // the plain count (which may come from an index) is the best estimate of how many rows there were.
        let total = (try? source.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(quoted(table)) NOT INDEXED") })
            ?? (try? source.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(quoted(table))") })
        let columnList = shared.map(quoted).joined(separator: ", ")
        let selectSQL = "SELECT rowid AS \"_rid_\", \(columnList) FROM \(quoted(table)) WHERE rowid >= ? ORDER BY rowid"
        let insertSQL = "INSERT INTO \(quoted(table)) (\(columnList)) VALUES (\(shared.map { _ in "?" }.joined(separator: ", ")))"

        var kept = 0
        var rejected = 0
        var readFailed = false
        var stoppedEarly = false
        var searchLimited = false
        try fresh.writeWithoutTransaction { db in
            try db.inTransaction {
                let insert = try db.makeStatement(sql: insertSQL)
                var from = Int64.min // inclusive start of the next scan
                var steps = 0
                scan: while true {
                    steps += 1
                    if steps > maxSteps { stoppedEarly = true; break scan }
                    var rowsThisScan = 0
                    do {
                        try source.read { sdb in
                            let cursor = try Row.fetchCursor(sdb, sql: selectSQL, arguments: [from])
                            while let row = try cursor.next() {
                                rowsThisScan += 1
                                let rowID: Int64 = row["_rid_"]
                                from = rowID == Int64.max ? rowID : rowID + 1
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
                        readFailed = true
                        // Rows were read before the failure: `from` is already past them; scan again (it fails at once if the next row is the bad one).
                        if rowsThisScan > 0 { continue scan }
                        // The scan failed AT `from` before returning a row. A key-only seek tells the two cases apart.
                        switch probeKey(from, table: table, in: source) {
                        case .none:
                            break scan
                        case .row(let bad):
                            // The key is reachable, so that ROW is the unreadable one (a damaged overflow page): it is lost, the rest is not.
                            if bad == Int64.max { break scan }
                            from = bad + 1
                        case .unreachable:
                            // The leaf holding `from` is unreadable: search forward for the first key that can be reached.
                            let found = firstReadableRowID(from: from, table: table, in: source)
                            if found.limited { searchLimited = true }
                            guard let next = found.row, next > from else { break scan }
                            from = next
                        }
                    }
                }
                return .commit
            }
        }
        let lost: Int?
        if let total { lost = max(0, total - kept) } else { lost = readFailed ? nil : rejected }
        if rejected > 0 { notes.append("\(rejected) row\(rejected == 1 ? "" : "s") did not fit this version's schema.") }
        if stoppedEarly { notes.append("Recovery of this table stopped after \(maxSteps) steps; the rest of it was not read.") }
        if searchLimited { notes.append("The table's last row number could not be read, so the search for readable rows past the damaged area was limited.") }
        let status: SalvageTableReport.Status
        if !readFailed && rejected == 0 && (lost ?? 0) == 0 && !stoppedEarly {
            status = .full
        } else if kept > 0 {
            status = .partial
        } else {
            status = .unreadable
        }
        return SalvageTableReport(name: table, kept: kept, lost: lost, status: status, note: notes.isEmpty ? nil : notes.joined(separator: " "))
    }

    /// The smallest key at or after `from` that a seek can reach, given that the seek for `from` failed. Probes by doubling the distance until a
    /// seek works, then bisects between the last failing and the first working probe. `limited` is true when the table's largest row number
    /// could not be read and the search had to stop at a fixed ceiling (2^40).
    private static func firstReadableRowID(from: Int64, table: String, in source: DatabaseQueue) -> (row: Int64?, limited: Bool) {
        func probe(_ target: Int64) -> Result<Int64?, Error> {
            Result { try source.read { try Int64.fetchOne($0, sql: "SELECT rowid FROM \(quoted(table)) WHERE rowid >= ? ORDER BY rowid LIMIT 1", arguments: [target]) } }
        }
        let maxRow = try? source.read { try Int64.fetchOne($0, sql: "SELECT max(rowid) FROM \(quoted(table))") }
        let ceiling: Int64 = maxRow ?? (Int64(1) << 40)
        let limited = maxRow == nil
        var failing = max(from, 0) // a target known to fail (rowids start at 1; a start below that behaves like 0)
        var step: Int64 = 1
        var working: Int64?
        var found: Int64?
        while true {
            let target = failing &+ step
            if target > ceiling || target < failing { return (nil, limited) }
            switch probe(target) {
            case .success(let row):
                guard let row else { return (nil, limited) }
                working = target
                found = row
            case .failure:
                failing = target
                step = step < Int64.max / 4 ? step * 2 : step
                continue
            }
            break
        }
        guard var high = working else { return (nil, limited) }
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
        return (result, limited)
    }

    /// AUTOINCREMENT counters: never let an id the damaged catalog already handed out be handed out again (its counter can be above its
    /// largest id when the newest rows were deleted).
    private static func copySequences(from source: DatabaseQueue, into fresh: DatabaseQueue) throws {
        guard let rows = try? source.read({ try Row.fetchAll($0, sql: "SELECT name, seq FROM sqlite_sequence") }) else { return }
        try fresh.writeWithoutTransaction { db in
            for row in rows {
                guard let name: String = row["name"], let seq: Int64 = row["seq"] else { continue }
                guard try db.tableExists(name) else { continue }
                try db.execute(sql: "UPDATE sqlite_sequence SET seq = MAX(seq, ?) WHERE name = ?", arguments: [seq, name])
                if db.changesCount == 0 {
                    try db.execute(sql: "INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?)", arguments: [name, seq])
                }
            }
        }
    }

    /// Repairs rows whose parent was not recovered (repeating, because deleting a parent can orphan its children): a link declared
    /// `ON DELETE SET NULL` is cleared, any other row is deleted. Rows removed are counted per table by comparing row counts before and
    /// after, so rows a trigger deletes along the way are included.
    private static func removeOrphans(in fresh: DatabaseQueue) throws -> (removed: [String: Int], nulled: Int) {
        let before = try fresh.read { try tableCounts($0) }
        var nulled = 0
        for _ in 0..<20 {
            let violations = try fresh.read { db -> [(table: String, rowID: Int64, fkID: Int)] in
                try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").compactMap { row in
                    guard let table: String = row["table"], let rowID: Int64 = row["rowid"], let fkID: Int = row["fkid"] else { return nil }
                    return (table, rowID, fkID)
                }
            }
            if violations.isEmpty { break }
            try fresh.writeWithoutTransaction { db in
                try db.inTransaction {
                    var links: [String: [Int: (column: String, setNull: Bool)]] = [:]
                    for violation in violations {
                        if links[violation.table] == nil {
                            var byID: [Int: (column: String, setNull: Bool)] = [:]
                            for row in try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(\(quoted(violation.table)))") {
                                guard let id: Int = row["id"], let column: String = row["from"] else { continue }
                                let action: String = row["on_delete"] ?? ""
                                byID[id] = (column, action.uppercased() == "SET NULL")
                            }
                            links[violation.table] = byID
                        }
                        if let link = links[violation.table]?[violation.fkID], link.setNull {
                            // A face whose person is gone is no longer confirmed either (what the app's own deletePerson does): confirmed
                            // faces are never regrouped, so a stale confirmation would pin it as "unsorted" forever.
                            let extra = violation.table == "face" && link.column == "personId" ? ", \"isConfirmed\" = 0" : ""
                            try db.execute(sql: "UPDATE \(quoted(violation.table)) SET \(quoted(link.column)) = NULL\(extra) WHERE rowid = ?", arguments: [violation.rowID])
                            nulled += 1
                        } else {
                            try db.execute(sql: "DELETE FROM \(quoted(violation.table)) WHERE rowid = ?", arguments: [violation.rowID])
                        }
                    }
                    return .commit
                }
            }
        }
        let after = try fresh.read { try tableCounts($0) }
        var removed: [String: Int] = [:]
        for (table, count) in before where count > (after[table] ?? 0) { removed[table] = count - (after[table] ?? 0) }
        return (removed, nulled)
    }
}

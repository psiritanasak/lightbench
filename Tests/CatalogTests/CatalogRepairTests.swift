import CryptoKit
import GRDB
import XCTest
@testable import PhotoApp

/// Catalog repair engine tests with REAL damage (zeroed pages, truncation, garbage) on temp copies of a populated catalog. Temp directories only.
final class CatalogRepairTests: XCTestCase {
    private var dir: URL!
    private var scratch: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("CatalogRepairTests-\(UUID().uuidString)", isDirectory: true)
        scratch = dir.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: helpers

    private let photoTotal = 301 // 300 masters + 1 virtual copy

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    private func sql(_ statement: String, on file: URL, foreignKeys: Bool = true) throws {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = foreignKeys
        let queue = try DatabaseQueue(path: file.path, configuration: configuration)
        try queue.write { try $0.execute(sql: statement) }
    }

    private func scalar(_ statement: String, on file: URL) throws -> Int {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: file.path, configuration: configuration)
        return try queue.read { try Int.fetchOne($0, sql: statement) ?? -1 }
    }

    private func digest(_ file: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    private func mtime(_ file: URL) throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
    }

    /// A populated catalog: 300 photos with ratings/flags/labels, one virtual copy, keywords, collections, smart collections, people,
    /// photo_info, pending_edit.
    private func makePopulated(at file: URL) throws {
        let db = try CatalogDatabase(path: file.path)
        try db.dbQueue.write { db in
            for index in 0..<300 {
                try db.execute(sql: """
                    INSERT INTO photo (path, filename, fileSize, importedAt, rating, flagStatus, colorLabel)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, arguments: ["/tmp/repair/folder-\(index % 7)/photo-number-\(index)-\(String(repeating: "x", count: 40)).jpg",
                                      "photo-number-\(index).jpg", 1000 + index, Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                                      index % 6, index % 3, index % 4])
            }
            try db.execute(sql: """
                INSERT INTO photo (path, filename, fileSize, importedAt, rating, masterId, versionKey, versionName)
                SELECT path, filename, fileSize, importedAt, 4, id, 'abcd0123', 'Copy 1' FROM photo WHERE id = 1
                """)
            for index in 1...5 {
                try db.execute(sql: "INSERT INTO keyword (name, nameKey, createdAt) VALUES (?, ?, ?)", arguments: ["kw\(index)", "kw\(index)", Date()])
            }
            for photoID in 1...40 {
                try db.execute(sql: "INSERT INTO photo_keyword (keywordId, photoId) VALUES (?, ?)", arguments: [(photoID % 5) + 1, photoID])
            }
            for index in 1...2 {
                try db.execute(sql: "INSERT INTO collection (name, createdAt) VALUES (?, ?)", arguments: ["col\(index)", Date()])
            }
            for photoID in stride(from: 2, through: 300, by: 2) {
                try db.execute(sql: "INSERT INTO collection_photo (collectionId, photoId) VALUES (1, ?)", arguments: [photoID])
            }
            for index in 1...2 {
                try db.execute(sql: "INSERT INTO smart_collection (name, criteria, createdAt) VALUES (?, '{}', ?)", arguments: ["smart\(index)", Date()])
            }
            for index in 1...3 {
                try db.execute(sql: "INSERT INTO person (name, nameKey, isHidden, createdAt) VALUES (?, ?, 0, ?)", arguments: ["p\(index)", "p\(index)", Date()])
            }
            for photoID in stride(from: 1, through: 300, by: 10) {
                try db.execute(sql: "INSERT INTO photo_info (photoId, title, updatedAt) VALUES (?, ?, ?)", arguments: [photoID, "t\(photoID)", Date()])
            }
            for index in 1...3 {
                try db.execute(sql: "INSERT INTO pending_edit (editKey, photoId, payloadFile, updatedAt) VALUES (?, NULL, ?, ?)", arguments: ["k\(index)", "f\(index)", Date()])
            }
        }
    }

    private func counts(_ file: URL) throws -> [String: Int] {
        var result: [String: Int] = [:]
        for table in ["photo", "keyword", "photo_keyword", "collection", "collection_photo", "smart_collection", "person", "photo_info", "pending_edit"] {
            result[table] = try scalar("SELECT COUNT(*) FROM \(table)", on: file)
        }
        return result
    }

    // MARK: raw page access

    private func u16(_ d: Data, _ o: Int) -> Int { Int(d[d.startIndex + o]) << 8 | Int(d[d.startIndex + o + 1]) }
    private func u32(_ d: Data, _ o: Int) -> Int { u16(d, o) << 16 | u16(d, o + 2) }

    private func pageSize(_ file: URL) throws -> Int { try scalar("PRAGMA page_size", on: file) }

    private func rootPage(of name: String, in file: URL) throws -> Int {
        try scalar("SELECT rootpage FROM sqlite_master WHERE name = '\(name)'", on: file)
    }

    private func leaves(of page: Int, in data: Data, pageSize ps: Int) -> [Int] {
        let off = (page - 1) * ps
        switch data[data.startIndex + off] {
        case 0x0D: return [page]
        case 0x05:
            let cells = u16(data, off + 3)
            var children = (0..<cells).map { u32(data, off + u16(data, off + 12 + 2 * $0)) }
            children.append(u32(data, off + 8))
            return children.flatMap { leaves(of: $0, in: data, pageSize: ps) }
        default: return []
        }
    }

    private func varint(_ d: Data, _ o: inout Int) -> Int {
        var value = 0
        for index in 0..<9 {
            let byte = Int(d[d.startIndex + o]); o += 1
            if index == 8 { return value << 8 | byte }
            value = value << 7 | (byte & 0x7F)
            if byte & 0x80 == 0 { break }
        }
        return value
    }

    private func rowIDs(onLeaf page: Int, in data: Data, pageSize ps: Int) -> [Int] {
        let off = (page - 1) * ps
        return (0..<u16(data, off + 3)).map { index in
            var cursor = off + u16(data, off + 8 + 2 * index)
            _ = varint(data, &cursor)
            return varint(data, &cursor)
        }
    }

    private func zeroPage(_ page: Int, in file: URL, pageSize ps: Int) throws {
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64((page - 1) * ps))
        handle.write(Data(count: ps))
    }

    /// Damages an interior (non-first, non-last) leaf of the `photo` table; returns the row ids that were on it.
    private func zeroPhotoLeaf(_ file: URL) throws -> [Int] {
        let ps = try pageSize(file)
        let data = try Data(contentsOf: file)
        let all = leaves(of: try rootPage(of: "photo", in: file), in: data, pageSize: ps)
        print("PROBE photo table: page_size=\(ps) leaves=\(all.count)")
        XCTAssertGreaterThanOrEqual(all.count, 3, "premise: several leaves")
        let victim = all[all.count / 2]
        let ids = rowIDs(onLeaf: victim, in: data, pageSize: ps)
        print("PROBE zeroed page \(victim), rows on it: \(ids.count) (\(ids.first ?? 0)...\(ids.last ?? 0))")
        try zeroPage(victim, in: file, pageSize: ps)
        return ids
    }

    private func assertUntouched(_ file: URL, hash: String, mtime before: Date, line: UInt = #line) throws {
        XCTAssertEqual(try digest(file), hash, "the damaged file's bytes changed", line: line)
        XCTAssertEqual(try mtime(file), before, "the damaged file's mtime changed", line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-journal"), "a journal appeared beside the damaged file", line: line)
    }

    // MARK: zeroed table page

    func testZeroedPhotoPageSalvageKeepsEverythingElse() throws {
        let original = url("original.sqlite")
        try makePopulated(at: original)
        let before = try counts(original)
        XCTAssertEqual(before["photo"], photoTotal)
        var ratings: [Int: Int] = [:]
        var configuration = Configuration()
        configuration.readonly = true
        let originalQueue = try DatabaseQueue(path: original.path, configuration: configuration)
        try originalQueue.read { db in
            for row in try Row.fetchAll(db, sql: "SELECT id, rating FROM photo") { ratings[row["id"]] = row["rating"] }
        }
        let damaged = url("damaged.sqlite")
        try FileManager.default.copyItem(at: original, to: damaged)
        let lostIDs = Set(try zeroPhotoLeaf(damaged))
        XCTAssertFalse(lostIDs.isEmpty)
        let list = lostIDs.sorted().map(String.init).joined(separator: ",")
        let orphanCollection = try scalar("SELECT COUNT(*) FROM collection_photo WHERE photoId IN (\(list))", on: original)
        let orphanKeyword = try scalar("SELECT COUNT(*) FROM photo_keyword WHERE photoId IN (\(list))", on: original)
        let orphanInfo = try scalar("SELECT COUNT(*) FROM photo_info WHERE photoId IN (\(list))", on: original)
        let orphanCopies = try scalar("SELECT COUNT(*) FROM photo WHERE masterId IN (\(list))", on: original)
        print("PROBE integrity_check of damaged: \((try? scalar("SELECT COUNT(*) FROM pragma_integrity_check WHERE integrity_check != 'ok'", on: damaged)).map(String.init) ?? "threw") problem line(s)")
        XCTAssertThrowsError(try CatalogDatabase.inspectCatalogFile(at: damaged))

        let hash = try digest(damaged)
        let stamp = try mtime(damaged)

        let quick = try CatalogRepair.quickRepair(damaged: damaged, scratchDir: scratch)
        switch quick {
        case .notApplicable(let reason):
            print("PROBE quickRepair on zeroed photo page: notApplicable (\(reason))")
        case .repaired(let repaired):
            print("PROBE quickRepair on zeroed photo page: repaired, \(repaired.photoCount) photos")
            XCTAssertLessThan(repaired.photoCount, photoTotal)
        }
        try assertUntouched(damaged, hash: hash, mtime: stamp)

        let outcome = try CatalogRepair.salvage(damaged: damaged, scratchDir: scratch)
        try assertUntouched(damaged, hash: hash, mtime: stamp)
        let report = outcome.report
        print("PROBE salvage summary: \(report.summaryText)")
        for table in report.perTable { print("PROBE table \(table.name): kept=\(table.kept) lost=\(table.lost.map(String.init) ?? "unknown") \(table.status)") }
        let photo = try XCTUnwrap(report.perTable.first { $0.name == "photo" })
        XCTAssertEqual(photo.status, .partial)
        XCTAssertEqual(photo.kept, photoTotal - lostIDs.count - orphanCopies)
        XCTAssertEqual(photo.lost, lostIDs.count)
        for name in ["keyword", "collection", "smart_collection", "person", "pending_edit"] {
            XCTAssertEqual(report.perTable.first { $0.name == name }?.status, .full, name)
        }
        XCTAssertEqual(report.orphansRemoved, orphanCollection + orphanKeyword + orphanInfo + orphanCopies)
        XCTAssertGreaterThan(report.orphansRemoved, 0)
        XCTAssertEqual(report.photoCount, photoTotal - lostIDs.count - orphanCopies)
        XCTAssertTrue(report.summaryText.contains("photos \(photo.kept) of \(photoTotal)"), report.summaryText)

        let info = try CatalogDatabase.inspectCatalogFile(at: outcome.url)
        XCTAssertEqual(info.photoCount, report.photoCount)
        let after = try counts(outcome.url)
        XCTAssertEqual(after["keyword"], before["keyword"])
        XCTAssertEqual(after["collection"], before["collection"])
        XCTAssertEqual(after["smart_collection"], before["smart_collection"])
        XCTAssertEqual(after["person"], before["person"])
        XCTAssertEqual(after["pending_edit"], before["pending_edit"])
        XCTAssertEqual(after["collection_photo"], (before["collection_photo"] ?? 0) - orphanCollection)
        XCTAssertEqual(after["photo_keyword"], (before["photo_keyword"] ?? 0) - orphanKeyword)
        XCTAssertEqual(after["photo_info"], (before["photo_info"] ?? 0) - orphanInfo)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM pragma_foreign_key_check", on: outcome.url), 0)
        var configuration2 = Configuration()
        configuration2.readonly = true
        let salvaged = try DatabaseQueue(path: outcome.url.path, configuration: configuration2)
        try salvaged.read { db in
            for row in try Row.fetchAll(db, sql: "SELECT id, rating FROM photo") {
                let id: Int = row["id"]
                XCTAssertFalse(lostIDs.contains(id))
                XCTAssertEqual(row["rating"] as Int, ratings[id], "rating of photo \(id)")
            }
        }
        XCTAssertFalse(report.userAuthoredSummary.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [outcome.url.lastPathComponent],
                       "only the result is left in scratch")
    }

    // MARK: index-only damage

    func testIndexOnlyDamageIsFullyRepairedAndStagedAndSwappedInKeepingTheDamagedCatalog() throws {
        let catalogDir = url("app")
        try FileManager.default.createDirectory(at: catalogDir, withIntermediateDirectories: true)
        let live = catalogDir.appendingPathComponent("catalog.sqlite")
        try makePopulated(at: live)
        let before = try counts(live)
        let ps = try pageSize(live)
        let root = try rootPage(of: "photo_keyword_photoId", in: live)
        let data = try Data(contentsOf: live)
        XCTAssertEqual(data[data.startIndex + (root - 1) * ps], 0x0A, "premise: the index root is a leaf")
        let handle = try FileHandle(forUpdating: live)
        try handle.seek(toOffset: UInt64((root - 1) * ps + 3))
        handle.write(Data([0, 0])) // zero cells: the index no longer lists the table's rows
        try handle.close()
        let problems = try DatabaseQueue(path: live.path).read { try String.fetchAll($0, sql: "PRAGMA integrity_check") }
        print("PROBE index-only damage integrity_check: \(problems.prefix(3))")
        XCTAssertNotEqual(problems, ["ok"])
        XCTAssertThrowsError(try CatalogDatabase.inspectCatalogFile(at: live))
        let hash = try digest(live)
        let stamp = try mtime(live)

        guard case .repaired(let repaired) = try CatalogRepair.quickRepair(damaged: live, scratchDir: scratch) else {
            return XCTFail("an index-only inconsistency must be repaired")
        }
        try assertUntouched(live, hash: hash, mtime: stamp)
        XCTAssertEqual(repaired.photoCount, photoTotal)
        XCTAssertEqual(try counts(repaired.url), before, "every row kept")
        XCTAssertEqual(try CatalogDatabase.inspectCatalogFile(at: repaired.url).photoCount, photoTotal)
        print("PROBE quickRepair on index-only damage: all rows kept (\(photoTotal) photos); steps=\(repaired.steps.count)")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [repaired.url.lastPathComponent])

        try CatalogRepair.stageRepaired(validated: repaired.url, catalogDir: catalogDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repaired.url.path), "the scratch result is removed once staged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: catalogDir.appendingPathComponent(CatalogDatabase.pendingRestoreFileName).path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [])
        try assertUntouched(live, hash: hash, mtime: stamp)

        XCTAssertEqual(CatalogDatabase.applyPendingRestore(in: catalogDir), .restored(photoCount: photoTotal))
        XCTAssertEqual(try CatalogDatabase.inspectCatalogFile(at: live).photoCount, photoTotal)
        let backups = try FileManager.default.contentsOfDirectory(atPath: CatalogDatabase.backupsDirectory(in: catalogDir).path)
        XCTAssertEqual(backups.compactMap { CatalogDatabase.parseBackupFileName($0)?.kind }, [.damaged])
        let kept = CatalogDatabase.backupsDirectory(in: catalogDir).appendingPathComponent(try XCTUnwrap(backups.first))
        XCTAssertEqual(try digest(kept), hash, "the damaged catalog is kept byte for byte")
    }

    func testSalvageAlsoRecoversAnIndexOnlyDamagedFileCompletely() throws {
        let damaged = url("idx.sqlite")
        try makePopulated(at: damaged)
        let before = try counts(damaged)
        let ps = try pageSize(damaged)
        let root = try rootPage(of: "photo_keyword_photoId", in: damaged)
        let handle = try FileHandle(forUpdating: damaged)
        try handle.seek(toOffset: UInt64((root - 1) * ps + 3))
        handle.write(Data([0, 0]))
        try handle.close()
        let outcome = try CatalogRepair.salvage(damaged: damaged, scratchDir: scratch)
        XCTAssertEqual(try counts(outcome.url), before)
        XCTAssertEqual(outcome.report.orphansRemoved, 0)
        XCTAssertTrue(outcome.report.perTable.allSatisfy { $0.status == .full })
    }

    // MARK: garbage, truncated, newer, older, journal

    func testGarbageFileIsNotApplicableAndSalvageFailsCleanly() throws {
        let garbage = url("garbage.sqlite")
        try Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: garbage)
        let hash = try digest(garbage)
        let stamp = try mtime(garbage)
        guard case .notApplicable = try CatalogRepair.quickRepair(damaged: garbage, scratchDir: scratch) else { return XCTFail("garbage cannot be quick-repaired") }
        XCTAssertThrowsError(try CatalogRepair.salvage(damaged: garbage, scratchDir: scratch)) { error in
            XCTAssertTrue((error as? CatalogDatabaseError)?.message.contains("readable") == true, "\(error)")
        }
        XCTAssertThrowsError(try CatalogRepair.salvage(damaged: url("missing.sqlite"), scratchDir: scratch))
        try assertUntouched(garbage, hash: hash, mtime: stamp)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? [], [])
    }

    func testTruncatedFileRecoversWhatItCanOrFailsCleanly() throws {
        let damaged = url("truncated.sqlite")
        try makePopulated(at: damaged)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: damaged.path)[.size] as? Int)
        let handle = try FileHandle(forUpdating: damaged)
        try handle.truncate(atOffset: UInt64(size * 6 / 10))
        try handle.close()
        let hash = try digest(damaged)
        let stamp = try mtime(damaged)
        _ = try? CatalogRepair.quickRepair(damaged: damaged, scratchDir: scratch)
        do {
            let outcome = try CatalogRepair.salvage(damaged: damaged, scratchDir: scratch)
            print("PROBE truncated to 60%: salvage returned \(outcome.report.photoCount) photos; \(outcome.report.summaryText)")
            XCTAssertLessThanOrEqual(outcome.report.photoCount, photoTotal)
            XCTAssertEqual(try CatalogDatabase.inspectCatalogFile(at: outcome.url).photoCount, outcome.report.photoCount)
        } catch {
            print("PROBE truncated to 60%: salvage failed cleanly: \(error)")
            XCTAssertTrue(error is CatalogDatabaseError)
        }
        try assertUntouched(damaged, hash: hash, mtime: stamp)
    }

    func testAnOlderSchemaIsCopiedByColumnIntersection() throws {
        let old = url("old.sqlite")
        try makePopulated(at: old)
        try sql("ALTER TABLE photo DROP COLUMN versionName", on: old)
        try sql("DROP TABLE smart_preview", on: old)
        let hash = try digest(old)
        let outcome = try CatalogRepair.salvage(damaged: old, scratchDir: scratch)
        XCTAssertEqual(try digest(old), hash)
        XCTAssertEqual(outcome.report.photoCount, photoTotal)
        let photo = try XCTUnwrap(outcome.report.perTable.first { $0.name == "photo" })
        XCTAssertEqual(photo.status, .full)
        XCTAssertTrue(photo.note?.contains("versionName") == true, "\(photo.note ?? "nil")")
        XCTAssertEqual(outcome.report.perTable.first { $0.name == "smart_preview" }?.status, .notInSource)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM photo WHERE versionKey = 'abcd0123'", on: outcome.url), 1)
        XCTAssertTrue(outcome.report.summaryText.hasPrefix("\(outcome.report.perTable.count - 1) of \(outcome.report.perTable.count - 1) tables fully recovered"),
                      outcome.report.summaryText)
    }

    func testARowThatDoesNotFitTheNewSchemaCostsOnlyThatRow() throws {
        let file = url("badrow.sqlite")
        try makePopulated(at: file)
        var configuration = Configuration()
        configuration.prepareDatabase { try $0.execute(sql: "PRAGMA ignore_check_constraints = ON") }
        let queue = try DatabaseQueue(path: file.path, configuration: configuration)
        try queue.write { try $0.execute(sql: """
            INSERT INTO photo (path, filename, fileSize, importedAt, masterId, versionKey) VALUES ('/tmp/bad.jpg', 'bad.jpg', 1, 0, 1, 'NOT-A-KEY')
            """) }
        let outcome = try CatalogRepair.salvage(damaged: file, scratchDir: scratch)
        let photo = try XCTUnwrap(outcome.report.perTable.first { $0.name == "photo" })
        XCTAssertEqual(photo.kept, photoTotal)
        XCTAssertEqual(photo.lost, 1)
        XCTAssertEqual(photo.status, .partial)
        XCTAssertTrue(photo.note?.contains("did not fit") == true)
        XCTAssertEqual(try counts(outcome.url)["keyword"], 5, "the rest of the catalog is unaffected")
    }

    func testACatalogFromANewerBuildIsRefused() throws {
        let future = url("future.sqlite")
        try makePopulated(at: future)
        try sql("INSERT INTO grdb_migrations (identifier) VALUES ('999_from_the_future')", on: future)
        XCTAssertThrowsError(try CatalogRepair.salvage(damaged: future, scratchDir: scratch)) {
            XCTAssertEqual(($0 as? CatalogDatabaseError)?.message, CatalogDatabase.newerVersionMessage)
        }
        XCTAssertThrowsError(try CatalogRepair.quickRepair(damaged: future, scratchDir: scratch))
    }

    func testRowsWhoseParentIsMissingAreRemovedAndCounted() throws {
        let file = url("orphans.sqlite")
        try makePopulated(at: file)
        try sql("INSERT INTO collection_photo (collectionId, photoId) VALUES (2, 99999)", on: file, foreignKeys: false)
        try sql("INSERT INTO photo_keyword (keywordId, photoId) VALUES (77, 1)", on: file, foreignKeys: false)
        let outcome = try CatalogRepair.salvage(damaged: file, scratchDir: scratch)
        XCTAssertEqual(outcome.report.orphansRemoved, 2)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM collection_photo WHERE photoId = 99999", on: outcome.url), 0)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM photo_keyword WHERE keywordId = 77", on: outcome.url), 0)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM pragma_foreign_key_check", on: outcome.url), 0)
    }

    func testAHotJournalIsRolledBackOnACopyNeverOnTheOriginal() throws {
        let source = url("journal-source.sqlite")
        try makePopulated(at: source)
        let folder = url("crashed")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: source.path)
        try queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = OFF") }
        struct Stop: Error {}
        do {
            try queue.inTransaction { db in
                try db.execute(sql: "UPDATE photo SET path = path || hex(randomblob(4000))")
                for suffix in ["", "-journal"] {
                    try FileManager.default.copyItem(atPath: source.path + suffix, toPath: folder.appendingPathComponent("catalog.sqlite" + suffix).path)
                }
                throw Stop()
            }
        } catch is Stop {}
        let damaged = folder.appendingPathComponent("catalog.sqlite")
        let journal = URL(fileURLWithPath: damaged.path + "-journal")
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path), "premise: a hot journal")
        let hash = try digest(damaged), journalHash = try digest(journal)
        let stamp = try mtime(damaged), journalStamp = try mtime(journal)
        let outcome = try CatalogRepair.salvage(damaged: damaged, scratchDir: scratch)
        XCTAssertEqual(outcome.report.photoCount, photoTotal)
        XCTAssertEqual(try scalar("SELECT MAX(LENGTH(path)) FROM photo", on: outcome.url) < 500, true, "the committed data, not the half-written one")
        XCTAssertEqual(try digest(damaged), hash)
        XCTAssertEqual(try digest(journal), journalHash)
        XCTAssertEqual(try mtime(damaged), stamp)
        XCTAssertEqual(try mtime(journal), journalStamp)
    }

    // MARK: pure report text

    func testSummaryTextIsHumanReadable() {
        var tables = (0..<12).map { SalvageTableReport(name: "t\($0)", kept: 1, lost: 0, status: .full, note: nil) }
        tables.append(SalvageTableReport(name: "photo", kept: 212, lost: 18, status: .partial, note: nil))
        tables.append(SalvageTableReport(name: "person", kept: 0, lost: nil, status: .unreadable, note: nil))
        tables.append(SalvageTableReport(name: "old", kept: 0, lost: 0, status: .notInSource, note: nil))
        XCTAssertEqual(SalvageReport.summaryText(perTable: tables, orphansRemoved: 0),
                       "12 of 14 tables fully recovered; photos 212 of 230; people: unreadable")
        XCTAssertTrue(SalvageReport.summaryText(perTable: tables, orphansRemoved: 3).hasSuffix("; 3 rows that pointed to lost data removed"))
    }

    func testProbeSQLiteCapabilities() throws {
        let queue = try DatabaseQueue()
        let options = try queue.read { try String.fetchAll($0, sql: "PRAGMA compile_options") }
        print("PROBE sqlite \(try queue.read { try String.fetchOne($0, sql: "SELECT sqlite_version()") ?? "?" }); dbstat=\(options.contains("ENABLE_DBSTAT_VTAB"))")
    }
}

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
        guard case .notApplicable(let reason) = quick else { return XCTFail("a table page is damaged: quick repair must not claim success") }
        print("PROBE quickRepair on zeroed photo page: notApplicable (\(reason))")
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
        let collectionPhoto = try XCTUnwrap(report.perTable.first { $0.name == "collection_photo" })
        XCTAssertEqual(collectionPhoto.status, .partial, "removed orphans are reported, not hidden")
        XCTAssertEqual(collectionPhoto.lost, orphanCollection)
        XCTAssertEqual(collectionPhoto.kept, (before["collection_photo"] ?? 0) - orphanCollection)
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

        try CatalogRepair.stageRepaired(validated: repaired.url, scratchDir: scratch, catalogDir: catalogDir)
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

    // MARK: review round 1

    func testQuickRepairRefusesWhenAnInteriorTablePageIsOrphaned() throws {
        let damaged = url("interior.sqlite")
        try makePopulated(at: damaged)
        let ps = try pageSize(damaged)
        let data = try Data(contentsOf: damaged)
        let root = try rootPage(of: "photo", in: damaged)
        XCTAssertEqual(data[data.startIndex + (root - 1) * ps], 0x05, "premise: the photo root is an interior page")
        let cells = u16(data, (root - 1) * ps + 3)
        let handle = try FileHandle(forUpdating: damaged)
        try handle.seek(toOffset: UInt64((root - 1) * ps + 3))
        handle.write(Data([UInt8((cells - 1) >> 8), UInt8((cells - 1) & 0xFF)])) // drop the last child pointer
        try handle.close()
        let hash = try digest(damaged)
        let outcome = try CatalogRepair.quickRepair(damaged: damaged, scratchDir: scratch)
        guard case .notApplicable(let reason) = outcome else { return XCTFail("photos are unreachable: must not be .repaired") }
        print("PROBE quickRepair with a dropped child pointer: notApplicable (\(reason))")
        XCTAssertTrue(reason.contains("table page"), "refused because the fragmentation line is on a table page: \(reason)")
        XCTAssertEqual(try digest(damaged), hash)
    }

    func testSalvageLosesOnlyTheRowWithADamagedOverflowPage() throws {
        let file = url("overflow.sqlite")
        let db = try CatalogDatabase(path: file.path)
        try db.dbQueue.write { db in
            for index in 1...50 {
                try db.execute(sql: "INSERT INTO photo (path, filename, fileSize, importedAt) VALUES (?, ?, 1, ?)", arguments: ["/tmp/ov/\(index).jpg", "\(index).jpg", Date()])
                try db.execute(sql: "INSERT INTO photo_info (photoId, caption, updatedAt) VALUES (?, ?, ?)",
                               arguments: [index, index == 20 ? String(repeating: "c", count: 12_000) : "short \(index)", Date()])
            }
        }
        let page = try scalar("SELECT MIN(pageno) FROM dbstat WHERE name = 'photo_info' AND pagetype = 'overflow'", on: file)
        print("PROBE first overflow page of photo_info: \(page)")
        XCTAssertGreaterThan(page, 0)
        try zeroPage(page, in: file, pageSize: try pageSize(file))
        let started = Date()
        let outcome = try CatalogRepair.salvage(damaged: file, scratchDir: scratch)
        let elapsed = Date().timeIntervalSince(started)
        print("PROBE overflow salvage took \(String(format: "%.2f", elapsed)) s")
        let info = try XCTUnwrap(outcome.report.perTable.first { $0.name == "photo_info" })
        XCTAssertEqual(info.kept, 49)
        XCTAssertEqual(info.lost, 1)
        XCTAssertEqual(info.status, .partial)
        XCTAssertEqual(outcome.report.perTable.first { $0.name == "photo" }?.status, .full)
        XCTAssertLessThan(elapsed, 10)
    }

    func testOrphansAreReportedPerTableNotHidden() throws {
        let file = url("orphans200.sqlite")
        try makePopulated(at: file)
        let originalRows = try scalar("SELECT COUNT(*) FROM collection_photo", on: file)
        try sql("WITH RECURSIVE c(i) AS (SELECT 10001 UNION ALL SELECT i + 1 FROM c WHERE i < 10200) INSERT INTO collection_photo (collectionId, photoId) SELECT 2, i FROM c",
                on: file, foreignKeys: false)
        let outcome = try CatalogRepair.salvage(damaged: file, scratchDir: scratch)
        let table = try XCTUnwrap(outcome.report.perTable.first { $0.name == "collection_photo" })
        XCTAssertEqual(table.kept, originalRows)
        XCTAssertEqual(table.lost, 200)
        XCTAssertEqual(table.status, .partial)
        XCTAssertEqual(outcome.report.orphansRemoved, 200)
        XCTAssertFalse(outcome.report.userAuthoredSummary.contains("collections: fully recovered"), "\(outcome.report.userAuthoredSummary)")
        XCTAssertTrue(outcome.report.summaryText.contains("collections: \(originalRows) of \(originalRows + 200) rows"), outcome.report.summaryText)
    }

    func testAnUnreadableParentTableMakesItsDependentsLost() throws {
        let file = url("noparent.sqlite")
        try makePopulated(at: file)
        let ps = try pageSize(file)
        try zeroPage(try rootPage(of: "keyword", in: file), in: file, pageSize: ps)
        let outcome = try CatalogRepair.salvage(damaged: file, scratchDir: scratch)
        let keyword = try XCTUnwrap(outcome.report.perTable.first { $0.name == "keyword" })
        let link = try XCTUnwrap(outcome.report.perTable.first { $0.name == "photo_keyword" })
        XCTAssertEqual(keyword.status, .unreadable)
        XCTAssertEqual(keyword.kept, 0)
        XCTAssertEqual(link.kept, 0)
        XCTAssertEqual(link.lost, 40)
        XCTAssertEqual(link.status, .unreadable)
        XCTAssertTrue(keyword.note?.contains("limited") == true, "the unreadable last row number is said: \(keyword.note ?? "nil")")
        XCTAssertEqual(outcome.report.perTable.first { $0.name == "photo" }?.status, .full)
        XCTAssertTrue(outcome.report.summaryText.contains("keywords: unreadable"), outcome.report.summaryText)
    }

    func testRowsRemovedByATriggerAreCounted() throws {
        let damaged = url("trigger.sqlite")
        try makePopulated(at: damaged)
        let lost = try zeroPhotoLeaf(damaged)
        let lostID = try XCTUnwrap(lost.first)
        try sql("INSERT INTO photo_stack (isManual, coverPhotoId, createdAt) VALUES (1, NULL, 0)", on: damaged, foreignKeys: false)
        try sql("INSERT INTO photo_stack_member (photoId, stackId, addedManually) VALUES (1, 1, 1), (\(lostID), 1, 1)", on: damaged, foreignKeys: false)
        let outcome = try CatalogRepair.salvage(damaged: damaged, scratchDir: scratch)
        let members = try XCTUnwrap(outcome.report.perTable.first { $0.name == "photo_stack_member" })
        let stacks = try XCTUnwrap(outcome.report.perTable.first { $0.name == "photo_stack" })
        XCTAssertEqual(members.lost, 2, "the orphan AND the member the trigger dissolved")
        XCTAssertEqual(members.kept, 0)
        XCTAssertEqual(stacks.lost, 1)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM photo_stack_member", on: outcome.url), 0)
    }

    func testAnOlderCatalogKeepsItsPicksThroughTheLaterMigrations() throws {
        let old = url("pre007.sqlite")
        let queue = try DatabaseQueue(path: old.path)
        let migrator = CatalogDatabase.makeMigrator()
        let target = try XCTUnwrap(migrator.migrations.first { $0.hasPrefix("006") })
        try migrator.migrate(queue, upTo: target)
        try queue.write { db in
            for index in 0..<10 {
                try db.execute(sql: "INSERT INTO photo (path, filename, fileSize, importedAt, rating, isFlagged) VALUES (?, ?, 1, ?, ?, ?)",
                               arguments: ["/tmp/old/\(index).jpg", "\(index).jpg", Date(), index % 6, index < 3 ? 1 : 0])
            }
        }
        let hash = try digest(old)
        let outcome = try CatalogRepair.salvage(damaged: old, scratchDir: scratch)
        XCTAssertEqual(try digest(old), hash)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM photo WHERE flagStatus = 1", on: outcome.url), 3, "Picks survive as flagStatus")
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM photo", on: outcome.url), 10)
        XCTAssertTrue(outcome.report.notes.isEmpty, "\(outcome.report.notes)")
        let info = try CatalogDatabase.inspectCatalogFile(at: outcome.url)
        XCTAssertFalse(info.needsMigration, "the result is fully migrated")
    }

    func testAnUnreadableMigrationHistoryIsSaidInTheReport() throws {
        let file = url("nohistory.sqlite")
        try makePopulated(at: file)
        try sql("DROP TABLE grdb_migrations", on: file)
        let outcome = try CatalogRepair.salvage(damaged: file, scratchDir: scratch)
        XCTAssertEqual(outcome.report.photoCount, photoTotal)
        XCTAssertTrue(outcome.report.notes.contains { $0.contains("migration history") }, "\(outcome.report.notes)")
    }

    func testOnlyACopyInsideTheWorkFolderIsEverOpened() throws {
        let original = url("real.sqlite")
        try makePopulated(at: original)
        let link = url("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let hash = try digest(original)
        let stamp = try mtime(original)
        var opened: [URL] = []
        var hooks = RepairHooks()
        hooks.sourceOpened = { opened.append($0) }
        _ = try CatalogRepair.salvage(damaged: link, scratchDir: scratch, hooks: hooks)
        _ = try CatalogRepair.quickRepair(damaged: link, scratchDir: scratch, hooks: hooks)
        XCTAssertEqual(opened.count, 2)
        let scratchPath = scratch.resolvingSymlinksInPath().path
        for path in opened {
            XCTAssertTrue(path.resolvingSymlinksInPath().path.hasPrefix(scratchPath + "/"), "\(path.path) is not inside the work folder")
            XCTAssertNotEqual(path.resolvingSymlinksInPath().path, original.resolvingSymlinksInPath().path)
        }
        try assertUntouched(original, hash: hash, mtime: stamp)
    }

    func testTheResultIsValidatedBeforeItIsReturned() throws {
        let file = url("validate.sqlite")
        try makePopulated(at: file)
        var hooks = RepairHooks()
        hooks.beforeValidation = { fresh in
            let ps = try self.pageSize(fresh)
            let root = try self.rootPage(of: "photo_keyword_photoId", in: fresh)
            let handle = try FileHandle(forUpdating: fresh)
            try handle.seek(toOffset: UInt64((root - 1) * ps + 3))
            handle.write(Data([0, 0]))
            try handle.close()
        }
        XCTAssertThrowsError(try CatalogRepair.salvage(damaged: file, scratchDir: scratch, hooks: hooks))
        guard case .notApplicable = try CatalogRepair.quickRepair(damaged: file, scratchDir: scratch, hooks: hooks) else {
            return XCTFail("a damaged result must not be returned")
        }
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? [], [], "nothing is left behind")
    }

    func testAutoincrementCountersAboveTheLargestIdAreKept() throws {
        let file = url("sequence.sqlite")
        try makePopulated(at: file)
        try sql("DELETE FROM photo WHERE id > 290", on: file)
        XCTAssertEqual(try scalar("SELECT seq FROM sqlite_sequence WHERE name = 'photo'", on: file), 301, "premise")
        let outcome = try CatalogRepair.salvage(damaged: file, scratchDir: scratch)
        XCTAssertEqual(try scalar("SELECT seq FROM sqlite_sequence WHERE name = 'photo'", on: outcome.url), 301)
        try sql("INSERT INTO photo (path, filename, fileSize, importedAt) VALUES ('/tmp/next.jpg', 'next.jpg', 1, 0)", on: outcome.url)
        XCTAssertEqual(try scalar("SELECT MAX(id) FROM photo", on: outcome.url), 302)
    }

    func testStagingRefusesForeignFilesAndNeverReplacesAPendingRestore() throws {
        let catalogDir = url("stage-app")
        try FileManager.default.createDirectory(at: catalogDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let good = scratch.appendingPathComponent("good.sqlite")
        try makePopulated(at: good)
        let outside = url("outside.sqlite")
        try FileManager.default.copyItem(at: good, to: outside)
        XCTAssertThrowsError(try CatalogRepair.stageRepaired(validated: outside, scratchDir: scratch, catalogDir: catalogDir)) {
            XCTAssertEqual($0 as? CatalogRepairError, .notInScratch)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path), "a file outside the scratch folder is never deleted")
        let pending = catalogDir.appendingPathComponent(CatalogDatabase.pendingRestoreFileName)
        try Data("earlier restore".utf8).write(to: pending)
        XCTAssertThrowsError(try CatalogRepair.stageRepaired(validated: good, scratchDir: scratch, catalogDir: catalogDir)) {
            XCTAssertEqual($0 as? CatalogRepairError, .restoreAlreadyPending)
        }
        XCTAssertEqual(try Data(contentsOf: pending), Data("earlier restore".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: good.path), "the result stays so the user can still use it")
    }

    func testTheRecoveryStepCapIsReported() throws {
        let damaged = url("cap.sqlite")
        try makePopulated(at: damaged)
        _ = try zeroPhotoLeaf(damaged)
        var hooks = RepairHooks()
        hooks.maxRecoverySteps = 1
        let outcome = try CatalogRepair.salvage(damaged: damaged, scratchDir: scratch, hooks: hooks)
        let photo = try XCTUnwrap(outcome.report.perTable.first { $0.name == "photo" })
        XCTAssertTrue(photo.note?.contains("stopped after 1 steps") == true, "\(photo.note ?? "nil")")
        XCTAssertEqual(photo.status, .partial)
    }

    func testAWalModeCatalogIsRecoveredFromItsWalFile() throws {
        let live = url("wal.sqlite")
        let db = try CatalogDatabase(path: live.path)
        try db.dbQueue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = WAL") }
        try db.dbQueue.write { db in
            for index in 0..<20 {
                try db.execute(sql: "INSERT INTO photo (path, filename, fileSize, importedAt) VALUES (?, ?, 1, ?)", arguments: ["/tmp/wal/\(index).jpg", "\(index).jpg", Date()])
            }
        }
        let copy = url("walcopy.sqlite")
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: live.path + suffix) {
            try FileManager.default.copyItem(atPath: live.path + suffix, toPath: copy.path + suffix)
        }
        let walSize = (try? FileManager.default.attributesOfItem(atPath: copy.path + "-wal")[.size] as? Int) ?? 0
        print("PROBE WAL copy: -wal is \(walSize) bytes")
        XCTAssertGreaterThan(walSize, 0, "premise: rows live only in the WAL")
        let outcome = try CatalogRepair.salvage(damaged: copy, scratchDir: scratch)
        XCTAssertEqual(outcome.report.photoCount, 20)
    }

    // MARK: review round 2

    /// 300 photos, `photo_info` rows with 200-byte titles (no secondary index, no children), and 1500 `rename_batch` rows with a
    /// `rename_entry` child each (`rename_batch` has no secondary index either).
    private func makeProbeCatalog(at file: URL) throws {
        let db = try CatalogDatabase(path: file.path)
        try db.dbQueue.write { db in
            for index in 1...300 {
                try db.execute(sql: "INSERT INTO photo (path, filename, fileSize, importedAt) VALUES (?, ?, 1, ?)", arguments: ["/p/\(index).jpg", "\(index).jpg", Date()])
                try db.execute(sql: "INSERT INTO photo_info (photoId, title, updatedAt) VALUES (?, ?, ?)", arguments: [index, String(repeating: "t", count: 200), Date()])
            }
            for index in 1...1500 {
                try db.execute(sql: "INSERT INTO rename_batch (createdAt) VALUES (?)", arguments: [Date()])
                try db.execute(sql: "INSERT INTO rename_entry (batchId, photoId, oldPath, newPath) VALUES (?, 1, 'a', 'b')", arguments: [index])
            }
        }
    }

    /// Lowers the cell count of a middle leaf of `table` to 1 (a two-byte edit).
    private func shrinkMiddleLeaf(of table: String, in file: URL) throws {
        let ps = try pageSize(file)
        let data = try Data(contentsOf: file)
        let all = leaves(of: try rootPage(of: table, in: file), in: data, pageSize: ps)
        XCTAssertGreaterThanOrEqual(all.count, 3, "premise: several leaves")
        let victim = all[all.count / 2]
        let handle = try FileHandle(forUpdating: file)
        try handle.seek(toOffset: UInt64((victim - 1) * ps + 3))
        handle.write(Data([0, 1]))
        try handle.close()
    }

    private func dropLastInteriorCell(of table: String, in file: URL) throws {
        let ps = try pageSize(file)
        let data = try Data(contentsOf: file)
        let root = try rootPage(of: table, in: file)
        XCTAssertEqual(data[data.startIndex + (root - 1) * ps], 0x05, "premise: interior root")
        let cells = u16(data, (root - 1) * ps + 3)
        let handle = try FileHandle(forUpdating: file)
        try handle.seek(toOffset: UInt64((root - 1) * ps + 3))
        handle.write(Data([UInt8((cells - 1) >> 8), UInt8((cells - 1) & 0xFF)]))
        try handle.close()
    }

    /// Counterexample A: a dropped child pointer of an UNINDEXED table's interior root. SQLite returns "Fragmentation ... \nPage N: never used"
    /// as ONE row; the old check accepted the row because it starts with "*** in database".
    func testAnOrphanedLeafOfAnUnindexedTableIsNotRepaired() throws {
        let file = url("rv2a.sqlite")
        try makeProbeCatalog(at: file)
        try dropLastInteriorCell(of: "photo_info", in: file)
        let rows = try DatabaseQueue(path: file.path).read { try String.fetchAll($0, sql: "PRAGMA integrity_check(100)") }
        print("PROBE integrity_check rows for a dropped interior cell: \(rows.map { $0.replacingOccurrences(of: "\n", with: " | ") })")
        guard case .notApplicable(let reason) = try CatalogRepair.quickRepair(damaged: file, scratchDir: scratch) else {
            return XCTFail("rows are unreachable: must not be .repaired")
        }
        print("PROBE counterexample A: notApplicable (\(reason))")
    }

    /// Counterexample B: only "Fragmentation of N bytes reported as 0 on page P", P a TABLE page whose cell count was lowered.
    func testFragmentationOnATablePageIsNotRepaired() throws {
        let file = url("rv2b.sqlite")
        try makeProbeCatalog(at: file)
        try shrinkMiddleLeaf(of: "photo_info", in: file)
        let rows = try DatabaseQueue(path: file.path).read { try String.fetchAll($0, sql: "PRAGMA integrity_check(100)") }
        print("PROBE integrity_check rows for a shrunk table leaf: \(rows.map { $0.replacingOccurrences(of: "\n", with: " | ") })")
        guard case .notApplicable(let reason) = try CatalogRepair.quickRepair(damaged: file, scratchDir: scratch) else {
            return XCTFail("rows are unreachable: must not be .repaired")
        }
        print("PROBE counterexample B: notApplicable (\(reason))")
        XCTAssertTrue(reason.contains("table page"), reason)
    }

    func testAShrunkLeafOfAParentTableWithChildrenIsNotRepaired() throws {
        let file = url("rv2c.sqlite")
        try makeProbeCatalog(at: file)
        try shrinkMiddleLeaf(of: "rename_batch", in: file)
        guard case .notApplicable(let reason) = try CatalogRepair.quickRepair(damaged: file, scratchDir: scratch) else {
            return XCTFail("rows are unreachable: must not be .repaired")
        }
        print("PROBE shrunk rename_batch leaf: notApplicable (\(reason))")
    }

    /// A page nothing refers to ("Page N: never used", no fragmentation line) is lost data as far as a quick repair can tell.
    func testAnUnreferencedPageMeansNotApplicable() throws {
        let file = url("neverused.sqlite")
        try makePopulated(at: file)
        let ps = try pageSize(file)
        let handle = try FileHandle(forUpdating: file)
        try handle.seek(toOffset: 28)
        let count = Int(try XCTUnwrap(try handle.read(upToCount: 4)).reduce(0) { $0 << 8 | Int($1) })
        try handle.seek(toOffset: 28)
        handle.write(Data([UInt8((count + 1) >> 24 & 0xFF), UInt8((count + 1) >> 16 & 0xFF), UInt8((count + 1) >> 8 & 0xFF), UInt8((count + 1) & 0xFF)]))
        try handle.seek(toOffset: UInt64(count * ps))
        handle.write(Data(count: ps))
        try handle.close()
        let rows = try DatabaseQueue(path: file.path).read { try String.fetchAll($0, sql: "PRAGMA integrity_check(100)") }
        print("PROBE integrity_check rows with an unreferenced page: \(rows.map { $0.replacingOccurrences(of: "\n", with: " | ") })")
        guard case .notApplicable(let reason) = try CatalogRepair.quickRepair(damaged: file, scratchDir: scratch) else {
            return XCTFail("an unreferenced page may hold lost rows")
        }
        XCTAssertTrue(reason.contains("never used"), reason)
    }

    func testIntegrityLineClassification() {
        XCTAssertTrue(CatalogRepair.isIndexOnlyIntegrityMessage("*** in database main ***"))
        XCTAssertTrue(CatalogRepair.isIndexOnlyIntegrityMessage("row 3 missing from index photo_masterId"))
        XCTAssertTrue(CatalogRepair.isIndexOnlyIntegrityMessage("wrong # of entries in index photo_masterId"))
        XCTAssertFalse(CatalogRepair.isIndexOnlyIntegrityMessage("Page 75: never used"))
        XCTAssertFalse(CatalogRepair.isIndexOnlyIntegrityMessage("Tree 12 page 80 cell 3: Rowid 9 out of order"))
        XCTAssertFalse(CatalogRepair.isIndexOnlyIntegrityMessage("Fragmentation of 3760 bytes reported as 0 on page 63"), "decided by the page's owner, not by the text")
        XCTAssertEqual(CatalogRepair.fragmentationPage(in: "Fragmentation of 3760 bytes reported as 0 on page 63"), 63)
        XCTAssertNil(CatalogRepair.fragmentationPage(in: "Page 75: never used"))
    }

    func testAFaceWhosePersonWasLostIsKeptUnconfirmed() throws {
        let file = url("faces.sqlite")
        try makePopulated(at: file)
        for index in 1...3 {
            try sql("""
                INSERT INTO face (photoId, x, y, w, h, quality, detectRevision, printRevision, featurePrint, personId, isConfirmed)
                VALUES (\(index), 0, 0, 1, 1, 1, 1, 1, x'00', \(index), 1)
                """, on: file, foreignKeys: false)
        }
        try zeroPage(try rootPage(of: "person", in: file), in: file, pageSize: try pageSize(file))
        let outcome = try CatalogRepair.salvage(damaged: file, scratchDir: scratch)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM face", on: outcome.url), 3, "the faces themselves are kept")
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM face WHERE personId IS NULL AND isConfirmed = 0", on: outcome.url), 3)
        XCTAssertEqual(outcome.report.perTable.first { $0.name == "person" }?.status, .unreadable)
        XCTAssertTrue(outcome.report.notes.contains { $0.contains("cleared") }, "\(outcome.report.notes)")
    }

    func testRowsOfATableCreatedByTheLastAppliedMigrationAreCopied() throws {
        let old = url("pre011.sqlite")
        let queue = try DatabaseQueue(path: old.path)
        let migrator = CatalogDatabase.makeMigrator()
        let target = try XCTUnwrap(migrator.migrations.first { $0.hasPrefix("010") })
        try migrator.migrate(queue, upTo: target)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO photo (path, filename, fileSize, importedAt) VALUES ('/tmp/k.jpg', 'k.jpg', 1, ?)", arguments: [Date()])
            try db.execute(sql: "INSERT INTO keyword (name, nameKey, createdAt) VALUES ('sky', 'sky', ?)", arguments: [Date()])
            try db.execute(sql: "INSERT INTO photo_keyword (keywordId, photoId) VALUES (1, 1)")
        }
        let outcome = try CatalogRepair.salvage(damaged: old, scratchDir: scratch)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM keyword", on: outcome.url), 1, "migrated exactly up to the source's last migration, not one before it")
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM photo_keyword", on: outcome.url), 1)
    }

    // MARK: restore with a journal beside the old catalog

    private struct StopInstall: Error {}

    private func stageGood(into folder: URL) async throws {
        let good = url("good-\(UUID().uuidString).sqlite")
        try makePopulated(at: good)
        try CatalogDatabase.stageRestore(from: good, into: folder)
    }

    private func backupsFolder(_ folder: URL) -> URL { CatalogDatabase.backupsDirectory(in: folder) }

    func testADamagedCatalogIsSetAsideWithItsJournalUnderANonJournalName() async throws {
        let folder = url("restore-damaged")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let live = folder.appendingPathComponent("catalog.sqlite")
        try Data((0..<6000).map { UInt8(truncatingIfNeeded: $0 &* 7) }).write(to: live)
        let journalBytes = Data("old hot journal".utf8)
        try journalBytes.write(to: URL(fileURLWithPath: live.path + "-journal"))
        try await stageGood(into: folder)
        XCTAssertEqual(CatalogDatabase.applyPendingRestore(in: folder), .restored(photoCount: photoTotal))
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path + "-journal"), "no stale journal beside the restored catalog")
        let names = try FileManager.default.contentsOfDirectory(atPath: backupsFolder(folder).path)
        let damaged = try XCTUnwrap(names.first { CatalogDatabase.parseBackupFileName($0)?.kind == .damaged })
        XCTAssertEqual(try Data(contentsOf: backupsFolder(folder).appendingPathComponent(damaged + ".old.journal")), journalBytes, "the journal travels with the damaged catalog")
        XCTAssertFalse(names.contains { $0.hasSuffix("-journal") }, "nothing named like a hot journal is left in Backups: \(names)")
    }

    func testAFailedInstallPutsTheDamagedCatalogAndItsJournalBack() async throws {
        let folder = url("restore-damaged-fail")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let live = folder.appendingPathComponent("catalog.sqlite")
        let garbage = Data((0..<6000).map { UInt8(truncatingIfNeeded: $0 &* 5) })
        try garbage.write(to: live)
        let journalBytes = Data("old hot journal".utf8)
        try journalBytes.write(to: URL(fileURLWithPath: live.path + "-journal"))
        try await stageGood(into: folder)
        let report = CatalogDatabase.applyPendingRestore(in: folder) { _, _ in throw StopInstall() }
        guard case .failed? = report else { return XCTFail("the install was made to fail") }
        XCTAssertEqual(try Data(contentsOf: live), garbage)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: live.path + "-journal")), journalBytes, "the journal is back beside its catalog")
        let names = try FileManager.default.contentsOfDirectory(atPath: backupsFolder(folder).path)
        XCTAssertFalse(names.contains { $0.hasSuffix(".old.journal") }, "\(names)")
    }

    func testAReadableCatalogsJournalIsMovedOutBeforeTheSwapAndBackAfterAFailure() async throws {
        let folder = url("restore-readable")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let live = folder.appendingPathComponent("catalog.sqlite")
        try makePopulated(at: live)
        let journalBytes = Data("stale journal".utf8)
        let journal = URL(fileURLWithPath: live.path + "-journal")
        try journalBytes.write(to: journal)
        try await stageGood(into: folder)
        var journalDuringInstall: Bool?
        _ = CatalogDatabase.applyPendingRestore(in: folder) { _, _ in
            journalDuringInstall = FileManager.default.fileExists(atPath: journal.path)
            throw StopInstall()
        }
        XCTAssertEqual(journalDuringInstall, false, "the old journal is out of the way BEFORE the swap")
        XCTAssertEqual(try Data(contentsOf: journal), journalBytes, "and back beside the catalog when the swap failed")
        try await stageGood(into: folder)
        XCTAssertEqual(CatalogDatabase.applyPendingRestore(in: folder), .restored(photoCount: photoTotal))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: backupsFolder(folder).path)
        XCTAssertTrue(names.contains { $0.hasSuffix(".sqlite.old.journal") }, "\(names)")
    }
}

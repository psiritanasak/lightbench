import CryptoKit
import GRDB
import XCTest
@testable import PhotoApp

final class CatalogHealthTests: XCTestCase {
    private var dir: URL!
    private var populated: URL?

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("CatalogHealthTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: helpers

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    /// A real on-disk catalog with `count` photos plus a keyword row (closed again on return).
    private func makeCatalog(at file: URL, photos count: Int = 400) async throws {
        do {
            let db = try CatalogDatabase(path: file.path)
            let pad = String(repeating: "x", count: 60)
            _ = try await db.importPhotos(at: (0..<count).map { URL(fileURLWithPath: "/tmp/health-\(file.lastPathComponent)-\($0)-\(pad).jpg") })
        }
        try addKeyword(file)
    }

    private func addKeyword(_ file: URL) throws {
        let queue = try DatabaseQueue(path: file.path)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO keyword (name, nameKey, createdAt) VALUES ('Cat', 'cat', '2026-01-01 00:00:00')")
        }
    }

    private func insertOrphan(_ file: URL) throws {
        let queue = try DatabaseQueue(path: file.path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "INSERT INTO photo_keyword (photoId, keywordId) VALUES (999999, 999999)")
        }
    }

    private func makeBase() async throws -> URL {
        if let populated { return populated }
        let base = url("base.sqlite")
        try await makeCatalog(at: base)
        populated = base
        return base
    }

    private func digest(_ file: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    private func copy(_ source: URL, as name: String) throws -> URL {
        let target = url(name)
        try FileManager.default.copyItem(at: source, to: target)
        return target
    }

    private func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() }

    private func sql<T>(_ file: URL, _ body: (Database) throws -> T) throws -> T {
        let queue = try DatabaseQueue(path: file.path)
        return try queue.write(body)
    }

    /// Zeroes one page (1-based) of the file.
    private func zeroPage(_ page: Int, pageSize: Int, in file: URL) throws {
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64((page - 1) * pageSize))
        handle.write(Data(count: pageSize))
    }

    /// A leaf page of the `photo` table (not a root, not page 1), found through `dbstat` when this system SQLite has it.
    private func photoLeafPage(_ file: URL) throws -> (page: Int, pageSize: Int)? {
        let queue = try DatabaseQueue(path: file.path)
        return try queue.read { db in
            let size = try Int.fetchOne(db, sql: "PRAGMA page_size") ?? 4096
            guard let page = try? Int.fetchOne(db, sql: "SELECT pageno FROM dbstat WHERE name = 'photo' AND pagetype = 'leaf' ORDER BY pageno DESC LIMIT 1") else { return nil }
            return (page, size)
        }
    }

    /// Index-only damage by a raw byte edit: one padding character inside a text key of an index leaf page on `photo` is changed (the part that
    /// decides the order is untouched), so that index entry no longer matches its table row. (A `writable_schema` edit is refused by this
    /// system SQLite: "table sqlite_master may not be modified".)
    private func makeIndexOnlyDamage(_ file: URL) throws {
        let (pages, size, indexes) = try { () -> ([Int], Int, [String]) in
            let queue = try DatabaseQueue(path: file.path)
            return try queue.read { db in
                let size = try Int.fetchOne(db, sql: "PRAGMA page_size") ?? 4096
                let pages = (try? Int.fetchAll(db, sql: """
                    SELECT pageno FROM dbstat WHERE pagetype = 'leaf'
                    AND name IN (SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'photo') ORDER BY pageno
                    """)) ?? []
                let indexes = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'photo'")
                return (pages, size, indexes)
            }
        }()
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let pad = Data(String(repeating: "x", count: 30).utf8)
        for pageNumber in pages {
            let offset = UInt64((pageNumber - 1) * size)
            try handle.seek(toOffset: offset)
            var page = try handle.read(upToCount: size) ?? Data()
            guard let range = page.range(of: pad) else { continue }
            page[range.lowerBound + 10] = UInt8(ascii: "y")
            try handle.seek(toOffset: offset)
            handle.write(page)
            return
        }
        throw XCTSkip("no text key in any index leaf page of photo (\(indexes))")
    }

    // MARK: probes

    func testProbeCompileOptions() throws {
        let queue = try DatabaseQueue(path: url("probe.sqlite").path)
        try queue.read { db in
            let options = try String.fetchAll(db, sql: "PRAGMA compile_options")
            let dbstat = (try? Int.fetchOne(db, sql: "SELECT COUNT(*) FROM dbstat")) != nil
            print("PROBE ENABLE_DBPAGE_VTAB in compile_options: \(options.contains { $0.contains("ENABLE_DBPAGE_VTAB") })")
            print("PROBE dbstat available: \(dbstat)")
            print("PROBE sqlite_version: \(try String.fetchOne(db, sql: "SELECT sqlite_version()") ?? "?")")
            print("PROBE DBSTAT/DBPAGE options: \(options.filter { $0.contains("DBSTAT") || $0.contains("DBPAGE") })")
        }
    }

    // MARK: detection

    func testHealthyFileIsHealthyQuickAndThorough() async throws {
        let base = try await makeBase()
        XCTAssertEqual(CatalogHealth.check(atPath: base.path), .healthy)
        XCTAssertEqual(CatalogHealth.check(atPath: base.path, thorough: true), .healthy)
    }

    func testGarbageFileIsUnreadable() throws {
        let file = url("garbage.sqlite")
        try Data((0..<8192).map { UInt8($0 % 251) }).write(to: file)
        let result = CatalogHealth.check(atPath: file.path)
        print("OBSERVED garbage: \(result)")
        guard case .damaged(let messages, let kind) = result else { return XCTFail("expected damaged, got \(result)") }
        XCTAssertEqual(kind, .unreadable)
        XCTAssertFalse(messages.isEmpty)
    }

    func testTextFileIsUnreadable() throws {
        let file = url("text.sqlite")
        try (Data("this is definitely not a sqlite database, just a long text line ".utf8) + Data(repeating: 65, count: 4000)).write(to: file)
        guard case .damaged(_, let kind) = CatalogHealth.check(atPath: file.path) else { return XCTFail("expected damaged") }
        XCTAssertEqual(kind, .unreadable)
    }

    func testTruncatedFileIsDamaged() async throws {
        let base = try await makeBase()
        let file = try copy(base, as: "truncated.sqlite")
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0
        let handle = try FileHandle(forUpdating: file)
        try handle.truncate(atOffset: size / 2)
        try handle.close()
        let result = CatalogHealth.check(atPath: file.path)
        print("OBSERVED truncated to half: \(result)")
        guard case .damaged(_, let kind) = result else { return XCTFail("expected damaged, got \(result)") }
        XCTAssertTrue(kind == .data || kind == .unreadable)
    }

    func testZeroedInteriorTablePageIsData() async throws {
        let base = try await makeBase()
        let file = try copy(base, as: "zeroed.sqlite")
        guard let (page, size) = try photoLeafPage(file) else { throw XCTSkip("dbstat is not available on this SQLite") }
        try zeroPage(page, pageSize: size, in: file)
        let quick = CatalogHealth.check(atPath: file.path)
        let thorough = CatalogHealth.check(atPath: file.path, thorough: true)
        print("OBSERVED zeroed photo leaf page \(page) quick: \(quick)")
        print("OBSERVED zeroed photo leaf page \(page) thorough: \(thorough)")
        guard case .damaged(let messages, let kind) = thorough else { return XCTFail("expected damaged, got \(thorough)") }
        XCTAssertEqual(kind, .data)
        XCTAssertFalse(messages.isEmpty)
        if case .damaged(_, let quickKind) = quick { XCTAssertEqual(quickKind, .data) } else { XCTFail("quick_check missed a zeroed table page") }
    }

    func testIndexOnlyInconsistencyIsIndexOnly() async throws {
        let base = try await makeBase()
        let file = try copy(base, as: "index.sqlite")
        try makeIndexOnlyDamage(file)
        let quick = CatalogHealth.check(atPath: file.path)
        let thorough = CatalogHealth.check(atPath: file.path, thorough: true)
        print("OBSERVED index-only quick: \(quick)")
        print("OBSERVED index-only thorough: \(thorough)")
        guard case .damaged(_, let kind) = thorough else { return XCTFail("integrity_check missed an index inconsistency: \(thorough)") }
        XCTAssertEqual(kind, .indexOnly)
        print("OBSERVED quick_check sees index-only damage: \(quick != .healthy)")
        if quick != .healthy { XCTAssertEqual(quick, thorough) }
    }

    func testOrphanedRowsAreReportedAsOrphanedRows() async throws {
        let base = try await makeBase()
        let file = try copy(base, as: "orphans.sqlite")
        try insertOrphan(file)
        let result = CatalogHealth.check(atPath: file.path)
        print("OBSERVED orphan rows: \(result)")
        guard case .damaged(let messages, let kind) = result else { return XCTFail("expected damaged, got \(result)") }
        XCTAssertEqual(kind, .orphanedRows)
        XCTAssertTrue(messages.allSatisfy { $0.hasPrefix(CatalogHealth.foreignKeyPrefix) })
    }

    // MARK: never modifies

    func testCheckNeverModifiesTheFileOrLeavesJournals() async throws {
        let base = try await makeBase()
        let good = try copy(base, as: "same.sqlite")
        let bad = try copy(base, as: "same-bad.sqlite")
        try makeIndexOnlyDamage(bad)
        for file in [good, bad] {
            let before = try digest(file)
            let namesBefore = names()
            _ = CatalogHealth.check(atPath: file.path)
            _ = CatalogHealth.check(atPath: file.path, thorough: true)
            XCTAssertEqual(try digest(file), before, "\(file.lastPathComponent) changed")
            XCTAssertEqual(names(), namesBefore, "a sidecar file appeared")
        }
        let garbage = url("g.sqlite")
        try Data(repeating: 7, count: 5000).write(to: garbage)
        let before = try digest(garbage)
        _ = CatalogHealth.check(atPath: garbage.path)
        XCTAssertEqual(try digest(garbage), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: garbage.path + "-journal"))
    }

    func testMissingFileIsUnreadableAndNotCreated() {
        let file = url("nope.sqlite")
        let result = CatalogHealth.check(atPath: file.path)
        guard case .damaged(_, let kind) = result else { return XCTFail("expected damaged, got \(result)") }
        XCTAssertEqual(kind, .unreadable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testHotJournalIsReportedNotRolledBack() async throws {
        let base = try await makeBase()
        let file = try copy(base, as: "hot.sqlite")
        var journal = Data([0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7])
        journal += Data(count: 512 - journal.count)
        try journal.write(to: URL(fileURLWithPath: file.path + "-journal"))
        let before = try digest(file)
        let result = CatalogHealth.check(atPath: file.path)
        print("OBSERVED hot journal: \(result)")
        guard case .damaged(_, let kind) = result else { return XCTFail("expected damaged(.hotJournal), got \(result)") }
        XCTAssertEqual(kind, .hotJournal)
        XCTAssertEqual(try digest(file), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + "-journal"), "the checker must not roll the journal back")
    }

    // MARK: classifier

    func testClassifierMessageMapping() {
        XCTAssertEqual(CatalogHealth.classify(["wrong # of entries in index photo_path"]), .indexOnly)
        XCTAssertEqual(CatalogHealth.classify(["row 5 missing from index photo_path"]), .indexOnly)
        XCTAssertEqual(CatalogHealth.classify(["non-unique entry in index photo_path"]), .indexOnly)
        XCTAssertEqual(CatalogHealth.classify(["Page 12: never used"]), .data)
        XCTAssertEqual(CatalogHealth.classify(["Tree 4 page 9 cell 0: invalid page number 99"]), .data)
        XCTAssertEqual(CatalogHealth.classify(["database disk image is malformed"]), .data)
        XCTAssertEqual(CatalogHealth.classify(["file is not a database"]), .unreadable)
        XCTAssertEqual(CatalogHealth.classify(["unable to open database file"]), .unreadable)
        XCTAssertEqual(CatalogHealth.classify(["\(CatalogHealth.foreignKeyPrefix) table a row 1 references missing b"]), .orphanedRows)
        XCTAssertEqual(CatalogHealth.classify(["something SQLite never said"]), .data, "unknown lines must not understate damage")
        XCTAssertEqual(CatalogHealth.classify(["wrong # of entries in index x", "Page 3: never used"]), .data)
        XCTAssertEqual(CatalogHealth.classify(["\(CatalogHealth.foreignKeyPrefix) t", "wrong # of entries in index x"]), .indexOnly)
        XCTAssertEqual(CatalogHealth.classify(["Page 3: never used", "file is not a database"]), .unreadable)
    }

    func testMessageListIsCapped() {
        let lines = (0..<50).map { "Page \($0): never used" }
        let capped = CatalogHealth.capped(lines)
        XCTAssertEqual(capped.count, CatalogHealth.messageCap + 1)
        XCTAssertEqual(capped.last, "... and 30 more")
        XCTAssertEqual(CatalogHealth.capped(Array(lines.prefix(20))).count, 20)
    }

    // MARK: runtime error classifier

    func testIsCorruption() {
        func err(_ code: ResultCode, _ message: String? = nil) -> DatabaseError { DatabaseError(resultCode: code, message: message) }
        XCTAssertTrue(CatalogErrorClassifier.isCorruption(err(.SQLITE_CORRUPT, "database disk image is malformed")))
        XCTAssertTrue(CatalogErrorClassifier.isCorruption(err(.SQLITE_NOTADB, "file is not a database")))
        XCTAssertTrue(CatalogErrorClassifier.isCorruption(err(ResultCode(rawValue: 11 | (1 << 8)))), "SQLITE_CORRUPT_VTAB")
        XCTAssertTrue(CatalogErrorClassifier.isCorruption(err(ResultCode(rawValue: 11 | (3 << 8)))), "SQLITE_CORRUPT_INDEX")
        XCTAssertFalse(CatalogErrorClassifier.isCorruption(err(.SQLITE_ERROR, "database disk image is malformed")), "text is never consulted")
        XCTAssertFalse(CatalogErrorClassifier.isCorruption(err(.SQLITE_BUSY, "file is not a database")))
        struct AppError: Error { let message = "the stored value is malformed" }
        XCTAssertFalse(CatalogErrorClassifier.isCorruption(AppError()))
        XCTAssertFalse(CatalogErrorClassifier.isCorruption(NSError(domain: "x", code: 11, userInfo: [NSLocalizedDescriptionKey: "database disk image is malformed"])))
        XCTAssertFalse(CatalogErrorClassifier.isCorruption(NSError(domain: "x", code: 1)))
        let others: [ResultCode] = [.SQLITE_CONSTRAINT, .SQLITE_BUSY, .SQLITE_LOCKED, .SQLITE_FULL, .SQLITE_READONLY, .SQLITE_IOERR, .SQLITE_CANTOPEN, .SQLITE_ERROR]
        for code in others {
            XCTAssertFalse(CatalogErrorClassifier.isCorruption(err(code, "x")), "\(code)")
        }
        XCTAssertFalse(CatalogErrorClassifier.isCorruption(err(ResultCode(rawValue: 19 | (8 << 8)), "FOREIGN KEY constraint failed")))
        XCTAssertFalse(CatalogErrorClassifier.isCorruption(err(ResultCode(rawValue: 8 | (3 << 8)), "attempt to write a readonly database")))
    }

    func testIsCorruptionOnRealErrors() async throws {
        let base = try await makeBase()
        let file = try copy(base, as: "constraint.sqlite")
        do {
            try sql(file) { db in
                try db.execute(sql: "INSERT INTO keyword (name, nameKey, createdAt) VALUES ('Dup', 'cat', '2026-01-01 00:00:00')")
            }
            XCTFail("expected a constraint error")
        } catch {
            XCTAssertFalse(CatalogErrorClassifier.isCorruption(error), "\(error)")
        }
        let bad = try copy(base, as: "realcorrupt.sqlite")
        if let (page, size) = try photoLeafPage(bad) {
            try zeroPage(page, pageSize: size, in: bad)
            do {
                _ = try sql(bad) { db in try Row.fetchAll(db, sql: "SELECT * FROM photo") }
                print("OBSERVED full scan over zeroed page raised no error")
            } catch {
                print("OBSERVED real read error: \(error)")
                XCTAssertTrue(CatalogErrorClassifier.isCorruption(error), "\(error)")
            }
        }
        let garbage = url("g2.sqlite")
        try Data(repeating: 9, count: 8192).write(to: garbage)
        do {
            _ = try sql(garbage) { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master") }
            XCTFail("expected an error")
        } catch {
            print("OBSERVED real not-a-database error: \(error)")
            XCTAssertTrue(CatalogErrorClassifier.isCorruption(error), "\(error)")
        }
    }

    // MARK: prune protection

    private func stamped(_ offsetDays: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(offsetDays) * 86_400) }

    private func backupsFolder(_ name: String) throws -> URL {
        let folder = url(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func testPruneKeepsLastValidBackupEvenWhenNewerOnesAreInvalid() async throws {
        let backups = try backupsFolder("Backups")
        let validName = CatalogDatabase.backupFileName(.automatic, at: stamped(0))
        try await makeCatalog(at: backups.appendingPathComponent(validName), photos: 3)
        var invalid: [String] = []
        for day in 1...3 {
            let name = CatalogDatabase.backupFileName(.automatic, at: stamped(day))
            try Data(repeating: 1, count: 6000).write(to: backups.appendingPathComponent(name))
            invalid.append(name)
        }
        XCTAssertEqual(CatalogDatabase.latestValidBackup(in: backups)?.lastPathComponent, validName)
        let removed = CatalogDatabase.pruneBackups(in: backups, keepNewest: 1)
        XCTAssertFalse(removed.contains(validName))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backups.appendingPathComponent(validName).path))
        XCTAssertEqual(Set(removed), Set(invalid.dropLast()), "the older invalid ones are pruned as before")
    }

    func testPruneStillPrunesWhenNewestIsValid() async throws {
        let backups = try backupsFolder("Backups2")
        for day in 0..<3 {
            try await makeCatalog(at: backups.appendingPathComponent(CatalogDatabase.backupFileName(.automatic, at: stamped(day))), photos: 2)
        }
        let removed = CatalogDatabase.pruneBackups(in: backups, keepNewest: 1)
        XCTAssertEqual(removed.count, 2)
        XCTAssertEqual(CatalogDatabase.latestValidBackup(in: backups)?.lastPathComponent, CatalogDatabase.backupFileName(.automatic, at: stamped(2)))
    }

    func testSkipPruneRemovesNothing() async throws {
        let backups = try backupsFolder("Backups3")
        for day in 0..<3 {
            try await makeCatalog(at: backups.appendingPathComponent(CatalogDatabase.backupFileName(.automatic, at: stamped(day))), photos: 2)
        }
        XCTAssertEqual(CatalogDatabase.pruneBackups(in: backups, keepNewest: 1, skipPrune: true), [])
        XCTAssertEqual(((try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? []).count, 3)
    }

    func testLatestValidBackupNilWhenNoneValid() throws {
        let backups = try backupsFolder("Backups4")
        try Data(repeating: 1, count: 5000).write(to: backups.appendingPathComponent(CatalogDatabase.backupFileName(.automatic, at: stamped(1))))
        XCTAssertNil(CatalogDatabase.latestValidBackup(in: backups))
        XCTAssertNil(CatalogDatabase.latestValidBackup(in: url("does-not-exist")))
    }

    // MARK: not corruption (real errors)

    func testMalformedJSONErrorIsNotCorruption() throws {
        let file = url("json.sqlite")
        let queue = try DatabaseQueue(path: file.path)
        do {
            _ = try queue.read { db in try String.fetchOne(db, sql: "SELECT json_extract('{bad', '$.a')") }
            XCTFail("expected a JSON error")
        } catch {
            print("OBSERVED json_extract error: \(error)")
            XCTAssertFalse(CatalogErrorClassifier.isCorruption(error), "\(error)")
        }
    }

    // MARK: could not check

    /// Holds BEGIN EXCLUSIVE on a second connection while `body` runs. Synchronous (GRDB's async overloads would be picked in an async test).
    private func whileExclusivelyLocked<T>(_ file: URL, _ body: () throws -> T) throws -> T {
        let queue = try DatabaseQueue(path: file.path)
        return try queue.writeWithoutTransaction { db in
            try db.execute(sql: "BEGIN EXCLUSIVE")
            defer { try? db.execute(sql: "ROLLBACK") }
            return try body()
        }
    }

    func testBusyDatabaseIsCouldNotCheckNotDamage() async throws {
        let base = try await makeBase()
        let file = try copy(base, as: "busy.sqlite")
        let before = try digest(file)
        let results = try whileExclusivelyLocked(file) { (CatalogHealth.check(atPath: file.path), CatalogHealth.check(atPath: file.path, thorough: true)) }
        print("OBSERVED busy: \(results.0)")
        for result in [results.0, results.1] {
            guard case .couldNotCheck(let reason) = result else { return XCTFail("expected couldNotCheck, got \(result)") }
            XCTAssertFalse(reason.isEmpty)
        }
        XCTAssertEqual(try digest(file), before)
        XCTAssertEqual(CatalogHealth.check(atPath: file.path), .healthy, "healthy again once the lock is released")
    }

    func testOutcomeMappingUsesResultCodesOnly() {
        func err(_ raw: Int32, _ message: String = "x") -> DatabaseError { DatabaseError(resultCode: ResultCode(rawValue: raw), message: message) }
        func outcome(_ error: Error, path: CatalogHealth.PathState = .file, journal: Bool = false) -> CatalogHealth.ErrorMeaning {
            CatalogHealth.outcome(for: error, path: path, journalExists: journal)
        }
        XCTAssertEqual(outcome(err(11)), .damaged(.data))
        XCTAssertEqual(outcome(err(11 | (3 << 8))), .damaged(.data))
        XCTAssertEqual(outcome(err(26)), .damaged(.unreadable))
        XCTAssertEqual(outcome(err(14), path: .missing), .damaged(.unreadable))
        XCTAssertEqual(outcome(err(14), path: .directory), .damaged(.unreadable))
        XCTAssertEqual(outcome(err(14), path: .cannotLook), .couldNotCheck, "a path we cannot look at is not a missing file")
        XCTAssertEqual(outcome(err(14)), .couldNotCheck, "cannot open an existing file: a permission problem, not damage")
        XCTAssertEqual(outcome(err(8 | (3 << 8)), journal: true), .hotJournal)
        XCTAssertEqual(outcome(err(8)), .couldNotCheck)
        for raw in [Int32(5), 6, 10, 7, 3, 13, 8, 1, 19] {
            XCTAssertEqual(outcome(err(raw, "database disk image is malformed; file is not a database")), .couldNotCheck, "code \(raw)")
        }
        struct Other: Error {}
        XCTAssertEqual(outcome(Other()), .couldNotCheck)
    }

    func testUnreadablePermissionsAreCouldNotCheck() async throws {
        let base = try await makeBase()
        let file = try copy(base, as: "noperm.sqlite")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        if FileManager.default.isReadableFile(atPath: file.path) { throw XCTSkip("file is still readable (running as root?)") }
        let result = CatalogHealth.check(atPath: file.path)
        print("OBSERVED unreadable permissions: \(result)")
        guard case .couldNotCheck = result else { return XCTFail("expected couldNotCheck, got \(result)") }
    }

    func testCatalogInsideAnUnsearchableFolderIsCouldNotCheckNotUnreadable() async throws {
        let base = try await makeBase()
        let parent = url("locked-parent")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let file = parent.appendingPathComponent("catalog.sqlite")
        try FileManager.default.copyItem(at: base, to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }
        if FileManager.default.isReadableFile(atPath: parent.path) { throw XCTSkip("folder is still enterable (running as root?)") }
        XCTAssertEqual(CatalogHealth.pathState(of: file.path), .cannotLook)
        let result = CatalogHealth.check(atPath: file.path)
        print("OBSERVED catalog in a mode-000 folder: \(result)")
        guard case .couldNotCheck = result else { return XCTFail("expected couldNotCheck, got \(result)") }
        // A really missing file in a readable folder stays unreadable, and a directory too.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
        XCTAssertEqual(CatalogHealth.pathState(of: file.path), .file)
        XCTAssertEqual(CatalogHealth.pathState(of: parent.appendingPathComponent("nope.sqlite").path), .missing)
        XCTAssertEqual(CatalogHealth.pathState(of: parent.path), .directory)
        XCTAssertEqual(CatalogHealth.pathState(of: file.path + "/inside"), .missing, "ENOTDIR: a file used as a folder")
    }

    // MARK: not a catalog

    func testZeroByteFileIsUnreadableWithClearMessage() throws {
        let file = url("zero.sqlite")
        try Data().write(to: file)
        let result = CatalogHealth.check(atPath: file.path)
        XCTAssertEqual(result, .damaged(messages: [CatalogHealth.noCatalogTablesMessage], kind: .unreadable))
        XCTAssertEqual(try Data(contentsOf: file).count, 0, "the checker must not write into an empty file")
        XCTAssertTrue(CatalogHealth.noCatalogTablesMessage.contains("no catalog tables (photo)"))
    }

    func testValidSQLiteThatIsNotACatalogIsUnreadable() throws {
        let file = url("other.sqlite")
        let queue = try DatabaseQueue(path: file.path)
        try queue.write { try $0.execute(sql: "CREATE TABLE t (a INTEGER); INSERT INTO t VALUES (1)") }
        let before = try digest(file)
        XCTAssertEqual(CatalogHealth.check(atPath: file.path), .damaged(messages: [CatalogHealth.noCatalogTablesMessage], kind: .unreadable))
        XCTAssertEqual(try digest(file), before)
    }

    func testFreshEmptyCatalogIsHealthy() throws {
        let file = url("empty-catalog.sqlite")
        do { _ = try CatalogDatabase(path: file.path) }
        XCTAssertEqual(CatalogHealth.check(atPath: file.path), .healthy)
        XCTAssertEqual(CatalogHealth.check(atPath: file.path, thorough: true), .healthy)
    }

    // MARK: prune refinements

    func testPruneProtectsOnlyDailyManualAndPreMigrationKinds() async throws {
        let backups = try backupsFolder("Backups5")
        let restoreName = CatalogDatabase.backupFileName(.beforeRestore, at: stamped(0))
        try await makeCatalog(at: backups.appendingPathComponent(restoreName), photos: 2)
        for day in 1...2 {
            try Data(repeating: 1, count: 6000).write(to: backups.appendingPathComponent(CatalogDatabase.backupFileName(.beforeRestore, at: stamped(day))))
        }
        XCTAssertNil(CatalogDatabase.latestValidBackup(in: backups), "a -before-restore copy is not a backup to fall back on")
        let removed = CatalogDatabase.pruneBackups(in: backups, keepNewest: 1, safetyKeepAtLeast: 1)
        XCTAssertTrue(removed.contains(restoreName), "no protection for a safety-kind leftover")
        for kind in [CatalogBackupKind.automatic, .manual, .preMigration] {
            let folder = try backupsFolder("Backups-\(kind.rawValue)")
            let validName = CatalogDatabase.backupFileName(kind, at: stamped(0))
            try await makeCatalog(at: folder.appendingPathComponent(validName), photos: 2)
            try Data(repeating: 1, count: 6000).write(to: folder.appendingPathComponent(CatalogDatabase.backupFileName(kind, at: stamped(1))))
            XCTAssertEqual(CatalogDatabase.latestValidBackup(in: folder)?.lastPathComponent, validName)
            XCTAssertFalse(CatalogDatabase.pruneBackups(in: folder, keepNewest: 1, safetyKeepAtLeast: 1).contains(validName), kind.rawValue)
        }
    }

    func testKnownValidSkipsTheIntegrityCheck() async throws {
        let backups = try backupsFolder("Backups6")
        // A file that would FAIL inspectCatalogFile, declared known-valid: accepted as is (proves no second inspection happens),
        // while without the hint the same folder reports no valid backup.
        let name = CatalogDatabase.backupFileName(.automatic, at: stamped(3))
        let file = backups.appendingPathComponent(name)
        try Data(repeating: 1, count: 6000).write(to: file)
        XCTAssertNil(CatalogDatabase.latestValidBackup(in: backups))
        XCTAssertEqual(CatalogDatabase.latestValidBackup(in: backups, knownValid: file)?.lastPathComponent, name)
        XCTAssertNil(CatalogDatabase.latestValidBackup(in: backups, knownValid: url("elsewhere/\(name)")), "a hint for a file in another folder changes nothing")
        let older = backups.appendingPathComponent(CatalogDatabase.backupFileName(.automatic, at: stamped(1)))
        try await makeCatalog(at: older, photos: 1)
        let removed = CatalogDatabase.pruneBackups(in: backups, keepNewest: 1, knownValid: file)
        XCTAssertEqual(removed, [older.lastPathComponent], "the hinted newest is kept; the older valid one is pruned normally")
    }
}

import XCTest
@testable import PhotoApp

@MainActor
final class CatalogModelWatchedFoldersTests: XCTestCase {
    private var suite = ""

    override func tearDown() async throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func makeModel() throws -> CatalogModel {
        let db = try CatalogDatabase(inMemory: true)
        suite = "CatalogModelWatchedFoldersTests-\(UUID().uuidString)"
        return CatalogModel(database: db, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { XCTFail("timed out: \(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testTurningOnIsRefusedForAFolderThatIsNotACoveredFolderCollection() throws {
        let model = try makeModel()
        model.setWatchingFolder("/tmp/not-a-collection", true)
        XCTAssertTrue(model.watchedFolderPaths.isEmpty)
        XCTAssertEqual(AppPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))).watchedFolderPaths, [])
        XCTAssertFalse(model.isWatchInactive("/tmp/not-a-collection"))
    }

    func testQueueIsKeptWhileBusyWithOneRetryThenDrainedOnce() async throws {
        let model = try makeModel()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-drain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("new.jpg")
        try Data([1, 2, 3]).write(to: file)

        model.watchedFolders.retryDelay = 0.05
        model.watchedFolderPaths = [dir.path]
        model.xmpBusy = true   // a file tool is busy

        model.watchedFilesArrived([file], in: dir.path)
        XCTAssertEqual(model.watchedFolders.queue[dir.path]?.count, 1, "kept, not dropped")
        let retry = model.watchedFolders.retryTask
        XCTAssertNotNil(retry)
        model.watchedFilesArrived([], in: dir.path)
        model.drainWatchedQueue()
        XCTAssertEqual(model.watchedFolders.queue[dir.path]?.count, 1)
        XCTAssertTrue(model.watchedFolders.retryTask == retry, "still the single pending retry, not a second one")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.watchedFolders.queue[dir.path]?.count, 1, "still busy: still queued")
        let rowsWhileBusy = try await model.database?.photoCount()
        XCTAssertEqual(rowsWhileBusy, 0)

        model.xmpBusy = false
        try await waitUntil("queue drained") { model.watchedFolders.queue.isEmpty && !model.watchedFolders.isDraining }
        try await waitUntil("photo registered") { model.photoCount == 1 }
        let posted = model.postedFeedback.filter { $0.kind == .done }
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted.first?.message, "Added 1 new photo to \u{201C}\(dir.lastPathComponent)\u{201D}")
    }

    func testReportBeforeTheWatcherIsInstalledIsKeptButAStrangerTokenIsIgnored() throws {
        let model = try makeModel()
        let path = "/tmp/watch-starting-\(UUID().uuidString)"
        model.watchedFolderPaths = [path]
        model.xmpBusy = true   // keep it queued instead of draining
        let token = UUID()
        model.watchedFolders.startingTokens[path] = token   // start attempt in flight, not yet installed
        model.watchedFilesArrived([URL(fileURLWithPath: path + "/a.jpg")], in: path, token: token)
        XCTAssertEqual(model.watchedFolders.queue[path]?.map(\.path), [path + "/a.jpg"], "caller's spelling, not lost")
        model.watchedFilesArrived([URL(fileURLWithPath: path + "/b.jpg")], in: path, token: UUID())
        XCTAssertEqual(model.watchedFolders.queue[path]?.count, 1, "a report from an unrelated watcher is still ignored")
    }

    func testFilesOfAnAbsentFolderAreKeptBoundedAndComeBackWhenItReturns() async throws {
        let model = try makeModel()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-away-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        model.watchedFolderPaths = [dir.path]   // the folder does not exist: an unmounted volume
        let files = (0..<(WatchedFolderCenter.maxAwayFiles + 20)).map { dir.appendingPathComponent("p\($0).jpg") }
        model.watchedFilesArrived(files + [files[0]], in: dir.path)
        try await waitUntil("moved to away") { model.watchedFolders.queue.isEmpty && !model.watchedFolders.isDraining }
        XCTAssertEqual(model.watchedFolders.away[dir.path]?.count, WatchedFolderCenter.maxAwayFiles, "bounded, no duplicates")
        XCTAssertEqual(model.watchedFolders.away[dir.path]?.first?.path, files[0].path)

        // It returns with one real photo among the kept names: that one is imported, the vanished names are not.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: files[0])
        model.restoreAwayFiles(for: dir.path)
        try await waitUntil("photo registered") { model.photoCount == 1 }
        XCTAssertNil(model.watchedFolders.away[dir.path])
    }

    func testTurningTheWatchOffForgetsQueuedAndAwayFiles() throws {
        let model = try makeModel()
        let path = "/tmp/watch-off-\(UUID().uuidString)"
        model.watchedFolderPaths = [path]
        model.watchedFolders.queue[path] = [URL(fileURLWithPath: path + "/a.jpg")]
        model.watchedFolders.away[path] = [URL(fileURLWithPath: path + "/b.jpg")]
        model.setWatchingFolder(path, false)
        XCTAssertNil(model.watchedFolders.queue[path])
        XCTAssertNil(model.watchedFolders.away[path])
        XCTAssertFalse(model.isWatchingFolder(path))
    }

    func testTheUnusedStopAllEntryPointIsGone() throws {
        let source = try String(contentsOfFile: #filePath.replacingOccurrences(of: "Tests/CatalogTests/CatalogModelWatchedFoldersTests.swift", with: "Sources/UI/CatalogModel+WatchedFolders.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("func stopWatchedFolders"), "deleted 2026-12-11: nothing called it; turning a watch off stops that watcher")
    }
}

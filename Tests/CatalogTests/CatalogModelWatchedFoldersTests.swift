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
}

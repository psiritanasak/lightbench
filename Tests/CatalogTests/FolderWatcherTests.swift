import XCTest
@testable import PhotoApp

final class FolderWatcherTests: XCTestCase {
    // MARK: pure rules

    func testFilterAcceptsPhotosAndRejectsEverythingTheAppOrFinderWrites() {
        func ok(_ name: String) -> Bool { WatchedFileFilter.isCandidate(URL(fileURLWithPath: "/tmp/x/\(name)")) }
        XCTAssertTrue(ok("a.jpg"))
        XCTAssertTrue(ok("A.JPEG"))
        XCTAssertTrue(ok("b.heic"))
        XCTAssertFalse(ok(".DS_Store"))
        XCTAssertFalse(ok(".photoapp-rename-abc-1-a.jpg"))
        XCTAssertFalse(ok("a.jpg.photoapp.json"))
        XCTAssertFalse(ok("a.jpg.xmp"))
        XCTAssertFalse(ok("a.xmp"))
        XCTAssertFalse(ok("notes.txt"))
        XCTAssertFalse(ok("a.jpg.part"))
        XCTAssertFalse(ok("._a.jpg"))
    }

    func testStabilityNeedsTwoEqualLooks() {
        let t = Date(timeIntervalSince1970: 1000)
        let a = WatchedFileStability.Snapshot(size: 10, modified: t)
        let b = WatchedFileStability.Snapshot(size: 20, modified: t)
        XCTAssertEqual(WatchedFileStability.decide(previous: nil, current: a), .wait)
        XCTAssertEqual(WatchedFileStability.decide(previous: a, current: b), .wait)
        XCTAssertEqual(WatchedFileStability.decide(previous: a, current: a), .ready)
        XCTAssertEqual(WatchedFileStability.decide(previous: a, current: nil), .gone)
        let empty = WatchedFileStability.Snapshot(size: 0, modified: t)
        XCTAssertEqual(WatchedFileStability.decide(previous: empty, current: empty), .wait)
    }

    func testToastText() {
        XCTAssertNil(WatchedFolderToastText.message([]))
        XCTAssertNil(WatchedFolderToastText.message([("A", 0)]))
        XCTAssertEqual(WatchedFolderToastText.message([("Trip", 3)]), "Added 3 new photos to \u{201C}Trip\u{201D}")
        XCTAssertEqual(WatchedFolderToastText.message([("Trip", 1)]), "Added 1 new photo to \u{201C}Trip\u{201D}")
        XCTAssertEqual(WatchedFolderToastText.message([("A", 2), ("B", 1), ("C", 0)]),
                       "Added 3 new photos (2 to \u{201C}A\u{201D}, 1 to \u{201C}B\u{201D})")
    }

    func testWatchedSetPersistenceRoundTripAndTolerance() {
        let name = "FolderWatcherTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertEqual(prefs.watchedFolderPaths, [])
        prefs.watchedFolderPaths = ["/b", "/a", "/a", ""]
        XCTAssertEqual(AppPreferences(defaults: defaults).watchedFolderPaths, ["/a", "/b"])
        defaults.set(42, forKey: AppPreferences.Key.watchedFolderPaths)
        XCTAssertEqual(prefs.watchedFolderPaths, [])
        defaults.set([1, 2], forKey: AppPreferences.Key.watchedFolderPaths)
        XCTAssertEqual(prefs.watchedFolderPaths, [])
    }

    // MARK: real directory

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        private var calls = 0
        func add(_ new: [URL]) { lock.lock(); urls += new; calls += 1; lock.unlock() }
        var snapshot: (urls: [URL], calls: Int) { lock.lock(); defer { lock.unlock() }; return (urls, calls) }
    }

    func testNewJpegIsReportedOnceAfterItStabilises() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let existing = dir.appendingPathComponent("old.jpg")
        try Data([1, 2, 3]).write(to: existing)

        let collector = Collector()
        let watcher = FolderWatcher(folder: dir, debounce: 0.2, onReady: { collector.add($0) })
        XCTAssertTrue(watcher.start())
        defer { watcher.stop() }

        let fresh = dir.appendingPathComponent("new.jpg")
        try Data([9, 9, 9, 9]).write(to: fresh)
        try Data([1]).write(to: dir.appendingPathComponent(".DS_Store"))
        try Data([1]).write(to: dir.appendingPathComponent("new.jpg.xmp"))

        let deadline = Date().addingTimeInterval(5)
        while collector.snapshot.calls == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        Thread.sleep(forTimeInterval: 1.0)  // several more debounce periods: it must not be reported again
        let seen = collector.snapshot
        XCTAssertEqual(seen.calls, 1)
        XCTAssertEqual(seen.urls.map(\.lastPathComponent), ["new.jpg"])
    }

    func testFolderDisappearingStopsTheWatcherOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-gone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let gone = expectation(description: "gone")
        gone.assertForOverFulfill = true
        let watcher = FolderWatcher(folder: dir, debounce: 0.1, onReady: { _ in }, onGone: { gone.fulfill() })
        XCTAssertTrue(watcher.start())
        defer { watcher.stop() }
        try FileManager.default.removeItem(at: dir)
        wait(for: [gone], timeout: 5)
    }
}

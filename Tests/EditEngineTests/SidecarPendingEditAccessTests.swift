import XCTest
@testable import PhotoApp

@MainActor
final class SidecarPendingEditAccessTests: XCTestCase {
    private let key = "PhotoApp.sidecarFolderBookmarks"

    func testAStaleBookmarkIsDeniedButNeverForgotten() async throws {
        let suite = "SidecarPendingEditAccessTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("spea-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defaults.set([folder.path: Data("not a bookmark".utf8)], forKey: key)

        let access = SidecarFolderAccess(defaults: defaults)
        let adapter = SidecarPendingEditAccess(access: access)
        let grant = await adapter.beginAccess(toFolder: folder)
        XCTAssertFalse(grant.isGranted)
        XCTAssertNotNil((defaults.dictionary(forKey: key) ?? [:])[folder.path], "a headless pass must not delete the stored permission")

        // Control: the interactive resolver still self-heals.
        XCTAssertNil(access.resolvedURL(for: folder))
        XCTAssertNil((defaults.dictionary(forKey: key) ?? [:])[folder.path])
    }

    func testTheCatalogsOpenFolderCountsAsGranted() async throws {
        let suite = "SidecarPendingEditAccessTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory
        let adapter = SidecarPendingEditAccess(access: SidecarFolderAccess(defaults: defaults), isCatalogFolderActive: { $0 == folder })
        let grant = await adapter.beginAccess(toFolder: folder)
        XCTAssertTrue(grant.isGranted)
        grant.end()
    }
}

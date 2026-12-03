import XCTest
@testable import PhotoApp

/// `URL.coversAccess(to:)` is pure comparison logic pulled out specifically
/// so it's directly testable — the rest of `SidecarFolderAccess`
/// (`NSOpenPanel`, `UserDefaults`) stays untested by this codebase's own
/// established precedent for `@MainActor`/file-I/O-driven types.
final class SidecarFolderAccessTests: XCTestCase {
    func testIdenticalURLsCoverEachOther() {
        let url = URL(fileURLWithPath: "/tmp/Photos")
        XCTAssertTrue(url.coversAccess(to: url))
    }

    func testDifferentSiblingFoldersDoNotCoverEachOther() {
        XCTAssertFalse(
            URL(fileURLWithPath: "/tmp/Photos").coversAccess(to: URL(fileURLWithPath: "/tmp/OtherPhotos"))
        )
    }

    /// The exact real-world case `coversAccess(to:)` exists to handle
    /// correctly: `/tmp` is itself a symlink to `/private/tmp` on macOS —
    /// a naive `.path ==` would wrongly report these as unrelated.
    func testSymlinkedPathsCoverEachOther() {
        XCTAssertTrue(
            URL(fileURLWithPath: "/tmp").coversAccess(to: URL(fileURLWithPath: "/private/tmp"))
        )
    }

    func testCaseInsensitiveMatch() {
        XCTAssertTrue(
            URL(fileURLWithPath: "/tmp/Photos").coversAccess(to: URL(fileURLWithPath: "/tmp/photos"))
        )
    }

    func testCompletelyUnrelatedPathsDoNotCoverEachOther() {
        XCTAssertFalse(
            URL(fileURLWithPath: "/tmp/Photos").coversAccess(to: URL(fileURLWithPath: "/Users/someone/Pictures"))
        )
    }

    /// The real-world pattern this comparison must NOT break — reviewer-
    /// caught: an earlier version of this comparison
    /// required an exact match, which broke the already-shipped "grant a
    /// parent folder once" pattern `ImageDocumentModel`'s own sidecar
    /// saves already rely on. A folder's own security scope legitimately
    /// extends to every descendant.
    func testAncestorFolderCoversADescendant() {
        XCTAssertTrue(
            URL(fileURLWithPath: "/tmp/Library").coversAccess(to: URL(fileURLWithPath: "/tmp/Library/2024/Trip"))
        )
    }

    /// The mirror-image direction must NOT hold — a child folder's grant
    /// does not cover its own parent (you can't write to a folder you
    /// were never actually given access to just because you have access
    /// to something inside it).
    func testDescendantFolderDoesNotCoverItsAncestor() {
        XCTAssertFalse(
            URL(fileURLWithPath: "/tmp/Library/2024/Trip").coversAccess(to: URL(fileURLWithPath: "/tmp/Library"))
        )
    }

    /// Pins the component-wise (not raw string prefix) comparison —
    /// reviewer-caught: a naive `hasPrefix` check would wrongly treat
    /// `/tmp/Photo` as covering `/tmp/Photos`, since the STRING "Photo"
    /// is a prefix of the string "Photos", even though `Photo` and
    /// `Photos` are two distinct SIBLING folders with no ancestor
    /// relationship at all.
    func testSimilarlyNamedSiblingIsNotMistakenForAnAncestor() {
        XCTAssertFalse(
            URL(fileURLWithPath: "/tmp/Photo").coversAccess(to: URL(fileURLWithPath: "/tmp/Photos/2024"))
        )
    }

    // MARK: - resolvedURL self-healing

    /// Reviewer-caught: every WRITE
    /// path into `folderBookmarks` now refuses to persist a mismatched
    /// bookmark (see `resolveOrRequest`'s own doc comment) — but that
    /// guard didn't always exist, so a real user's `UserDefaults` can
    /// already contain an entry saved by older code (or a folder that
    /// was later moved/renamed out from under its own bookmark).
    /// `resolvedURL` itself must refuse to trust ANY stored entry that
    /// doesn't actually cover the folder it's filed under, not just rely
    /// on every future write being correct — otherwise a single piece of
    /// stale data locks that folder out permanently, with no panel and no
    /// recovery short of clearing `UserDefaults` by hand. Seeds the
    /// mismatch directly into an isolated `UserDefaults` suite (the only
    /// way to simulate pre-existing bad data — `resolveOrRequest`'s own
    /// write path can no longer produce one).
    @MainActor
    func testResolvedURLDropsAndSelfHealsAMismatchedStoredBookmark() throws {
        let suiteName = "SidecarFolderAccessTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // A REAL, validly-resolvable bookmark — for `realFolder` — but
        // deliberately stored under a DIFFERENT, unrelated folder's key,
        // simulating exactly the stale/mismatched data this fix guards
        // against.
        let realFolder = FileManager.default.temporaryDirectory
        let bookmarkData = try realFolder.bookmarkData(
            options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
        )
        let requestedFolder = URL(fileURLWithPath: "/tmp/unrelated-folder-\(UUID().uuidString)")
        // Matches `SidecarFolderAccess`'s own private storage key/shape
        // exactly (`folderBookmarksDefaultsKey`/`folderBookmarks`) — there's
        // no other seam to inject pre-existing "bad" data through, since
        // this type's own write path can no longer produce it.
        defaults.set([requestedFolder.path: bookmarkData], forKey: "PhotoApp.sidecarFolderBookmarks")

        let folderAccess = SidecarFolderAccess(defaults: defaults)
        let resolved = folderAccess.resolvedURL(for: requestedFolder)

        XCTAssertNil(resolved, "a bookmark that doesn't cover the folder it's filed under must never be trusted")
        let remaining = defaults.dictionary(forKey: "PhotoApp.sidecarFolderBookmarks") as? [String: Data] ?? [:]
        XCTAssertNil(remaining[requestedFolder.path], "the mismatched entry must be dropped, so the NEXT call re-prompts instead of repeating the same silent failure")
    }

    // MARK: Resolving a bookmark never mounts anything

    /// A bookmark that fails to resolve because its VOLUME is not mounted is "the drive is away": it is kept, never forgotten.
    func testABookmarkOnAnUnmountedVolumeIsNotForgotten() {
        XCTAssertFalse(SidecarFolderAccess.forgetsBookmark(whenResolveFails: "/Volumes/Gone/Photos", isMounted: { _ in false }))
    }

    func testABookmarkOnAMountedVolumeMayStillBeForgotten() {
        var asked: [String] = []
        XCTAssertTrue(SidecarFolderAccess.forgetsBookmark(whenResolveFails: "/Volumes/Card/DCIM", isMounted: { asked.append($0); return true }))
        XCTAssertEqual(asked, ["/Volumes/Card/DCIM"])
    }

    // MARK: Is a folder's volume mounted? (the kernel mount table, never a stat of the volume)

    func testTheStartupVolumeIsAlwaysMounted() {
        XCTAssertTrue(SidecarFolderAccess.volumeIsMounted(forFolder: "/Users/me/Pictures", mounts: []))
    }

    func testAVolumeIsMountedOnlyWhenItIsInTheMountTable() {
        let table = [ProbeVolume.Mount(mountPoint: "/Volumes/Card", isLocal: true)]
        XCTAssertTrue(SidecarFolderAccess.volumeIsMounted(forFolder: "/Volumes/Card/DCIM/100", mounts: table))
        XCTAssertTrue(SidecarFolderAccess.volumeIsMounted(forFolder: "/Volumes/CARD/DCIM", mounts: table), "volume names compare without case")
        XCTAssertFalse(SidecarFolderAccess.volumeIsMounted(forFolder: "/Volumes/Gone/DCIM", mounts: table))
    }

    /// A mount nested under a plain /Volumes folder (Time Machine snapshots mount inside `.timemachine`) is a mounted volume.
    func testAMountNestedUnderTheVolumeFolderCounts() {
        let table = [ProbeVolume.Mount(mountPoint: "/Volumes/.timemachine/ABC123/2026-12-03-101010.backup", isLocal: false)]
        XCTAssertTrue(SidecarFolderAccess.volumeIsMounted(forFolder: "/Volumes/.timemachine/ABC123/2026-12-03-101010.backup/Photos", mounts: table))
    }

    /// An unreadable (empty) mount table fails open: a real table always contains "/".
    func testAnEmptyMountTableFailsOpen() {
        XCTAssertTrue(SidecarFolderAccess.volumeIsMounted(forFolder: "/Volumes/Anything/Photos", mounts: []))
    }

    /// XMP, Trash and Paste name the drive that was not connected instead of a bare "skipped".
    func testBatchSummariesNameTheDriveThatWasNotConnected() {
        var xmp = XMPModel.Result(kind: .write)
        xmp.awayDrives = ["Card", "NAS"]
        XCTAssertTrue(XMPModel.summary(xmp).contains("drive not connected: Card, NAS"))
        var trash = TrashModel.Result()
        trash.awayDrives = ["Card"]
        XCTAssertTrue(TrashModel.summary(trash).contains("drive not connected: Card"))
        XCTAssertTrue(PasteSettingsModel.summary(written: 1, unchanged: 0, skipped: 2, failed: 0, awayDrives: ["Card"]).contains("drive not connected: Card"))
        XCTAssertFalse(PasteSettingsModel.summary(written: 1, unchanged: 0, skipped: 0, failed: 0).contains("not connected"))
    }

    /// A leftover EMPTY folder under /Volumes (an unclean eject) is not a mounted volume: it exists on disk but is not in the mount table.
    func testALeftoverEmptyFolderIsNotAMountedVolume() {
        // The rule is "in the mount table", not "exists on disk": a table that lacks the name says not mounted whatever is on disk.
        let name = "LeftoverForTest-\(UUID().uuidString)"
        XCTAssertFalse(SidecarFolderAccess.volumeIsMounted(forFolder: "/Volumes/\(name)/Photos", mounts: [ProbeVolume.Mount(mountPoint: "/Volumes/Other", isLocal: true)]))
    }

    /// A drive that is away gives a clear failure and NO panel (a panel could only point at a folder that does not exist); every caller
    /// shows `error.localizedDescription` and none remembers it as a decline.
    @MainActor
    func testAnAwayDriveFailsWithAMessageAndShowsNoPanel() throws {
        let suite = "away-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let access = SidecarFolderAccess(defaults: defaults)
        let folder = URL(fileURLWithPath: "/Volumes/GoneDriveForAwayTest-\(UUID().uuidString)/Photos")
        switch access.resolveOrRequest(for: folder, message: "unused") {
        case .failed(let error):
            let away = try XCTUnwrap(error as? SidecarFolderAccess.VolumeAwayError)
            XCTAssertEqual(away.folderName, "Photos")
            XCTAssertTrue(away.localizedDescription.contains("isn\u{2019}t connected"))
        case .granted, .declined:
            XCTFail("an away drive must be a failure, never a panel outcome")
        }
    }

    /// Every bookmark resolution in the app passes `.withoutMounting` (a disk image or a NAS must never be mounted just to resolve a
    /// saved permission), except Export's, which resolves a bookmark made a moment earlier from the panel's own folder.
    func testEveryBookmarkResolutionIsWithoutMounting() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" && url.lastPathComponent != "ExportModel.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            var from = text.startIndex
            while let range = text.range(of: "resolvingBookmarkData", range: from..<text.endIndex) {
                let window = text[range.lowerBound..<(text.index(range.lowerBound, offsetBy: 260, limitedBy: text.endIndex) ?? text.endIndex)]
                if !window.contains("withoutMounting") { offenders.append(url.lastPathComponent) }
                from = range.upperBound
            }
        }
        XCTAssertEqual(offenders, [], "a bookmark resolution without .withoutMounting can mount a disk image or reconnect a share")
    }

    /// A volume mounted later: an unresolvable bookmark (here garbage data) is kept, nothing becomes active, no panel is shown; the call
    /// also exists in the mount handler.
    @MainActor
    func testReactivationKeepsAnUnresolvableBookmarkAndActivatesNothing() async throws {
        let suite = "reactivate-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = CatalogModel(database: try CatalogDatabase(inMemory: true), defaults: defaults)
        let root = "/Volumes/GoneForReactivationTest/Photos"
        catalog.folderBookmarks = [root: Data([1, 2, 3])]
        await catalog.reactivateInactiveFolders()
        XCTAssertNotNil(catalog.folderBookmarks[root], "never deleted because a drive is away")
        XCTAssertFalse(catalog.activeFolders.contains(root))
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/UI/CatalogModel+SmartPreviews.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("await self.reactivateInactiveFolders()"), "the mount handler re-activates folders first")
    }

    /// A bookmark of ANOTHER folder stored under a path (what a moved or renamed folder leaves behind) must never be activated by the
    /// mount handler, and must stay stored.
    @MainActor
    func testReactivationNeverActivatesABookmarkThatDoesNotCoverItsFolder() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("reactivate-\(UUID().uuidString)")
        let oldPlace = base.appendingPathComponent("Old"), newPlace = base.appendingPathComponent("New")
        try FileManager.default.createDirectory(at: oldPlace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newPlace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bookmark = try newPlace.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let suite = "reactivate-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = CatalogModel(database: try CatalogDatabase(inMemory: true), defaults: defaults)
        catalog.folderBookmarks = [oldPlace.path: bookmark]
        await catalog.reactivateInactiveFolders()
        XCTAssertFalse(catalog.activeFolders.contains(oldPlace.path), "the bookmark resolves to the other folder: it grants nothing here")
        XCTAssertEqual(catalog.folderBookmarks[oldPlace.path], bookmark, "and it is not overwritten or deleted")
    }

    /// The on-demand recovery (`ensureAccessActive` -> silent/prompting reacquire) has the same rule: a bookmark that resolves to
    /// another folder is never activated for this one nor stored over.
    @MainActor
    func testRecoveryNeverActivatesABookmarkThatDoesNotCoverItsFolder() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("recover-\(UUID().uuidString)")
        let oldPlace = base.appendingPathComponent("Old"), newPlace = base.appendingPathComponent("New")
        try FileManager.default.createDirectory(at: oldPlace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newPlace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bookmark = try newPlace.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let suite = "recover-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = CatalogModel(database: try CatalogDatabase(inMemory: true), defaults: defaults)
        catalog.folderBookmarks = [oldPlace.path: bookmark]
        catalog.readabilityProbe = { _ in .sandboxDenied }
        catalog.folderReGrantPrompt = { _ in nil } // the user declines: nothing else may grant access
        await catalog.ensureAccessActive(forPhotoAt: oldPlace.appendingPathComponent("a.jpg").path)
        XCTAssertFalse(catalog.activeFolders.contains(oldPlace.path))
        XCTAssertEqual(catalog.folderBookmarks[oldPlace.path], bookmark)
    }
}

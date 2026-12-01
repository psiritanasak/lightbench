import XCTest
@testable import PhotoApp

final class LibraryInfoPanelContentTests: XCTestCase {
    private func photo(rating: Int = 3, flag: FlagStatus = .picked, label: ColorLabel = .blue, version: String? = nil) -> Photo {
        var p = Photo(id: 1, path: "/Users/x/Pictures/Trip/IMG_0001.NEF", filename: "IMG_0001.NEF", fileSize: 24_000_000, importedAt: Date())
        p.rating = rating; p.flagStatus = flag; p.colorLabel = label
        if let version { p.versionKey = "k"; p.versionName = version }
        return p
    }

    private func metadata() -> PhotoMetadata {
        PhotoMetadata(photoId: 1, fileSize: 24_000_000, mtime: 0, readerRevision: PhotoMetadata.currentReaderRevision,
                      captureDate: 1_700_000_000, iso: 800, cameraMake: "NIKON CORPORATION", cameraModel: "NIKON D610", lens: "50mm f/1.8",
                      focalLength: 50, aperture: 1.8, shutter: 0.004, pixelWidth: 6016, pixelHeight: 4016, orientation: 1, scannedAt: Date())
    }

    func testNoPhotoMeansNoContent() {
        XCTAssertNil(LibraryInfoPanelContent.make(photo: nil, metadata: nil, info: nil, keywords: [], isMissing: false))
    }

    func testAFullyKnownPhoto() throws {
        let content = try XCTUnwrap(LibraryInfoPanelContent.make(photo: photo(), metadata: metadata(),
                                                                 info: PhotoInfo(title: "Dusk", caption: "Harbour"), keywords: ["boat", "sea"], isMissing: false))
        XCTAssertEqual(content.fileName, "IMG_0001.NEF")
        XCTAssertEqual(content.folderPath, "/Users/x/Pictures/Trip")
        XCTAssertEqual(content.metadataState, .ready)
        XCTAssertEqual(content.captureLine, "2023-11-14 22:13")
        XCTAssertEqual(content.exposureLine, "ISO 800 · 50 mm · f/1.8 · 1/250 s")
        XCTAssertEqual(content.dimensionsLine, "6016 × 4016 · 24.2 MP")
        XCTAssertEqual(content.cameraLine, "NIKON D610 · 50mm f/1.8")
        XCTAssertNotNil(content.fileSizeLine)
        XCTAssertEqual([content.rating, content.flag.rawValue, content.label.rawValue], [3, 1, 4])
        XCTAssertEqual(content.keywords, ["boat", "sea"])
        XCTAssertEqual([content.title, content.caption], ["Dusk", "Harbour"])
    }

    func testMetadataNotReadYetIsReadingNotBlank() throws {
        let content = try XCTUnwrap(LibraryInfoPanelContent.make(photo: photo(), metadata: nil, info: nil, keywords: [], isMissing: false))
        XCTAssertEqual(content.metadataState, .reading)
        XCTAssertNil(content.exposureLine); XCTAssertNil(content.dimensionsLine)
        XCTAssertEqual([content.title, content.caption], ["", ""])
    }

    func testAMissingFileIsUnavailableEvenWithOldMetadata() throws {
        let content = try XCTUnwrap(LibraryInfoPanelContent.make(photo: photo(), metadata: metadata(), info: nil, keywords: [], isMissing: true))
        XCTAssertEqual(content.metadataState, .unavailable)
        XCTAssertTrue(content.isMissing)
        // The last-known EXIF lines are KEPT for a missing file (still useful); the state says they may be stale.
        XCTAssertEqual(content.dimensionsLine, "6016 × 4016 · 24.2 MP")
    }

    func testVirtualCopyNameAndRatingClamp() throws {
        let content = try XCTUnwrap(LibraryInfoPanelContent.make(photo: photo(rating: 99, version: "Copy 1"), metadata: nil, info: nil, keywords: [], isMissing: false))
        XCTAssertEqual(content.fileName, "IMG_0001.NEF (Copy 1)")
        XCTAssertEqual(content.rating, 5)
    }

    func testDimensionsSwapForARotatedOrientationAndRejectBadValues() {
        XCTAssertEqual(LibraryInfoPanelContent.dimensionsText(width: 4000, height: 3000, orientation: 6), "3000 × 4000 · 12.0 MP")
        XCTAssertEqual(LibraryInfoPanelContent.dimensionsText(width: 4000, height: 3000, orientation: 4), "4000 × 3000 · 12.0 MP")
        XCTAssertEqual(LibraryInfoPanelContent.dimensionsText(width: 4000, height: 3000, orientation: 5), "3000 × 4000 · 12.0 MP")
        XCTAssertEqual(LibraryInfoPanelContent.dimensionsText(width: 4000, height: 3000, orientation: 8), "3000 × 4000 · 12.0 MP")
        XCTAssertEqual(LibraryInfoPanelContent.dimensionsText(width: 4000, height: 3000, orientation: nil), "4000 × 3000 · 12.0 MP")
        XCTAssertNil(LibraryInfoPanelContent.dimensionsText(width: 0, height: 3000, orientation: 1))
        XCTAssertNil(LibraryInfoPanelContent.dimensionsText(width: nil, height: 3000, orientation: 1))
    }

    func testCaptureTextIsUTCDigitsAndRejectsGarbage() {
        XCTAssertEqual(LibraryInfoPanelContent.captureText(0), "1970-01-01 00:00")
        XCTAssertNil(LibraryInfoPanelContent.captureText(nil))
        XCTAssertNil(LibraryInfoPanelContent.captureText(.nan))
        XCTAssertNil(LibraryInfoPanelContent.captureText(1e300))
    }

    // MARK: Toggle plumbing (batch 2)

    func testTheInfoPanelToggleIsLibraryOnlyAndNeedsNoModal() {
        var c = ViewCommandContext()
        c.mode = .library
        XCTAssertTrue(ViewCommandRules.isEnabled(.toggleInfoPanel, context: c))
        c.modalUp = true
        XCTAssertFalse(ViewCommandRules.isEnabled(.toggleInfoPanel, context: c))
        c.modalUp = false; c.mode = .editor
        XCTAssertFalse(ViewCommandRules.isEnabled(.toggleInfoPanel, context: c))
        c.mode = .cull
        XCTAssertFalse(ViewCommandRules.isEnabled(.toggleInfoPanel, context: c))
        c.mode = .library; c.infoPanelVisible = true
        XCTAssertTrue(ViewCommandRules.isChecked(.toggleInfoPanel, context: c))
    }

    func testTheOpenStateIsRememberedAndDefaultsToHidden() throws {
        let name = "InfoPanelPrefs-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let prefs = AppPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        XCTAssertFalse(prefs.libraryInfoPanelVisible)
        prefs.libraryInfoPanelVisible = true
        XCTAssertTrue(prefs.libraryInfoPanelVisible)
    }

    func testThePanelReadsKeywordsPerVersionNotFromTheMaster() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/UI/LibraryInfoPanelView.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("catalog.keywords(for: photo)"), "a virtual copy shows its OWN keywords")
        XCTAssertFalse(text.contains("keywordIDsByPhotoID"))
    }
}

final class LibraryInfoPanelEditingTests: XCTestCase {
    func testEnabledInTheIdleLibrary() {
        XCTAssertTrue(LibraryInfoPanelEditing.isEnabled(context: PhotoActionContext(), isShown: true))
    }

    func testEveryBusyGateTurnsTheControlsOff() {
        let gates: [(String, (inout PhotoActionContext) -> Void)] = [
            ("editor", { $0.mode = .editor }), ("cull", { $0.mode = .cull }), ("trash", { $0.trashBusy = true }),
            ("merge", { $0.mergeBusy = true }), ("fileTool", { $0.fileToolBusy = true }), ("export", { $0.exportActive = true }),
            ("paste", { $0.pastePending = true }), ("renameWorking", { $0.renameWorking = true }), ("renameSheet", { $0.renameSheet = true }),
            ("keywords", { $0.keywordSheetOpen = true }), ("info", { $0.infoSheetOpen = true }), ("duplicates", { $0.duplicatesSheetOpen = true }),
            ("people", { $0.peopleSheetOpen = true }), ("autoStack", { $0.autoStackSheetOpen = true }), ("popover", { $0.editorPopoverOpen = true })
        ]
        for (name, apply) in gates {
            var context = PhotoActionContext()
            apply(&context)
            XCTAssertFalse(LibraryInfoPanelEditing.isEnabled(context: context, isShown: true), name)
        }
    }

    func testItIsExactlyTheCellMenuGateOverTheSameContexts() {
        var contexts = [PhotoActionContext()]
        for mutate: (inout PhotoActionContext) -> Void in [
            { $0.mode = .editor }, { $0.mode = .cull }, { $0.trashBusy = true }, { $0.mergeBusy = true }, { $0.fileToolBusy = true },
            { $0.exportActive = true }, { $0.pastePending = true }, { $0.renameSheet = true }, { $0.keywordSheetOpen = true },
            { $0.editorPopoverOpen = true }, { $0.loadInFlight = true }, { $0.hasCollections = true }
        ] {
            var c = PhotoActionContext(); mutate(&c); contexts.append(c)
        }
        for context in contexts {
            for shown in [true, false] {
                let target = LibraryInfoPanelEditing.target(isShown: shown)
                let expected = [PhotoActionID.ratingMenu, .flagMenu, .labelMenu].allSatisfy { PhotoActionMenu.isEnabled($0, target: target, context: context) }
                XCTAssertEqual(LibraryInfoPanelEditing.isEnabled(context: context, isShown: shown), expected)
            }
        }
    }

    func testAPhotoTheGridDoesNotShowDisablesTheControlsEvenWhenIdle() {
        XCTAssertFalse(LibraryInfoPanelEditing.isEnabled(context: PhotoActionContext(), isShown: false))
        XCTAssertEqual(LibraryInfoPanelEditing.target(isShown: false).visibleCount, 0)
        XCTAssertEqual(LibraryInfoPanelEditing.target(isShown: true).visibleCount, 1)
        XCTAssertFalse(LibraryInfoPanelEditing.isShown(editKey: nil, in: []))
    }

    func testPressingTheCurrentFlagOrLabelClearsIt() {
        XCTAssertEqual(LibraryInfoPanelEditing.flag(pressing: .picked, current: .picked), FlagStatus.none)
        XCTAssertEqual(LibraryInfoPanelEditing.flag(pressing: .rejected, current: .picked), .rejected)
        XCTAssertEqual(LibraryInfoPanelEditing.label(pressing: .red, current: .red), ColorLabel.none)
        XCTAssertEqual(LibraryInfoPanelEditing.label(pressing: .blue, current: .red), .blue)
    }

    func testThePanelWritesOnlyTheFocusedPhotoThroughTheSingleCellSetters() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/UI/LibraryInfoPanelView.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("catalog.setRating($0, for: photo)"))
        XCTAssertTrue(text.contains("catalog.setFlagStatus("))
        XCTAssertTrue(text.contains("catalog.setColorLabel("))
        XCTAssertFalse(text.contains("forPhotoIDs"), "the panel never writes a batch")
        XCTAssertFalse(text.contains("selectedPhoto"), "the panel never acts on the selection")
        XCTAssertTrue(text.contains("LibraryInfoPanelEditing.isEnabled(context: actionContext, isShown: isShown)"))
    }
}

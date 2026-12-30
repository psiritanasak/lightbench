import XCTest
@testable import PhotoApp

/// Source pins for the photo action menu's UI wiring (batch 3: the grid cell's menu).
final class PhotoActionWiringTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testTheGridCellMenuComesFromTheModel() throws {
        let grid = try source("Sources/UI/LibraryGridView.swift")
        XCTAssertTrue(grid.contains(".contextMenu {"))
        XCTAssertTrue(grid.contains("PhotoActionMenuItems("))
        XCTAssertFalse(grid.contains("folder.badge.plus"), "the ellipsis replaced the folder glyph")
        XCTAssertTrue(grid.contains("ellipsis.circle") && grid.contains(".accessibilityLabel(\"Photo options\")"))
        for literal in ["\"Remove from Library\"", "\"Make Cover\"", "\"Create Virtual Copy\""] {
            XCTAssertFalse(grid.contains(literal), "\(literal) is a model title now")
        }
        XCTAssertFalse(grid.contains("onRequestRemoval"))
    }

    func testTheCellMenuUsesTheGhostFreeSelectionAndTheTargetRule() throws {
        let grid = try source("Sources/UI/LibraryGridView.swift")
        XCTAssertTrue(grid.contains("PhotoActionTarget.ghostFreeSelection(catalog: catalog, cells: items)"))
        XCTAssertTrue(grid.contains("selection: actions.selection, selectionTarget: actions.selectionTarget"), "forCell gets the ghost-free selection")
        XCTAssertTrue(grid.contains("PhotoActionMenu.cellPlan(for: item, hasCell: target.cell != nil, selection: selection)"), "the pure plan decides")
        XCTAssertTrue(grid.contains("catalog.selectOnlyGridCell(item)"))
        XCTAssertTrue(grid.contains("clicked: plan.passesClicked ? item.photo : nil, batchIDs: plan.batchIDs"), "the plan sets the clicked photo and the rate/flag/label ids")
        XCTAssertEqual(grid.components(separatedBy: "PhotoActionTarget.selection(").count - 1, 1, "the selection target is built once per grid body")
    }

    func testTheRemovalAlertAndRelocateStay() throws {
        let grid = try source("Sources/UI/LibraryGridView.swift")
        XCTAssertTrue(grid.contains("\"Remove from Library?\""))
        XCTAssertTrue(grid.contains("catalog.removePhoto(photo)"))
        XCTAssertEqual(grid.components(separatedBy: ".alert(").count - 1, 1)
        let performer = try source("Sources/UI/PhotoActionPerformer.swift")
        XCTAssertTrue(performer.contains("catalog.relocatePhoto(clicked)") && performer.contains("catalog.relocateSelectedPhotos()"))
        XCTAssertTrue(performer.contains("requestRemoval?(clicked)"))
    }

    func testThePerformerCallsWhatTheOldItemsCalled() throws {
        let performer = try source("Sources/UI/PhotoActionPerformer.swift")
        for needle in [
            "catalog.createVirtualCopies(", "catalog.keywordSheetRequested = true", "catalog.editorKeywordsToggleRequested = true",
            "catalog.infoSheetRequested = true", "catalog.editorInfoToggleRequested = true",
            "pasteModel.copy(document.editState, fileName: document.currentFileName ?? \"photo\")",
            "pasteModel.requestPaste(onto: catalog.selectedPhotos)", "catalog.stackSelected()", "catalog.unstackSelected()",
            "catalog.mergeRequested = .hdr", "catalog.mergeRequested = .panorama", "catalog.xmpRequested = .write", "catalog.xmpRequested = .read",
            "renameModel.request = .rename", "catalog.trashRequested = .selected", "catalog.toggleMembership(of: clicked, in: collection)",
            "catalog.addSelectedPhotos(to: collection)", "catalog.setRating(stars, forPhotoIDs: ids)",
            "catalog.setFlagStatus(status, forPhotoIDs: ids)", "catalog.setColorLabel(label, forPhotoIDs: ids)", "catalog.clearSelection()",
            "beginExport?()", "catalog.post(.error("
        ] {
            XCTAssertTrue(performer.contains(needle), needle)
        }
        XCTAssertFalse(performer.contains("ToastCenter") || performer.contains("ActivityCenter"))
    }

    func testTheContentViewBuildsTheContextAndPerformerOutsideBody() throws {
        let content = try source("Sources/UI/ContentView.swift")
        XCTAssertTrue(content.contains("private var photoActionContext: PhotoActionContext {"))
        XCTAssertTrue(content.contains("private var photoActionPerformer: PhotoActionPerformer {"))
        XCTAssertTrue(content.contains("LibraryGridView(catalog: catalog, actionContext: photoActionContext, performer: photoActionPerformer)"))
        XCTAssertTrue(content.contains("beginExport: { exportModel.beginExport() }"))
        XCTAssertTrue(content.contains("cullActive: cull.isActive"))
    }

    func testTheMenuItemsViewKeepsTheCheckmarkAndRedLabelPattern() throws {
        let items = try source("Sources/UI/PhotoActionMenuItems.swift")
        XCTAssertTrue(items.contains("\\(entry.title), current") && items.contains("\\(collection.name), member"))
        XCTAssertTrue(items.contains(".foregroundStyle(.red)"))
        XCTAssertFalse(items.contains(".secondary") || items.contains(".accentColor"))
    }

    // MARK: The selection bar replaced the toolbar's selection menu

    func testTheToolbarSelectionMenuIsGone() throws {
        let content = try source("Sources/UI/ContentView.swift")
        // Each needle was in the removed toolbar block and nowhere else in ContentView (checked when the block was deleted).
        for needle in ["\"Selected\", systemImage: \"checkmark.circle\"", "Stack Selected (", "catalog.mergeRequested", "catalog.xmpRequested",
                       "trashRequested = .selected", "pasteModel.requestPaste(", "Clear Selection", "Locate Selected"] {
            XCTAssertFalse(content.contains(needle), needle)
        }
        // The toolbar keeps its Export button.
        XCTAssertTrue(content.contains("exportModel.beginExport()") && content.contains("exportButtonTitle"))
    }

    func testTheBarIsMountedOutsideTheFeedbackAreaOnRawIDsAndTheGridStaysFocused() throws {
        let grid = try source("Sources/UI/LibraryGridView.swift")
        XCTAssertTrue(grid.contains("catalog.selectedPhotoIDs.count >= 2"), "the raw ids, ghosts included (D33)")
        let area = try XCTUnwrap(grid.range(of: ".feedbackArea()")).lowerBound
        let bar = try XCTUnwrap(grid.range(of: "LibrarySelectionBar(")).lowerBound
        let sizeBar = try XCTUnwrap(grid.range(of: "thumbnailSizeBar\n")).lowerBound
        XCTAssertLessThan(area, bar)
        XCTAssertLessThan(bar, sizeBar, "between the grid and the thumbnail-size bar")
        XCTAssertTrue(grid.contains("onDidAct: { isGridFocused = true }"))
        XCTAssertTrue(grid.contains("accessibilityReduceMotion"))
        let barSource = try source("Sources/UI/LibrarySelectionBar.swift")
        XCTAssertTrue(barSource.contains("PhotoActionMenuItems(") && barSource.contains("ViewThatFits(in: .horizontal)"))
        XCTAssertFalse(barSource.contains("ToastCenter") || barSource.contains("ActivityCenter"))
        XCTAssertFalse(barSource.contains(".feedbackArea()") || barSource.contains(".alert(") || barSource.contains(".sheet("))
        XCTAssertFalse(barSource.contains("CellPlan") || barSource.contains("forCell"), "the bar target has no cell")
        XCTAssertTrue(barSource.contains("perform(.run(.clearSelection))"))
        XCTAssertFalse(barSource.contains("gridPhotos") || barSource.contains("selectedPhotos."), "the bar reads the grid's target, no second filter + sort")
        XCTAssertTrue(barSource.contains("alignment: .leading") && !barSource.contains(".fixedSize(horizontal: true"), "Clear sits at the right edge")
        XCTAssertFalse(barSource.contains(".disabled(!isEnabled(.clearSelection"), "Clear is never gated (D33)")
    }

    func testTheEmptyCollectionAdvicePointsAtTheRightClickMenu() throws {
        let text = try source("Sources/UI/EmptyStates.swift")
        XCTAssertTrue(text.contains("right-click them and choose \\u{201c}Add to Collection\\u{201d}."))
        XCTAssertFalse(text.contains("selection menu in the toolbar"))
    }

    // MARK: A3 batch 4: Photo menu trimmed, Library menu, File menu

    func testTheLibraryMenuHoldsTheMovedItemsAndThePhotoMenuNoLongerDoes() throws {
        let app = try source("Sources/App/PhotoAppApp.swift")
        let libraryStart = try XCTUnwrap(app.range(of: "CommandMenu(\"Library\")")).upperBound
        let photoStart = try XCTUnwrap(app.range(of: "CommandMenu(\"Photo\")")).upperBound
        XCTAssertLessThan(photoStart, libraryStart, "Library is declared after Photo")
        let photo = String(app[photoStart..<libraryStart])
        let library = String(app[libraryStart...])
        let moved = ["Find Duplicates…", "Auto Stack…", "People…", "Recently Deleted…", "Move Rejected to Trash…", "Undo Rename",
                     ".mergeHDR", ".mergePanorama", ".mergeFocusStack", ".writeXMP", ".readXMP", ".renameFiles"]
        for needle in moved {
            XCTAssertTrue(library.contains(needle), "\(needle) is in the Library menu")
            XCTAssertFalse(photo.contains(needle), "\(needle) left the Photo menu")
        }
        XCTAssertTrue(photo.contains("PhotoActionMenu.entry(for: id, target: actionTarget, context: actionContext)"))
        XCTAssertTrue(photo.contains(".ratingMenu, .flagMenu, .labelMenu"))
        XCTAssertTrue(photo.contains("Menu(PhotoActionMenu.title(.stackMenu))"))
        let undo = try XCTUnwrap(library.range(of: "Button(\"Undo Rename\")")).lowerBound
        XCTAssertTrue(library[undo...].prefix(800).contains("catalog.autoStackSheetPresented || !showLibrary"), "Library only, appended at the end")
        XCTAssertTrue(library[undo...].prefix(800).contains("cull.isActive || !renameModel.canUndo"))
    }

    func testTheFileMenuImportsThroughTheSharedHelperAndExportsThroughTheBridge() throws {
        let app = try source("Sources/App/PhotoAppApp.swift")
        // The menu's Import gates mirror `DroppedItems.refusal`: culling, rename working / in progress, a load in flight, a busy tool sheet.
        for needle in [
            "openDisabled: cull.isActive || renameModel.isWorking || document.isLoadInFlight || catalog.toolSheetIsBusy || catalog.isRenameInProgress || renameModel.isPresentingSheet || catalog.editorPopoverOpen,",
            "importDisabled: cull.isActive || catalog.isRenameInProgress || catalog.importCopyBusy || renameModel.isWorking || document.isLoadInFlight || catalog.toolSheetIsBusy || renameModel.isPresentingSheet || catalog.editorPopoverOpen,"] {
            XCTAssertTrue(app.contains(needle), needle)
        }
        let content = try source("Sources/UI/ContentView.swift")
        XCTAssertTrue(app.contains("Menu(\"Import\")") && app.contains("ImportMenuItems("))
        XCTAssertTrue(content.contains("ImportMenuItems("))
        XCTAssertEqual(content.components(separatedBy: "catalog.importFolderTree()").count - 1, 1, "one definition")
        XCTAssertFalse(app.contains("catalog.importFolderTree()"))
        XCTAssertTrue(app.contains("Button(PhotoActionMenu.title(.export)) { bridge.request = .export }"))
        XCTAssertTrue(app.contains(".keyboardShortcut(\"e\", modifiers: [.command, .shift])"))
    }

    // MARK: The Photo menu reads the model

    func testThePhotoMenuTakesTitleAndEnabledStateFromTheModelAndRunsThroughThePerformer() throws {
        let app = try source("Sources/App/PhotoAppApp.swift")
        let ids = ["copySettings", "pasteSettings", "createVirtualCopy", "stackSelected", "unstack", "mergeHDR", "mergePanorama", "mergeFocusStack",
                   "writeXMP", "readXMP", "renameFiles", "editKeywords", "editInfo"]
        for id in ids {
            XCTAssertTrue(app.contains("PhotoActionMenu.title(.\(id))"), id)
            XCTAssertTrue(app.contains("actions.perform(.run(.\(id)), clicked: nil)"), id)
            XCTAssertTrue(app.contains("PhotoActionMenu.isEnabled(.\(id), target: actionTarget, context: actionContext)"), id)
        }
        for literal in ["\"Merge Photos to HDR…\"", "\"Merge Photos to Panorama…\"", "\"Locate Selected…\"", "\"Copy Settings\"", "\"Paste Settings\"",
                        "\"Create Virtual Copy\"", "\"Stack Selected\"", "\"Unstack\"", "\"Edit Keywords…\"", "\"Edit Info…\"",
                        "\"Rename Files…\"", "\"Write Metadata to XMP…\"", "\"Read Metadata from XMP…\""] {
            XCTAssertFalse(app.contains("Button(\(literal))"), "\(literal) is a model title now")
        }
        // The context, target and performer are bound once, outside the buttons; the scene sees the export only through `catalog.exportActive`
        // (a mirror), and cannot see the grid's alert.
        XCTAssertEqual(app.components(separatedBy: "PhotoActionTarget.menuBar(").count - 1, 1)
        XCTAssertEqual(app.components(separatedBy: "PhotoActionContext.make(").count - 1, 1)
        XCTAssertTrue(app.contains("cullActive: cull.isActive, showLibrary: showLibrary, exportActive: catalog.exportActive"))
        XCTAssertTrue(app.contains("open: nil, requestRemoval: nil, beginExport: nil"))
        XCTAssertTrue(app.contains("cullActive: cull.isActive, openEditKey: document.currentEditKey, hasOpenImage: document.currentImage != nil"))
        let performer = try source("Sources/UI/PhotoActionPerformer.swift")
        let early = try XCTUnwrap(performer.range(of: "if cullActive { return target }")).lowerBound
        let filter = try XCTUnwrap(performer.range(of: "let shown = catalog.selectedPhotosInDisplayedGrid")).lowerBound
        XCTAssertLessThan(early, filter, "culling returns before the filter + sort")
        XCTAssertFalse(app.contains("selectedPhotosInDisplayedGrid") || app.contains("virtualCopyTargets("), "the scene body never filters and sorts the library itself")
        XCTAssertTrue(try source("Sources/UI/PhotoActionPerformer.swift").contains("context.editorPopoverOpen = catalog.editorPopoverOpen"))
    }

    /// The model titles that no other file uses are the single source of the label; the ones another file also spells (a sheet's own
    /// title, the Editor rating bar's button) are different controls with their own wording, listed here so a new copy is a decision.
    func testEachModelTitleLiteralLivesInOneFileUnlessAnotherControlLegitimatelySharesIt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        var files: [(String, String)] = []
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in walker where url.pathExtension == "swift" {
            files.append((url.lastPathComponent, try String(contentsOf: url, encoding: .utf8)))
        }
        let shared: [PhotoActionID: Set<String>] = [
            .copySettings: ["EditorRatingBar.swift", "PasteSettingsModel.swift", "ContentView.swift"],
            .pasteSettings: ["ImageDocumentModel.swift", "PasteSettingsModel.swift", "ContentView.swift"],
            .collectionMenu: ["CatalogModel.swift", "ContentView.swift"],
            .editKeywords: ["KeywordSheetView.swift", "CatalogModel.swift", "EditorKeywordsModel.swift"],
            .editInfo: ["InfoSheetView.swift", "CatalogModel.swift", "EditorInfoModel.swift"],
            .createVirtualCopy: ["CatalogModel.swift", "VirtualCopyModel.swift", "VirtualCopyFiles.swift"],
            .writeXMP: ["XMPModel.swift"], .readXMP: ["CatalogModel.swift", "XMPModel.swift", "XMPImportPolicy.swift"],
            .renameFiles: ["CatalogModel.swift", "RenameSheetView.swift", "RenameModel.swift", "ContentView.swift", "NamingTemplate.swift",
                           "RenameSummary.swift", "CatalogDatabase.swift", "009_rename_log.swift"],
            .moveToTrash: ["TrashModel.swift"], .export: ["ContentView.swift"],
            .ratingMenu: ["LibraryGridView.swift", "LibraryFilterBar.swift"], .flagMenu: ["LibraryGridView.swift", "LibraryFilterBar.swift"],
            .labelMenu: ["LibraryFilterBar.swift"], .metadataMenu: ["ExportOptionsView.swift"],
            .clearSelection: ["InfoSheetView.swift", "PeopleSheetView.swift"]
        ]
        for id in PhotoActionID.allCases {
            let literal = "\"\(PhotoActionMenu.title(id))\""
            let holders = Set(files.filter { $0.1.contains(literal) }.map(\.0))
            XCTAssertTrue(holders.contains("PhotoActionMenu.swift"), "\(id)")
            XCTAssertEqual(holders.subtracting(["PhotoActionMenu.swift"]), shared[id] ?? [], "\(literal) appears in an unexpected file")
        }
    }

    func testRenameGatesFollowToolSheetIsBusyInTheContextAndTheUndoMenuItem() throws {
        let performer = try source("Sources/UI/PhotoActionPerformer.swift")
        XCTAssertTrue(performer.contains("context.toolSheetBusy = catalog.toolSheetIsBusy"), "the live context fills toolSheetBusy")
        let app = try source("Sources/App/PhotoAppApp.swift")
        let start = try XCTUnwrap(app.range(of: "Button(\"Undo Rename\")"))
        let tail = app[start.upperBound...]
        let end = try XCTUnwrap(tail.range(of: "Divider()"))
        XCTAssertTrue(tail[..<end.lowerBound].contains("catalog.toolSheetIsBusy"), "Undo Rename is disabled while a tool sheet is busy")
    }

    /// The menu bar's scene cannot see `ExportModel`: `ContentView` mirrors "options sheet up or exporting" into `catalog.exportActive`, and
    /// the scene's context reads that (it used to pass a constant `false`, so the menu bar ignored an open Export sheet).
    func testTheMenuBarContextSeesTheExportSheetThroughTheCatalogMirror() throws {
        let app = try source("Sources/App/PhotoAppApp.swift")
        XCTAssertTrue(app.contains("exportActive: catalog.exportActive"), "the scene's context reads the mirrored flag")
        XCTAssertFalse(app.contains("exportActive: false"), "no constant false in the scene")
        let content = try source("Sources/UI/ContentView.swift")
        XCTAssertTrue(
            content.contains(".onChange(of: exportModel.isPresentingOptions || exportModel.isExporting, initial: true) { _, active in catalog.exportActive = active }"),
            "ContentView mirrors the export state into the catalog")
        let catalog = try source("Sources/UI/CatalogModel.swift")
        XCTAssertTrue(catalog.contains("@Published var exportActive = false"), "the mirror starts false and is observed by the scene")
    }
}

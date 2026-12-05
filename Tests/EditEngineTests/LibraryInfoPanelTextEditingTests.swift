import XCTest
@testable import PhotoApp

final class LibraryInfoPanelTextEditingTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testTheGateMatchesTheRatingControls() {
        var c = PhotoActionContext()
        XCTAssertTrue(LibraryInfoPanelEditing.isEnabled(context: c, isShown: true))
        XCTAssertFalse(LibraryInfoPanelEditing.isEnabled(context: c, isShown: false), "a photo the grid does not show")
        let mutations: [(inout PhotoActionContext) -> Void] = [
            { $0.mode = .cull }, { $0.mode = .editor }, { $0.keywordSheetOpen = true }, { $0.infoSheetOpen = true },
            { $0.mergeBusy = true }, { $0.fileToolBusy = true }, { $0.trashBusy = true }, { $0.renameWorking = true },
            { $0.exportActive = true }, { $0.pastePending = true }, { $0.editorPopoverOpen = true }
        ]
        var target = PhotoActionTarget(); target.visibleCount = 1; target.count = 1
        for mutate in mutations {
            c = PhotoActionContext(); mutate(&c)
            XCTAssertFalse(LibraryInfoPanelEditing.isEnabled(context: c, isShown: true))
            XCTAssertFalse(PhotoActionMenu.isEnabled(.ratingMenu, target: target, context: c), "the rating menu is off in the same state")
        }
    }

    func testChangeSetsOnlyTheEditedField() {
        let t = LibraryInfoPanelEditing.change(field: .title, value: "Dusk")
        XCTAssertEqual(t.fields, .title)
        XCTAssertEqual(t.info.caption, "")
        let c = LibraryInfoPanelEditing.change(field: .caption, value: "Harbour")
        XCTAssertEqual(c.fields, .caption)
        let applied = PhotoInfo(title: "Old", caption: "Keep", creator: "Me", copyright: "C").applying(t.info, fields: t.fields)
        XCTAssertEqual(applied, PhotoInfo(title: "Dusk", caption: "Keep", creator: "Me", copyright: "C"))
    }

    func testDraftNormalizesLikeTheSheetAndSkipsNoOps() {
        var d = LibraryInfoPanelEditing.Draft(photoKey: "k", field: .title, baseline: "Old")
        XCTAssertNil(d.valueToWrite(stored: "Old"), "untouched")
        d.edit("  New \n title ")
        XCTAssertEqual(d.valueToWrite(stored: "Old"), InfoText.normalize("  New \n title ", field: .title))
        XCTAssertEqual(d.valueToWrite(stored: "Old"), "New title")
        d.edit("Old ")
        XCTAssertNil(d.valueToWrite(stored: "Old"), "normalizes to the stored value")
        d.edit("Changed elsewhere")
        XCTAssertNil(d.valueToWrite(stored: "Changed elsewhere"), "compared with the CURRENT stored value")
        var cap = LibraryInfoPanelEditing.Draft(photoKey: "k", field: .caption, baseline: "")
        cap.edit("a\r\n\r\n\r\nb")
        XCTAssertEqual(cap.valueToWrite(stored: ""), "a\n\nb", "captions keep line breaks")
        cap.edit("   ")
        XCTAssertNil(cap.valueToWrite(stored: ""))
        var clear = LibraryInfoPanelEditing.Draft(photoKey: "k", field: .caption, baseline: "x")
        clear.edit("")
        XCTAssertEqual(clear.valueToWrite(stored: "x"), "", "clearing writes an empty value")
    }

    func testRevertReturnsToTheBaseline() {
        var d = LibraryInfoPanelEditing.Draft(photoKey: "k", field: .caption, baseline: "A")
        d.edit("B")
        XCTAssertTrue(d.isEdited)
        d.revert()
        XCTAssertFalse(d.isEdited)
        XCTAssertNil(d.valueToWrite(stored: "Z"))
    }

    func testADraftNeverAppliesToAnotherPhoto() {
        let d = LibraryInfoPanelEditing.Draft(photoKey: "/a.jpg", field: .title, baseline: "")
        XCTAssertTrue(LibraryInfoPanelEditing.draftApplies(d, toPhotoKey: "/a.jpg"))
        XCTAssertFalse(LibraryInfoPanelEditing.draftApplies(d, toPhotoKey: "/b.jpg"))
        XCTAssertFalse(LibraryInfoPanelEditing.draftApplies(d, toPhotoKey: nil))
        XCTAssertFalse(LibraryInfoPanelEditing.draftApplies(nil, toPhotoKey: "/a.jpg"))
    }

    func testFocusBookkeepingSurvivesOverlappingInstances() {
        var r = InfoPanelFieldRegistry()
        let old = UUID(), new = UUID()
        r.setFocused(true, token: old)
        XCTAssertTrue(r.anyFocused)
        r.setFocused(true, token: new)          // the new instance took focus ...
        r.setFocused(false, token: old)         // ... then the old one disappeared
        XCTAssertTrue(r.anyFocused, "a disappearing old instance cannot clear a newer instance's focus")
        r.setFocused(false, token: new)
        XCTAssertFalse(r.anyFocused)
        r.setFocused(false, token: old)         // an unconditional clear is harmless
        XCTAssertFalse(r.anyFocused)
    }

    func testRegistrationIsRemovedOnlyByItsOwnToken() {
        var r = InfoPanelFieldRegistry()
        let old = UUID(), new = UUID()
        var flushed: [String] = []
        r.register(editKey: "k", token: old) { flushed.append("old") }
        r.register(editKey: "k", token: new) { flushed.append("new") }
        r.unregister(editKey: "k", token: old)
        XCTAssertTrue(r.isRegistered(editKey: "k"), "the older instance cannot remove the newer registration")
        r.flushAll()
        XCTAssertEqual(flushed, ["new"])
        r.unregister(editKey: "k", token: new)
        XCTAssertFalse(r.isRegistered(editKey: "k"))
    }

    func testLeavingCommitsAnEditedDraftWhateverTheGateAndDiscardsOnlyWhenNothingCanBeWritten() {
        var d = LibraryInfoPanelEditing.Draft(photoKey: "k", field: .title, baseline: "")
        XCTAssertEqual(LibraryInfoPanelEditing.leaveOutcome(draft: d, photoExists: true), .discard, "not edited")
        d.edit("x")
        XCTAssertEqual(LibraryInfoPanelEditing.leaveOutcome(draft: d, photoExists: true), .commit, "also when a sheet turned the fields off")
        XCTAssertEqual(LibraryInfoPanelEditing.leaveOutcome(draft: d, photoExists: false), .discard, "the photo left the catalog")
        XCTAssertEqual(LibraryInfoPanelEditing.leaveOutcome(draft: nil, photoExists: true), .discard)
    }

    func testDraftsAreCommittedBeforeAnySheetOpensAndUndoIsOffWhileTyping() throws {
        let view = try source("Sources/UI/LibraryInfoPanelView.swift")
        XCTAssertTrue(view.contains("catalog.flushInfoPanelDrafts(); catalog.infoSheetPhotoIDs = ids"))
        XCTAssertTrue(view.contains("catalog.flushInfoPanelDrafts(); catalog.keywordSheetPhotoIDs = ids"))
        XCTAssertFalse(view.contains("drafts.removeAll()"), "a gate-off never drops typed text")
        XCTAssertTrue(view.contains("PhotoActionMenu.isEnabled(.editInfo, target: target, context: actionContext)"))
        XCTAssertTrue(view.contains("PhotoActionMenu.isEnabled(.editKeywords, target: target, context: actionContext)"))
        let model = try source("Sources/UI/CatalogModel.swift")
        for name in ["func beginEditingInfo() {", "func beginEditingKeywords() {"] {
            let range = try XCTUnwrap(model.range(of: name))
            XCTAssertTrue(model[range.upperBound...].prefix(80).contains("flushInfoPanelDrafts()"), name)
        }
        let app = try source("Sources/App/PhotoAppApp.swift")
        XCTAssertTrue(app.contains(".disabled(catalog.editorPopoverOpen || (!catalog.libraryTextFieldFocused && (cull.isActive ? !cull.canUndo : !EditorRailActionRules.canStepHistory(available: document.canUndo, isSwitchingToOriginal: document.isSwitchingToOriginal))))"))
        XCTAssertTrue(app.contains("if catalog.libraryTextFieldFocused { NSApp.sendAction(Selector((\"undo:\")), to: nil, from: nil) }"), "a focused panel field gets the undo")
        XCTAssertTrue(app.contains(".disabled(catalog.editorPopoverOpen || (!catalog.libraryTextFieldFocused && (cull.isActive || !EditorRailActionRules.canStepHistory(available: document.canRedo, isSwitchingToOriginal: document.isSwitchingToOriginal))))"))
        XCTAssertTrue(app.contains("if catalog.libraryTextFieldFocused { NSApp.sendAction(Selector((\"redo:\")), to: nil, from: nil) } else { document.redo() }"))
        XCTAssertTrue(view.contains("catalog.infoPanelFields.setFocused(now != nil, token: token)"))
    }

    func testTheViewIsRebuiltPerPhotoAndWritesOnlyToItsOwnPhoto() throws {
        let view = try source("Sources/UI/LibraryInfoPanelView.swift")
        XCTAssertTrue(view.contains(".id(photo.editKey)"))
        XCTAssertTrue(view.contains("catalog.setInfo(change.info, fields: change.fields, forPhotos: [photo])"))
        XCTAssertTrue(view.contains("Draft(photoKey: photo.editKey"))
        XCTAssertTrue(view.contains("LibraryInfoPanelEditing.isEnabled(context: actionContext"))
        XCTAssertTrue(view.contains(".onExitCommand"), "Esc reverts the title")
        XCTAssertFalse(view.contains("keyboardShortcut"), "no new shortcuts")
        let content = try source("Sources/UI/ContentView.swift")
        XCTAssertTrue(content.contains("LibraryInfoPanelView(catalog: catalog, actionContext: photoActionContext)"))
        XCTAssertTrue(content.contains("textFieldFocused: NSApp.keyWindow?.firstResponder is NSTextView"),
                      "app keys are ignored while a text view (a TextField's editor or a TextEditor) has focus")
        XCTAssertFalse(AppKeyGate.allows(command: false, control: false, textFieldFocused: true, modalUp: false, isRepeat: false))
        XCTAssertNil(AppKeyGate.resolve(character: "e", mode: .library, command: false, control: false, option: false, shift: false,
                                        textFieldFocused: true, modalUp: false, isRepeat: false))
    }
}

final class LibraryInfoSelectionSummaryTests: XCTestCase {
    private func photo(_ id: Int64, rating: Int = 0, flag: FlagStatus = .none, label: ColorLabel = .none) -> Photo {
        var p = Photo(id: id, path: "/x/\(id).jpg", filename: "\(id).jpg", fileSize: 1, importedAt: Date())
        p.rating = rating; p.flagStatus = flag; p.colorLabel = label
        return p
    }

    func testUnderTwoPhotosThereIsNoSummary() {
        XCTAssertNil(LibraryInfoSelectionSummary.make(photos: [], keywordNames: { _ in [] }))
        XCTAssertNil(LibraryInfoSelectionSummary.make(photos: [photo(1)], keywordNames: { _ in [] }))
    }

    func testAgreeingValuesAreShownAndDifferingOnesAreMixed() throws {
        let names: [Int64: [String]] = [1: ["b", "a"], 2: ["a", "b"], 3: ["a"]]
        let pair = [photo(1, rating: 3, flag: .picked, label: .red), photo(2, rating: 3, flag: .picked, label: .blue)]
        let s = try XCTUnwrap(LibraryInfoSelectionSummary.make(photos: pair, keywordNames: { names[$0.id ?? 0] ?? [] }))
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s.rating, .same(3))
        XCTAssertEqual(s.flag, .same(.picked))
        XCTAssertEqual(s.label, .mixed)
        XCTAssertEqual(s.keywords, .init(shared: ["a", "b"], hasOthers: false), "same set in any order")
        let three = try XCTUnwrap(LibraryInfoSelectionSummary.make(photos: pair + [photo(3, rating: 1, flag: .rejected)],
                                                                  keywordNames: { names[$0.id ?? 0] ?? [] }))
        XCTAssertEqual(three.rating, .mixed)
        XCTAssertEqual(three.flag, .mixed)
        XCTAssertEqual(three.keywords, .init(shared: ["a"], hasOthers: true), "the intersection, plus 'and others'")
        XCTAssertEqual(LibraryInfoSelectionSummary.keywordsText(three.keywords), "a and others")
        XCTAssertEqual(LibraryInfoSelectionSummary.keywordsText(s.keywords), "a, b")
        XCTAssertEqual(LibraryInfoSelectionSummary.keywordsText(.init(shared: [], hasOthers: false)), "None")
        XCTAssertEqual(LibraryInfoSelectionSummary.keywordsText(.init(shared: [], hasOthers: true)), "Mixed")
    }

    func testModeTwoVisibleSelectedWinThenTheFocusedPhotoThenHint() {
        XCTAssertEqual(LibraryInfoSelectionSummary.mode(hasFocusedPhoto: true, visibleSelectedCount: 5), .summary)
        XCTAssertEqual(LibraryInfoSelectionSummary.mode(hasFocusedPhoto: true, visibleSelectedCount: 1), .photo)
        XCTAssertEqual(LibraryInfoSelectionSummary.mode(hasFocusedPhoto: true, visibleSelectedCount: 0), .photo)
        XCTAssertEqual(LibraryInfoSelectionSummary.mode(hasFocusedPhoto: false, visibleSelectedCount: 2), .summary)
        XCTAssertEqual(LibraryInfoSelectionSummary.mode(hasFocusedPhoto: false, visibleSelectedCount: 1), .empty)
        XCTAssertEqual(LibraryInfoSelectionSummary.mode(hasFocusedPhoto: false, visibleSelectedCount: 0), .empty)
    }

    func testTheSummaryUsesTheVisibleSelection() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("Sources/UI/LibraryInfoPanelView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("catalog.visibleSelectionForInfoPanel"))
    }
}

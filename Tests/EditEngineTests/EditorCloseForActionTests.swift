import XCTest
@testable import PhotoApp

/// D41 follow-up: Move to Trash, Relocate Folder and Photo > Close Photo reuse `ImageDocumentModel.closePhoto()` (no new close logic).
final class EditorCloseForActionTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: pure rules

    func testTrashCloseRule() {
        func go(lib: Bool = true, cull: Bool = false, open: String? = "/p/a.jpg", paths: [String]) -> Bool {
            EditorCloseForAction.shouldClose(showLibrary: lib, cullActive: cull, openPath: open, scope: .trash(paths: paths))
        }
        XCTAssertTrue(go(paths: ["/p/a.jpg", "/p/b.jpg"]))
        XCTAssertTrue(go(paths: ["/P/A.JPG"]), "same photo, different case")
        XCTAssertFalse(go(paths: ["/p/b.jpg"]), "a photo outside the batch is never closed")
        XCTAssertFalse(go(lib: false, paths: ["/p/a.jpg"]), "Library only")
        XCTAssertFalse(go(cull: true, paths: ["/p/a.jpg"]), "Cull excluded")
        XCTAssertFalse(go(open: nil, paths: ["/p/a.jpg"]), "nothing open")
    }

    func testRelocateCloseRule() {
        func go(lib: Bool = true, cull: Bool = false, open: String? = "/old/Trip/sub/a.jpg") -> Bool {
            EditorCloseForAction.shouldClose(showLibrary: lib, cullActive: cull, openPath: open, scope: .folder(oldRoot: "/old/Trip"))
        }
        XCTAssertTrue(go())
        XCTAssertTrue(go(open: "/old/trip/a.jpg"), "the same safe-side spelling rule as the refusal")
        XCTAssertFalse(go(open: "/old/Trip2/a.jpg"), "a sibling sharing the prefix is not under the folder")
        XCTAssertFalse(go(lib: false))
        XCTAssertFalse(go(cull: true))
        XCTAssertFalse(go(open: nil))
    }

    func testIsAffectedIgnoresTheView() {
        XCTAssertTrue(EditorCloseForAction.isAffected(openPath: "/p/a.jpg", scope: .trash(paths: ["/p/a.jpg"])))
        XCTAssertFalse(EditorCloseForAction.isAffected(openPath: "/p/a.jpg", scope: .trash(paths: ["/p/b.jpg"])))
        XCTAssertFalse(EditorCloseForAction.isAffected(openPath: nil, scope: .folder(oldRoot: "/p")))
    }

    // MARK: Close Photo menu enablement

    func testClosePhotoEnablementTable() {
        func enabled(_ edit: (inout ViewCommandContext) -> Void) -> Bool {
            var c = ViewCommandContext()
            c.mode = .editor
            c.hasOpenImage = true
            edit(&c)
            return ViewCommandRules.isEnabled(.closePhoto, context: c)
        }
        XCTAssertTrue(enabled { _ in })
        XCTAssertFalse(enabled { $0.mode = .library }, "Editor view only")
        XCTAssertFalse(enabled { $0.mode = .cull })
        XCTAssertFalse(enabled { $0.hasOpenImage = false })
        XCTAssertFalse(enabled { $0.loadInFlight = true })
        XCTAssertFalse(enabled { $0.renameWorking = true })
        XCTAssertFalse(enabled { $0.modalUp = true })
        XCTAssertFalse(enabled { $0.editorPopoverOpen = true })
        XCTAssertFalse(ViewCommandRules.isChecked(.closePhoto, context: ViewCommandContext()))
    }

    // MARK: wiring pins

    func testMenuItemHasNoShortcutAndIsGatedByTheRule() throws {
        let app = try source("Sources/App/PhotoAppApp.swift")
        let at = try XCTUnwrap(app.range(of: "Button(\"Close Photo\")"))
        let line = app[at.lowerBound...].prefix(while: { $0 != "\n" })
        XCTAssertTrue(line.contains("bridge.request = .closePhoto"))
        let next = app[at.lowerBound...].components(separatedBy: "\n").prefix(3).joined(separator: "\n")
        XCTAssertFalse(next.contains(".keyboardShortcut"), "⌘W is the window's; no new shortcut")
        XCTAssertTrue(next.contains(".disabled(!ViewCommandRules.isEnabled(.closePhoto, context: viewContext))"))
        XCTAssertEqual(app.components(separatedBy: "Button(\"Close Photo\")").count - 1, 1)
    }

    func testEveryCloseGoesThroughOneContentViewFunctionAndTheRightCallSites() throws {
        let src = try source("Sources/UI/ContentView.swift")
        XCTAssertEqual(src.components(separatedBy: "document.closePhoto()").count - 1, 1, "one close site only")
        XCTAssertEqual(src.components(separatedBy: "closeEditorPhotoNow()").count - 1, 4, "definition + rename helper + action hook + Close Photo")
        XCTAssertTrue(src.contains("case .closePhoto:\n            if let reason = closeEditorPhotoNow()"))
        XCTAssertTrue(src.contains("EditorCloseForAction.shouldClose("))
        XCTAssertTrue(src.contains("catalog.trash.closeEditorPhoto = { closeEditorPhotoForAction($0) }"))
        XCTAssertTrue(src.contains("catalog.relocateFolder.closeEditorPhoto = { closeEditorPhotoForAction($0) }"))
    }

    func testModelsCallTheHookOnlyAtTheIntendedPlaces() throws {
        let trash = try source("Sources/UI/TrashModel.swift")
        XCTAssertEqual(trash.components(separatedBy: "closeEditorPhoto(").count - 1, 1, "TrashModel.confirm only")
        let confirm = try XCTUnwrap(trash.range(of: "func confirm(_ request"))
        let hook = try XCTUnwrap(trash.range(of: "closeEditorPhoto(.trash"))
        XCTAssertTrue(hook.lowerBound > confirm.lowerBound)
        XCTAssertTrue(trash.contains("if refusal(providers, catalog) == nil,"), "only when the run could really start")
        let reloc = try source("Sources/UI/RelocateFolderModel.swift")
        XCTAssertEqual(reloc.components(separatedBy: "closeEditorPhoto(").count - 1, 1)
        XCTAssertTrue(reloc.contains("ignoringOpenPhoto: true) == nil,"))
        XCTAssertTrue(reloc.contains("if !ignoringOpenPhoto, let open"), "the open-photo refusal stays for a photo that is not closed")
        // Copy Photos is deliberately not wired: it only reads the source (the open photo matters only to Move mode, which skips it safely).
        XCTAssertFalse(try source("Sources/UI/ImportCopyModel.swift").contains("closeEditorPhoto"))
    }
}

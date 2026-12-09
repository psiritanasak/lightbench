import XCTest
@testable import PhotoApp

/// A sheet with a scrolling body must fit its window (a sheet taller than the window loses its footer: found on screen 2026-12-09 on the
/// Export sheet, which was about 590 pt tall in the default 536 pt window).
final class SheetFittingTests: XCTestCase {
    func testASmallWindowShrinksTheScrollArea() {
        let height = SheetFitting.scrollHeight(preferred: 480, windowHeight: 536)
        XCTAssertLessThan(height, 480)
        // The whole sheet (body + about 110 pt of title, footer and padding) plus the 52 pt gap above it stays inside the window.
        XCTAssertLessThanOrEqual(height + 110 + 52, 536)
    }

    func testALargeWindowKeepsThePreferredHeight() {
        XCTAssertEqual(SheetFitting.scrollHeight(preferred: 480, windowHeight: 750), 480)
        XCTAssertEqual(SheetFitting.scrollHeight(preferred: 480, windowHeight: 1200), 480)
    }

    func testTheMinimumWindowStillGetsAUsableScrollArea() {
        // 412 pt is about the smallest window frame (the content minimum is 360 pt plus the title bar).
        XCTAssertEqual(SheetFitting.scrollHeight(preferred: 480, windowHeight: 412), 230)
        XCTAssertEqual(SheetFitting.scrollHeight(preferred: 480, windowHeight: 100), 160, "never below the minimum")
    }

    func testAnUnknownOrBrokenWindowHeightFallsBackToThePreferredHeight() {
        XCTAssertEqual(SheetFitting.scrollHeight(preferred: 480, windowHeight: nil), 480)
        XCTAssertEqual(SheetFitting.scrollHeight(preferred: 480, windowHeight: 0), 480)
        XCTAssertEqual(SheetFitting.scrollHeight(preferred: 480, windowHeight: .nan), 480)
    }

    /// The Export sheet uses the fitted height, not a literal.
    func testTheExportSheetUsesTheFittedHeight() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("Sources/UI/ExportOptionsView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("SheetFitting.scrollHeight(preferred: 480, windowHeight: SheetFitting.parentWindowHeight)"))
        XCTAssertFalse(view.contains("NSApp.keyWindow"), "the sheet's parent is the main window, not whichever window is key")
        let scaffold = try String(contentsOf: root.appendingPathComponent("Sources/UI/SheetScaffold.swift"), encoding: .utf8)
        XCTAssertTrue(scaffold.contains("(NSApp.mainWindow ?? NSApp.keyWindow)?.frame.height"), "the window lookup prefers the main window")
        XCTAssertTrue(view.contains("ScrollView { options }.frame(height: scrollHeight)"))
        XCTAssertFalse(view.contains(".frame(height: 480)"), "a literal scroll height would clip the footer in a small window")
    }

    /// The other sheets with a tall list use the fitted height instead of a literal.
    func testPeopleDuplicatesAndRecentlyDeletedUseTheFittedHeight() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ f: String) throws -> String { try String(contentsOf: root.appendingPathComponent("Sources/UI/" + f), encoding: .utf8) }
        let people = try source("PeopleSheetView.swift")
        XCTAssertTrue(people.contains(".frame(height: listHeight)")); XCTAssertFalse(people.contains(".frame(height: 360)"))
        XCTAssertTrue(people.contains("SheetFitting.scrollHeight(") && people.contains("SheetFitting.parentWindowHeight"))
        for f in ["DuplicatesSheetView.swift", "RecentlyDeletedSheetView.swift"] {
            let text = try source(f)
            XCTAssertTrue(text.contains("maxHeight: listMaxHeight"), f); XCTAssertFalse(text.contains("maxHeight: 420"), f)
            XCTAssertTrue(text.contains("SheetFitting.scrollHeight(") && text.contains("SheetFitting.parentWindowHeight"), f + ": the state is fitted, not a literal")
        }
    }
}

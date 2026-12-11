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

    /// The earlier Duplicates bug was a `minimum:` that did not match its `.frame(minHeight:)`: pin each list sheet's two floors to each other
    /// and to the values `testTheListSheetsFitTheMinimumWindow` assumes.
    func testEachListSheetsTwoFloorsMatchEachOtherAndTheFitTable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func floors(_ file: String) throws -> (minimum: String, frame: String?) {
            let text = try String(contentsOf: root.appendingPathComponent("Sources/UI/" + file), encoding: .utf8)
            let m = try XCTUnwrap(text.range(of: #"minimum: (\d+), chrome"#, options: .regularExpression))
            let minimum = String(text[m]).replacingOccurrences(of: "minimum: ", with: "").replacingOccurrences(of: ", chrome", with: "")
            let f = text.range(of: #"minHeight: (\d+), maxHeight: listMaxHeight"#, options: .regularExpression)
            let frame = f.map { String(text[$0]).replacingOccurrences(of: "minHeight: ", with: "").replacingOccurrences(of: ", maxHeight: listMaxHeight", with: "") }
            return (minimum, frame)
        }
        let dup = try floors("DuplicatesSheetView.swift"), del = try floors("RecentlyDeletedSheetView.swift"), ppl = try floors("PeopleSheetView.swift")
        XCTAssertEqual(dup.minimum, "60"); XCTAssertEqual(dup.frame, "60")
        XCTAssertEqual(del.minimum, "150"); XCTAssertEqual(del.frame, "150")
        XCTAssertEqual(ppl.minimum, "80"); XCTAssertNil(ppl.frame, "People uses a fixed fitted height, no separate minHeight")
    }

    /// At the 412 pt minimum window the three list sheets stay inside the window: non-list height (offscreen replica) + list + the 52 pt gap above the sheet
    /// + a 20 pt margin <= 412, and the default 536 pt window keeps its previous list heights.
    func testTheListSheetsFitTheMinimumWindow() {
        let sheets: [(name: String, nonList: CGFloat, preferred: CGFloat, floor: CGFloat, chrome: CGFloat)] = [
            ("Duplicates", 279, 420, 60, 355), ("People", 256, 360, 80, 330), ("Recently Deleted", 187, 420, 150, 260)]
        for s in sheets {
            let small = SheetFitting.scrollHeight(preferred: s.preferred, windowHeight: 412, minimum: s.floor, chrome: s.chrome)
            XCTAssertLessThanOrEqual(s.nonList + small + 52 + 20, 412, s.name)
            let normal = SheetFitting.scrollHeight(preferred: s.preferred, windowHeight: 536, minimum: s.floor, chrome: s.chrome)
            XCTAssertEqual(normal, 536 - s.chrome, s.name + ": 536 pt unchanged")
        }
    }

    /// A sheet is never wider than its window (the 780 pt sheets were clipped in the 666 pt minimum Library window).
    func testASheetIsNeverWiderThanItsWindow() {
        XCTAssertEqual(SheetFitting.width(preferred: 780, windowWidth: 666), 626)
        XCTAssertEqual(SheetFitting.width(preferred: 580, windowWidth: 666), 580, "a sheet that already fits keeps its width")
        XCTAssertEqual(SheetFitting.width(preferred: 780, windowWidth: 900), 780)
        XCTAssertEqual(SheetFitting.width(preferred: 780, windowWidth: 300), 400, "never below the minimum width")
        XCTAssertEqual(SheetFitting.width(preferred: 780, windowWidth: nil), 780)
        XCTAssertEqual(SheetFitting.width(preferred: 780, windowWidth: 0), 780)
        XCTAssertEqual(SheetFitting.width(preferred: 780, windowWidth: .nan), 780)
    }

    /// The scaffold uses the capped width, not a fixed one.
    func testTheScaffoldUsesTheCappedWidth() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Sources/UI/SheetScaffold.swift"), encoding: .utf8)
        XCTAssertTrue(text.contains(".frame(width: SheetFitting.width(preferred: size.width, windowWidth: windowWidth))"))
        XCTAssertTrue(text.contains("@State private var windowWidth = SheetFitting.parentWindowWidth"), "read once, not on every body pass")
        XCTAssertFalse(text.contains(".frame(width: size.width)"), "a fixed sheet width clips in a narrow window")
    }

    /// The window cannot shrink below the height the list sheets are sized for (it was 300 pt in the Library: no footer on three sheets).
    func testTheMainWindowHasAMinimumHeightTheSheetsAreSizedFor() throws {
        XCTAssertEqual(Theme.Metrics.windowMinHeight, 412)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("Sources/App/PhotoAppApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains(".frame(minHeight: Theme.Metrics.windowMinHeight)"))
    }
}

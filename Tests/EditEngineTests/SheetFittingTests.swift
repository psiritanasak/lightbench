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
        XCTAssertEqual(SheetFitting.scrollHeight(preferred: 480, windowHeight: 360), 178)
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
        XCTAssertTrue(view.contains("SheetFitting.scrollHeight(preferred: 480, windowHeight: NSApp.keyWindow?.frame.height)"))
        XCTAssertTrue(view.contains("ScrollView { options }.frame(height: scrollHeight)"))
        XCTAssertFalse(view.contains(".frame(height: 480)"), "a literal scroll height would clip the footer in a small window")
    }
}

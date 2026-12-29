import XCTest
@testable import PhotoApp

final class CellChromeHighContrastTests: XCTestCase {
    private let bools = [false, true]

    func testNormalValuesAreExactlyTheOriginalOnes() {
        XCTAssertEqual(CellChrome.dimmedRowOpacity, 0.3)
        XCTAssertEqual(CellChrome.dimmedCheckOpacity, 0.4)
        for h in bools { for s in bools { for f in bools { for i in bools {
            let full = h || s || f || i
            let expected = full ? 1.0 : 0.3
            XCTAssertEqual(CellChrome.rowOpacity(isHovered: h, isSelected: s, isFocused: f, hasRatingFlagOrLabel: i), expected)
            XCTAssertEqual(CellChrome.rowOpacity(isHovered: h, isSelected: s, isFocused: f, hasRatingFlagOrLabel: i, highContrast: false), expected)
        } } } }
        for h in bools { for s in bools { for a in bools {
            let expected = (h || s || a) ? 1.0 : 0.4
            XCTAssertEqual(CellChrome.checkOpacity(isHovered: h, isSelected: s, anySelected: a), expected)
            XCTAssertEqual(CellChrome.checkOpacity(isHovered: h, isSelected: s, anySelected: a, highContrast: false), expected)
        } } }
    }

    func testHighContrastRestingValuesAreHigherAndFullStatesStayFull() {
        XCTAssertEqual(CellChrome.highContrastRowOpacity, 0.6)
        XCTAssertEqual(CellChrome.highContrastCheckOpacity, 0.7)
        XCTAssertGreaterThan(CellChrome.highContrastRowOpacity, CellChrome.dimmedRowOpacity)
        XCTAssertGreaterThan(CellChrome.highContrastCheckOpacity, CellChrome.dimmedCheckOpacity)
        for h in bools { for s in bools { for f in bools { for i in bools {
            let full = h || s || f || i
            XCTAssertEqual(CellChrome.rowOpacity(isHovered: h, isSelected: s, isFocused: f, hasRatingFlagOrLabel: i, highContrast: true),
                           full ? 1.0 : CellChrome.highContrastRowOpacity)
        } } } }
        for h in bools { for s in bools { for a in bools {
            XCTAssertEqual(CellChrome.checkOpacity(isHovered: h, isSelected: s, anySelected: a, highContrast: true),
                           (h || s || a) ? 1.0 : CellChrome.highContrastCheckOpacity)
        } } }
    }

    /// The cell must OBSERVE the contrast observer: a plain read of the flag in a body does not re-run the body when the setting flips.
    func testTheGridCellObservesTheContrastObserverSoALiveToggleRedrawsIt() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/UI/LibraryGridView.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("@ObservedObject private var contrast = ContrastObserver.shared"))
        XCTAssertFalse(text.contains("ContrastObserver.shared.highContrast"), "read through the observed property, not the singleton")
    }

    func testBothGridCallSitesPassTheFlag() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/UI/LibraryGridView.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertGreaterThanOrEqual(text.components(separatedBy: "highContrast: contrast.highContrast").count - 1, 2)
        for name in ["rowOpacity", "checkOpacity"] {
            let range = try XCTUnwrap(text.range(of: "CellChrome.\(name)("))
            XCTAssertTrue(text[range.upperBound...].prefix(400).contains("highContrast: contrast.highContrast"), name)
        }
    }
}

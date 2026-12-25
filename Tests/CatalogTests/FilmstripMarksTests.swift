import XCTest
@testable import PhotoApp

/// The Editor filmstrip's rating / flag / colour-label marks (D58 item 5): a pure rule, plus pins that the cell uses it and that the strip's
/// overlays never touch the cell's size.
final class FilmstripMarksTests: XCTestCase {
    private func photo(rating: Int = 0, flag: FlagStatus = .none, label: ColorLabel = .none) -> Photo {
        var p = Photo(id: 1, path: "/tmp/a.jpg", filename: "a.jpg", fileSize: 1, importedAt: Date(timeIntervalSince1970: 1))
        p.rating = rating
        p.flagStatus = flag
        p.colorLabel = label
        return p
    }

    func testAnUnmarkedPhotoShowsAndSaysNothingExtra() {
        let m = FilmstripMarks.marks(for: photo())
        XCTAssertEqual(m, FilmstripMarks(isDimmed: false, showsPickFlag: false, label: nil, accessibilityParts: []))
    }

    func testARejectedPhotoIsDimmedWithoutASecondSymbol() {
        let m = FilmstripMarks.marks(for: photo(flag: .rejected))
        XCTAssertTrue(m.isDimmed)
        XCTAssertFalse(m.showsPickFlag)
        XCTAssertEqual(m.accessibilityParts, ["rejected"])
    }

    func testAPickedPhotoShowsTheFlagAndIsNotDimmed() {
        let m = FilmstripMarks.marks(for: photo(flag: .picked))
        XCTAssertTrue(m.showsPickFlag)
        XCTAssertFalse(m.isDimmed)
        XCTAssertEqual(m.accessibilityParts, ["picked"])
    }

    func testTheLabelDotAndEverythingIsSpokenInOrder() {
        let m = FilmstripMarks.marks(for: photo(rating: 3, flag: .picked, label: .red))
        XCTAssertEqual(m.label, .red)
        XCTAssertEqual(m.accessibilityParts, ["3 stars", "picked", ColorLabel.red.accessibilityName])
        XCTAssertEqual(FilmstripMarks.marks(for: photo(rating: 1)).accessibilityParts, ["1 star"])
        XCTAssertEqual(FilmstripMarks.marks(for: photo(rating: 0)).accessibilityParts, [])
    }

    func testTheCellUsesTheRuleAndDrawsTheMarksAsOverlays() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/UI/EditorFilmstripView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("FilmstripMarks.marks(for: photo)"))
        XCTAssertTrue(source.contains(".opacity(marks.isDimmed ? FilmstripMarks.dimmedOpacity : 1)"))
        XCTAssertTrue(source.contains("+ marks.accessibilityParts.map"), "the marks are part of the cell's VoiceOver label (the dot itself is hidden from it)")
        // The dimming sits on the clipped thumbnail, before the outline and badges, so the current-photo outline and the marks stay full strength.
        let dim = try XCTUnwrap(source.range(of: ".opacity(marks.isDimmed")).lowerBound
        let outline = try XCTUnwrap(source.range(of: ".stroke(Theme.selectedOutline")).lowerBound
        XCTAssertLessThan(dim, outline)
        // The flag and the dot exist, and sit after `.clipped()` (overlays, so they cannot resize the cell).
        let clipped = try XCTUnwrap(source.range(of: ".clipped()")).lowerBound
        for needle in ["if marks.showsPickFlag", "if let label = marks.label", "flag.fill"] {
            let at = try XCTUnwrap(source.range(of: needle), "missing \(needle)").lowerBound
            XCTAssertGreaterThan(at, clipped, needle)
        }
    }
}

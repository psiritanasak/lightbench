import XCTest
@testable import PhotoApp

final class RetouchSourceSearchBatchTests: XCTestCase {
    private func flat(_ w: Int = 512, _ h: Int = 384) -> RetouchSourceSearch.Bitmap {
        RetouchSourceSearch.Bitmap(width: w, height: h, rgb: [Float](repeating: 0.5, count: w * h * 3))!
    }

    private func candidate(_ x: Double, _ y: Double, r: Double = 0.012, score: Double = 10) -> DustDetector.Candidate {
        DustDetector.Candidate(x: x, y: y, radius: r, contrast: 0.1, roundness: 1, score: score, requiredSensitivity: 0)
    }

    func testConvertsToHealSpotsWithDefaults() {
        let r = RetouchSourceSearch.bestSources(in: flat(), for: [candidate(0.5, 0.5)], existing: [], cap: 50)
        XCTAssertEqual(r.spots.count, 1)
        let s = r.spots[0]
        XCTAssertEqual(s.mode, .heal)
        XCTAssertEqual(s.feather, 0.5)
        XCTAssertEqual(s.opacity, 1)
        XCTAssertEqual(s.x, 0.5); XCTAssertEqual(s.y, 0.5)
        XCTAssertNotEqual(s.sourceDX, 0.06, "the offset comes from the search, not the default")
        XCTAssertTrue(s.isFinite)
        XCTAssertEqual(r.droppedNoSource, 0)
        XCTAssertEqual(r.droppedOverCap, 0)
    }

    func testCandidateWithNoSourceIsDroppedAndCounted() {
        // 1% from the left edge: no destination ring fits.
        let r = RetouchSourceSearch.bestSources(in: flat(), for: [candidate(0.005, 0.5), candidate(0.5, 0.5)], existing: [], cap: 50)
        XCTAssertEqual(r.spots.count, 1)
        XCTAssertEqual(r.droppedNoSource, 1)
    }

    func testCapLimitsSpotsAndCountsTheRest() {
        let list = (0..<5).map { candidate(0.2 + 0.12 * Double($0), 0.5) }
        let r = RetouchSourceSearch.bestSources(in: flat(), for: list, existing: [], cap: 3)
        XCTAssertEqual(r.spots.count, 3)
        XCTAssertEqual(r.droppedOverCap, 2)
        XCTAssertTrue(RetouchSourceSearch.bestSources(in: flat(), for: list, existing: [], cap: 0).spots.isEmpty)
        XCTAssertTrue(RetouchSourceSearch.bestSources(in: flat(), for: list, existing: [], cap: -4).spots.isEmpty)
    }

    func testSourcesAvoidOtherCandidatesAndAcceptedSpots() {
        // Two dust spots one source-distance apart: neither source may sit on the other one.
        let a = candidate(0.5, 0.5), b = candidate(0.5 + 0.035, 0.5)
        let bitmap = flat()
        let r = RetouchSourceSearch.bestSources(in: bitmap, for: [a, b], existing: [], cap: 50)
        XCTAssertEqual(r.spots.count, 2)
        let side = Double(min(bitmap.width, bitmap.height))
        for (i, s) in r.spots.enumerated() {
            let other = i == 0 ? b : a
            let sx = s.x + s.sourceDX * side / Double(bitmap.width), sy = s.y + s.sourceDY * side / Double(bitmap.height)
            let dx = (sx - other.x) * Double(bitmap.width) / side, dy = (sy - other.y) * Double(bitmap.height) / side
            XCTAssertGreaterThan((dx * dx + dy * dy).squareRoot(), 2 * other.radius, "source \(i) overlaps the other mark")
        }
    }

    func testExistingSpotsAreObstaclesAndNonFiniteIsDropped() {
        var existing = RetouchSpot(); existing.x = 0.5; existing.y = 0.5; existing.radius = 0.02
        let r = RetouchSourceSearch.bestSources(in: flat(), for: [candidate(0.5, 0.5, r: 0.01)], existing: [existing], cap: 10)
        if let s = r.spots.first {
            let d = ((s.sourceDX * 384 / 512) * (s.sourceDX * 384 / 512) + s.sourceDY * s.sourceDY).squareRoot()
            XCTAssertGreaterThan(d, 0.01)
        }
        let bad = RetouchSourceSearch.bestSources(in: flat(), for: [candidate(.nan, 0.5)], existing: [], cap: 5)
        XCTAssertTrue(bad.spots.isEmpty)
        XCTAssertEqual(bad.droppedNoSource, 1)
    }

    func testHiddenWeakerCandidatesAreNeverPickedAsSources() throws {
        let bitmap = flat()
        let a = candidate(0.5, 0.5)
        let plain = try XCTUnwrap(RetouchSourceSearch.bestSources(in: bitmap, for: [a], existing: [], cap: 5).spots.first)
        let side = Double(min(bitmap.width, bitmap.height))
        let hiddenAtSource = candidate(a.x + plain.sourceDX * side / Double(bitmap.width), a.y + plain.sourceDY * side / Double(bitmap.height))
        let r = RetouchSourceSearch.bestSources(in: bitmap, for: [a], existing: [], cap: 5, allCandidates: [a, hiddenAtSource])
        let spot = try XCTUnwrap(r.spots.first)
        XCTAssertNotEqual([spot.sourceDX, spot.sourceDY], [plain.sourceDX, plain.sourceDY], "the hidden dust blocked that source")
        let sx = spot.x + spot.sourceDX * side / Double(bitmap.width), sy = spot.y + spot.sourceDY * side / Double(bitmap.height)
        let dx = (sx - hiddenAtSource.x) * Double(bitmap.width) / side, dy = (sy - hiddenAtSource.y) * Double(bitmap.height) / side
        XCTAssertGreaterThan((dx * dx + dy * dy).squareRoot(), hiddenAtSource.radius)
    }

    func testDeterministic() {
        let list = (0..<4).map { candidate(0.25 + 0.15 * Double($0), 0.4) }
        XCTAssertEqual(RetouchSourceSearch.bestSources(in: flat(), for: list, existing: [], cap: 9).spots.map { [$0.sourceDX, $0.sourceDY] },
                       RetouchSourceSearch.bestSources(in: flat(), for: list, existing: [], cap: 9).spots.map { [$0.sourceDX, $0.sourceDY] })
    }
}

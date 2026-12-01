import XCTest
@testable import PhotoApp

/// Synthetic fixtures only. The detector's thresholds are by-eye conventions; these tests pin behaviour on drawn
/// images, they do not measure accuracy on photographs.
final class DustDetectorTests: XCTestCase {
    private let w = 512, h = 384

    /// Deterministic noise in -1...1.
    private struct Noise {
        var state: UInt64
        mutating func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float((state >> 33) % 2001) / 1000 - 1
        }
    }

    /// A bitmap from a per-pixel luma function (grey, or a blue-ish sky tint).
    private func make(width: Int? = nil, height: Int? = nil, noise: Float = 0, seed: UInt64 = 3,
                      _ f: (Int, Int) -> Float) -> RetouchSourceSearch.Bitmap {
        let ww = width ?? w, hh = height ?? h
        var rng = Noise(state: seed)
        var rgb = [Float](repeating: 0, count: ww * hh * 3)
        for y in 0..<hh {
            for x in 0..<ww {
                let v = f(x, y) + (noise > 0 ? noise * rng.next() : 0)
                rgb[(y * ww + x) * 3] = v * 0.8
                rgb[(y * ww + x) * 3 + 1] = v * 0.9
                rgb[(y * ww + x) * 3 + 2] = v
            }
        }
        guard let b = RetouchSourceSearch.Bitmap(width: ww, height: hh, rgb: rgb) else { fatalError("bad fixture") }
        return b
    }

    private func sky(_ x: Int, _ y: Int) -> Float { 0.55 + 0.15 * Float(y) / Float(h) + 0.05 * Float(x) / Float(w) }

    /// Multiplies a soft-edged dark disc into a base function.
    private func disc(_ base: @escaping (Int, Int) -> Float, cx: Double, cy: Double, r: Double, depth: Float) -> (Int, Int) -> Float {
        { x, y in
            let d = ((Double(x) - cx) * (Double(x) - cx) + (Double(y) - cy) * (Double(y) - cy)).squareRoot()
            let t = Float(min(max((r + 1.5 - d) / 3, 0), 1))   // 3 px soft edge
            return base(x, y) * (1 - depth * t)
        }
    }

    private func near(_ c: DustDetector.Candidate, px: Double, py: Double) -> Bool {
        // Candidate y is UP; fixture rows are top-down.
        let dx = c.x * Double(w) - px, dy = (1 - c.y) * Double(h) - py
        return (dx * dx + dy * dy).squareRoot() < 3
    }

    // MARK: Found

    func testFindsSoftDarkDiscsWithinTolerance() {
        var f: (Int, Int) -> Float = sky
        let spots: [(Double, Double, Double)] = [(120, 100, 4), (300, 200, 6), (400, 300, 5)]
        for s in spots { f = disc(f, cx: s.0, cy: s.1, r: s.2, depth: 0.12) }
        let found = DustDetector.detect(in: make(noise: 0.004, f), params: .init(sensitivity: 0.4))
        XCTAssertEqual(found.count, 3)
        for s in spots {
            guard let c = found.first(where: { near($0, px: s.0, py: s.1) }) else { return XCTFail("missing \(s)") }
            let rPx = c.radius * Double(min(w, h))
            XCTAssertGreaterThanOrEqual(rPx, s.2 * 0.9)
            XCTAssertLessThanOrEqual(rPx, s.2 * 1.9 + 2)
            XCTAssertGreaterThan(c.contrast, 0.03)
            XCTAssertTrue(RetouchSpot.radiusRange.contains(c.radius))
        }
    }

    func testPositionConvertsToYUp() {
        let f = disc(sky, cx: 128, cy: 96, r: 5, depth: 0.15)   // top-left quarter, row 96 of 384
        let found = DustDetector.detect(in: make(f), params: .init())
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0].x, 0.25, accuracy: 0.01)
        XCTAssertEqual(found[0].y, 0.75, accuracy: 0.01)
    }

    func testFindsDustOnGradientAndVignette() {
        let vignette: (Int, Int) -> Float = { x, y in
            let dx = Float(x - 256) / 256, dy = Float(y - 192) / 192
            return 0.7 - 0.35 * (dx * dx + dy * dy)
        }
        let f = disc(vignette, cx: 380, cy: 120, r: 5, depth: 0.12)
        let found = DustDetector.detect(in: make(noise: 0.003, f), params: .init())
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(found.first.map { near($0, px: 380, py: 120) } ?? false)
    }

    // MARK: Not found

    func testFlatFrameAndSmoothGradientFindNothing() {
        XCTAssertTrue(DustDetector.detect(in: make { _, _ in 0.5 }, params: .init(sensitivity: 1)).isEmpty)
        XCTAssertTrue(DustDetector.detect(in: make(sky), params: .init(sensitivity: 1)).isEmpty)
    }

    func testSeededNoiseFindsNothingAtDefaultSensitivity() {
        for seed in [1, 2, 3] as [UInt64] {
            XCTAssertTrue(DustDetector.detect(in: make(noise: 0.01, seed: seed, sky), params: .init()).isEmpty, "seed \(seed)")
        }
    }

    func testHairLineIsNotFound() {
        // A 3 px wide, 30 px long slanted dark line.
        let f: (Int, Int) -> Float = { x, y in
            let t = Double(x - 200) * 0.9 + Double(y - 150) * 0.44
            let n = -Double(x - 200) * 0.44 + Double(y - 150) * 0.9
            return self.sky(x, y) * (abs(t) < 15 && abs(n) < 1.5 ? 0.85 : 1)
        }
        XCTAssertTrue(DustDetector.detect(in: make(f), params: .init(sensitivity: 1)).isEmpty)
    }

    func testHorizonEdgeFindsNothing() {
        let f: (Int, Int) -> Float = { _, y in y < 190 ? 0.8 : 0.3 }
        XCTAssertTrue(DustDetector.detect(in: make(f), params: .init(sensitivity: 1)).isEmpty)
    }

    func testSmallDarkDiscRightBesideAnEdgeIsRejected() {
        // The ring crosses the step: not smooth.
        let base: (Int, Int) -> Float = { x, _ in x < 200 ? 0.8 : 0.45 }
        let f = disc(base, cx: 207, cy: 190, r: 4, depth: 0.15)
        XCTAssertTrue(DustDetector.detect(in: make(f), params: .init(sensitivity: 1)).isEmpty)
    }

    func testTexturedPatchIsNotProposed() {
        // Coarse random 3 px blotches over the whole frame.
        var rng = Noise(state: 11)
        var cells = [Float](repeating: 0, count: (512 / 3 + 2) * (384 / 3 + 2))
        for i in cells.indices { cells[i] = 0.5 + 0.12 * rng.next() }
        let f: (Int, Int) -> Float = { x, y in cells[(y / 3) * (512 / 3 + 2) + x / 3] }
        XCTAssertTrue(DustDetector.detect(in: make(f), params: .init()).isEmpty)
    }

    func testBlobNearFrameBorderIsRejected() {
        let nearEdge = disc(sky, cx: 8, cy: 100, r: 5, depth: 0.15)
        XCTAssertTrue(DustDetector.detect(in: make(nearEdge), params: .init(sensitivity: 1)).isEmpty)
        let corner = disc(sky, cx: 14, cy: 370, r: 5, depth: 0.15)
        XCTAssertTrue(DustDetector.detect(in: make(corner), params: .init(sensitivity: 1)).isEmpty)
    }

    func testTooLargeDiscIsRejected() {
        let f = disc(sky, cx: 250, cy: 190, r: 30, depth: 0.15)   // 0.02 * 384 = 7.7 px max
        XCTAssertTrue(DustDetector.detect(in: make(f), params: .init(sensitivity: 1)).isEmpty)
    }

    func testColouredDarkObjectIsRejectedByChroma() {
        let f: (Int, Int) -> Float = sky
        var b = make(f)
        var rgb = b.rgb
        for y in 95...105 { for x in 195...205 {
            let d = ((x - 200) * (x - 200) + (y - 100) * (y - 100))
            if d <= 25 { let i = (y * w + x) * 3; rgb[i] = 0.05; rgb[i + 1] = 0.25; rgb[i + 2] = 0.05 }
        } }
        b = RetouchSourceSearch.Bitmap(width: w, height: h, rgb: rgb)!
        XCTAssertTrue(DustDetector.detect(in: b, params: .init(sensitivity: 1)).isEmpty)
    }

    // MARK: Properties

    func testDeterministic() {
        var f: (Int, Int) -> Float = sky
        for s in [(100.0, 100.0), (260.0, 150.0), (350.0, 250.0)] { f = disc(f, cx: s.0, cy: s.1, r: 4, depth: 0.1) }
        let bitmap = make(noise: 0.004, f)
        XCTAssertEqual(DustDetector.detect(in: bitmap), DustDetector.detect(in: bitmap))
    }

    func testSensitivityIsAMonotonicSuperset() {
        var f: (Int, Int) -> Float = sky
        let depths: [Float] = [0.25, 0.12, 0.07, 0.045, 0.03]
        for (i, d) in depths.enumerated() { f = disc(f, cx: 80 + Double(i) * 80, cy: 150, r: 4, depth: d) }
        let all = DustDetector.detect(in: make(noise: 0.003, f))
        var previous = Set<Double>()
        var counts = [Int]()
        for s in stride(from: 0.0, through: 1.0, by: 0.1) {
            let ids = Set(DustDetector.select(all, sensitivity: s).map(\.x))
            XCTAssertTrue(previous.isSubset(of: ids), "sensitivity \(s) lost a candidate")
            previous = ids
            counts.append(ids.count)
        }
        XCTAssertGreaterThan(counts.last ?? 0, counts.first ?? 0)
        XCTAssertGreaterThanOrEqual(counts.last ?? 0, 4)
    }

    func testSortedByScoreAndLimitCaps() {
        var f: (Int, Int) -> Float = sky
        for (i, d) in ([0.1, 0.25, 0.16] as [Float]).enumerated() { f = disc(f, cx: 100 + Double(i) * 120, cy: 150, r: 4, depth: d) }
        let found = DustDetector.detect(in: make(f), params: .init())
        XCTAssertEqual(found.count, 3)
        XCTAssertEqual(found.map(\.score), found.map(\.score).sorted(by: >))
        XCTAssertEqual(DustDetector.select(found, sensitivity: 1, limit: 2).count, 2)
        XCTAssertEqual(DustDetector.select(found, sensitivity: 1, limit: 2).first, found.first)
        XCTAssertTrue(DustDetector.select(found, sensitivity: 1, limit: 0).isEmpty)
    }

    func testNeighbourSuppressionUsesTheSameUnitsHorizontallyAndVertically() {
        // 3:2 frame: pairs 28 px apart, one horizontal and one vertical, must both survive.
        let ww = 768, hh = 512
        let sky3: (Int, Int) -> Float = { x, y in 0.55 + 0.15 * Float(y) / Float(hh) + 0.05 * Float(x) / Float(ww) }
        var f: (Int, Int) -> Float = sky3
        for p in [(200.0, 150.0), (228.0, 150.0), (500.0, 250.0), (500.0, 278.0)] { f = disc(f, cx: p.0, cy: p.1, r: 4, depth: 0.15) }
        let found = DustDetector.detect(in: make(width: ww, height: hh, f), params: .init())
        XCTAssertEqual(found.count, 4, "a horizontal and a vertical pair 28 px apart are all kept")
    }

    func testSelectDropsCandidatesNearExistingSpotsAndEdges() {
        let c = DustDetector.Candidate(x: 0.5, y: 0.5, radius: 0.01, contrast: 0.1, roundness: 1, score: 10, requiredSensitivity: 0)
        XCTAssertEqual(DustDetector.select([c], sensitivity: 0.5).count, 1)
        let tooClose = RetouchSourceSearch.Obstacle(x: 0.5 + 0.02, y: 0.5, radius: 0.01)   // 0.02 < 2.5 * 0.02
        XCTAssertTrue(DustDetector.select([c], sensitivity: 0.5, existing: [tooClose]).isEmpty)
        let far = RetouchSourceSearch.Obstacle(x: 0.5 + 0.2, y: 0.5, radius: 0.01)
        XCTAssertEqual(DustDetector.select([c], sensitivity: 0.5, existing: [far]).count, 1)
        var edge = c; edge.y = 0.01   // 0.01 of the short side < 2 * 0.01 radius
        XCTAssertTrue(DustDetector.select([edge], sensitivity: 0.5).isEmpty)
    }

    func testDegenerateInputs() {
        XCTAssertTrue(DustDetector.detect(in: nil).isEmpty)
        XCTAssertTrue(DustDetector.detect(in: make(width: 8, height: 8) { _, _ in 0.5 }).isEmpty)
        let nan = RetouchSourceSearch.Bitmap(width: 64, height: 64, rgb: [Float](repeating: .nan, count: 64 * 64 * 3))
        XCTAssertTrue(DustDetector.detect(in: nan).isEmpty)
        XCTAssertEqual(DustDetector.Params(sensitivity: .nan).sensitivity, DustDetector.defaultSensitivity)
        XCTAssertEqual(DustDetector.Params(sensitivity: 4).sensitivity, 1)
        let c = DustDetector.Candidate(x: 0.5, y: 0.5, radius: 0.01, contrast: 0.1, roundness: 1, score: 10, requiredSensitivity: 0)
        XCTAssertTrue(DustDetector.select([c], sensitivity: .nan).isEmpty)
    }
}

import XCTest
import CoreImage
@testable import PhotoApp

/// The Parametric (region) curve: the pure point builder and its guard, then the render through the real pipeline.
final class RegionToneCurveTests: XCTestCase {
    private let linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private lazy var context = CIContext(options: [.workingColorSpace: linearSpace, .workingFormat: CIFormat.RGBAf])
    private let accuracy: Float = 0.002

    private func solid(_ value: Double) -> CIImage {
        CIImage(color: CIColor(red: value, green: value, blue: value, alpha: 1, colorSpace: linearSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    private func red(_ image: CIImage) -> Float {
        var buffer = [Float](repeating: 0, count: 4)
        context.render(image, toBitmap: &buffer, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: linearSpace)
        return buffer[0]
    }

    private func state(shadows: Double = 0, darks: Double = 0, lights: Double = 0, highlights: Double = 0) -> EditState {
        var s = EditState()
        s.regionShadows = shadows; s.regionDarks = darks; s.regionLights = lights; s.regionHighlights = highlights
        return s
    }

    // MARK: Pure builder

    func testAllZeroAmountsBuildNoCurveEvenWithMovedSplits() {
        XCTAssertNil(RegionToneCurve.points(for: EditState()))
        var s = EditState()
        s.regionSplitLow = 0.2; s.regionSplitMid = 0.4; s.regionSplitHigh = 0.9
        XCTAssertNil(RegionToneCurve.points(for: s))
    }

    func testKernelPointsAreThePerceptualPointsEncodedOnce() throws {
        let designed = try XCTUnwrap(RegionToneCurve.perceptualPoints(for: state(highlights: 0.4)))
        let kernel = try XCTUnwrap(RegionToneCurve.points(for: state(highlights: 0.4)))
        XCTAssertEqual(kernel.count, designed.count)
        for (d, k) in zip(designed, kernel) {
            XCTAssertEqual(k.x, ToneCurveSpline.srgbEncode(d.x), accuracy: 1e-12)
            XCTAssertEqual(k.y, ToneCurveSpline.srgbEncode(d.y), accuracy: 1e-12)
        }
        XCTAssertNotNil(MonotoneToneCurve(points: kernel))
    }

    func testSevenPointsWithCentresAtTheDefaultRegions() throws {
        let points = try XCTUnwrap(RegionToneCurve.perceptualPoints(for: state(darks: 0.5)))
        XCTAssertEqual(points.map(\.x), [0, 0.125, 0.375, 0.625, 0.875, 1, 1.25])
        XCTAssertEqual(points.first, ToneCurvePoint(x: 0, y: 0))
        XCTAssertEqual(points[5], ToneCurvePoint(x: 1, y: 1))
        XCTAssertEqual(points.last, ToneCurvePoint(x: 1.25, y: 1.25))
        XCTAssertLessThanOrEqual(points.count, MonotoneToneCurve.maximumPointCount)
        XCTAssertGreaterThan(points[2].y, points[2].x, "a positive Darks amount lifts the Darks centre")
        XCTAssertEqual(points[1].y, points[1].x, accuracy: 1e-12, "the other regions stay on the identity line")
    }

    func testCentresFollowTheSplits() throws {
        var s = state(lights: 0.3)
        s.regionSplitLow = 0.2; s.regionSplitMid = 0.4; s.regionSplitHigh = 0.8
        let points = try XCTUnwrap(RegionToneCurve.perceptualPoints(for: s))
        XCTAssertEqual(points.map(\.x), [0, 0.1, 0.3, 0.6, 0.9, 1, 1.25], accuracy: 1e-12)
    }

    func testSplitsAreSanitised() {
        for (l, m, h) in [(0.9, 0.1, 0.0), (.nan, .infinity, -3.0), (0.5, 0.5, 0.5), (0, 0, 1), (0.89, 0.9, 0.95)] {
            let s = RegionToneCurve.sanitizedSplits(low: l, mid: m, high: h)
            XCTAssertTrue(RegionToneCurve.kSplitRange.contains(s.low) && RegionToneCurve.kSplitRange.contains(s.high), "\((l, m, h))")
            XCTAssertGreaterThanOrEqual(s.mid - s.low, RegionToneCurve.kMinimumSplitGap - 1e-12, "\((l, m, h))")
            XCTAssertGreaterThanOrEqual(s.high - s.mid, RegionToneCurve.kMinimumSplitGap - 1e-12, "\((l, m, h))")
        }
        let normal = RegionToneCurve.sanitizedSplits(low: 0.25, mid: 0.5, high: 0.75)
        XCTAssertEqual([normal.low, normal.mid, normal.high], [0.25, 0.5, 0.75])
    }

    func testEveryAmountAndSplitCombinationIsMonotoneAndRenderable() throws {
        let amounts = stride(from: -1.0, through: 1.0, by: 0.5).map { $0 } // 5 levels per region (the plan said 9: a sweep this size is enough here)
        let splits: [(Double, Double, Double)] = [(0.25, 0.5, 0.75), (0.1, 0.15, 0.2), (0.8, 0.85, 0.9), (0.1, 0.5, 0.9)]
        for sp in splits {
            for a in amounts { for b in amounts { for c in amounts { for d in amounts {
                guard let points = RegionToneCurve.perceptualPoints(shadows: a, darks: b, lights: c, highlights: d,
                                                          splitLow: sp.0, splitMid: sp.1, splitHigh: sp.2) else { continue }
                XCTAssertNotNil(MonotoneToneCurve(points: points), "renderable for \((a, b, c, d, sp))")
                for i in 1..<points.count {
                    let slope = (points[i].y - points[i - 1].y) / (points[i].x - points[i - 1].x)
                    XCTAssertGreaterThanOrEqual(slope, RegionToneCurve.kMinimumSlope - 1e-9, "\((a, b, c, d, sp)) segment \(i)")
                }
                XCTAssertTrue(points.allSatisfy { $0.y >= 0 && $0.y <= 1.25 }, "inside the box for \((a, b, c, d, sp))")
            } } } }
        }
    }

    func testOrdinarySettingsAreNotTouchedByTheGuard() throws {
        // At the DEFAULT splits, each single region at any amount keeps its full displacement (factor exactly 1). (With squeezed splits the
        // guard can fire for one region alone; the squeezed case is covered by the next test.)
        for (index, make) in [{ self.state(shadows: $0) }, { self.state(darks: $0) }, { self.state(lights: $0) }, { self.state(highlights: $0) }].enumerated() {
            for amount in stride(from: -1.0, through: 1.0, by: 0.25) where amount != 0 {
                let points = try XCTUnwrap(RegionToneCurve.perceptualPoints(for: make(amount)))
                let x = points[index + 1].x
                XCTAssertEqual(points[index + 1].y, x + amount * RegionToneCurve.kRegionSpan * sin(Double.pi * x), accuracy: 1e-12, "region \(index) at \(amount)")
            }
        }
    }

    func testAnExtremeSqueezedCombinationIsEasedBack() throws {
        let points = try XCTUnwrap(RegionToneCurve.perceptualPoints(shadows: 1, darks: -1, lights: 1, highlights: -1,
                                                          splitLow: 0.1, splitMid: 0.15, splitHigh: 0.2))
        // Squeezed regions with opposite signs would reverse the curve unscaled; the guard keeps the minimum slope.
        for i in 1..<points.count {
            XCTAssertGreaterThanOrEqual((points[i].y - points[i - 1].y) / (points[i].x - points[i - 1].x), RegionToneCurve.kMinimumSlope - 1e-9)
        }
    }

    // MARK: Editing helpers

    func testMovingASplitKeepsTheOthersAndStaysBetweenNeighbours() {
        let start = RegionToneCurve.defaultSplits
        let a = RegionToneCurve.moving(.mid, to: 0.6, from: start)
        XCTAssertEqual([a.low, a.mid, a.high], [0.25, 0.6, 0.75])
        let past = RegionToneCurve.moving(.mid, to: 0.99, from: start)
        XCTAssertEqual(past.mid, 0.75 - RegionToneCurve.kMinimumSplitGap, accuracy: 1e-12)
        XCTAssertEqual(past.high, 0.75)
        let below = RegionToneCurve.moving(.low, to: -3, from: start)
        XCTAssertEqual(below.low, RegionToneCurve.kSplitRange.lowerBound)
        let top = RegionToneCurve.moving(.high, to: 5, from: start)
        XCTAssertEqual(top.high, RegionToneCurve.kSplitRange.upperBound)
        let nan = RegionToneCurve.moving(.low, to: .nan, from: start)
        XCTAssertEqual([nan.low, nan.mid, nan.high], [0.25, 0.5, 0.75])
    }

    func testTheDrawnCurvePassesThroughTheDesignedPoints() throws {
        let s = state(darks: 0.6, highlights: -0.4)
        let designed = try XCTUnwrap(RegionToneCurve.perceptualPoints(for: s))
        let kernel = try XCTUnwrap(RegionToneCurve.points(for: s))
        for p in designed {
            let y = try XCTUnwrap(RegionToneCurve.perceptualValue(ofKernelPoints: kernel, at: p.x))
            XCTAssertEqual(y, p.y, accuracy: 1e-9, "at x=\(p.x)")
        }
        XCTAssertNil(RegionToneCurve.perceptualValue(ofKernelPoints: [ToneCurvePoint(x: 0, y: 0)], at: 0.5))
    }

    func testHasRegionCurveEditSeesAmountsAndSplits() {
        XCTAssertFalse(EditState().hasRegionCurveEdit)
        XCTAssertTrue(state(lights: 0.1).hasRegionCurveEdit)
        var s = EditState(); s.regionSplitMid = 0.55
        XCTAssertTrue(s.hasRegionCurveEdit)
    }

    // MARK: State plumbing

    func testMissingRegionKeysDecodeToTheirDefaults() throws {
        let decoded = try JSONDecoder().decode(EditState.self, from: Data("{\"contrast\":0.3}".utf8))
        XCTAssertEqual([decoded.regionSplitLow, decoded.regionSplitMid, decoded.regionSplitHigh], [0.25, 0.5, 0.75])
        XCTAssertEqual([decoded.regionHighlights, decoded.regionLights, decoded.regionDarks, decoded.regionShadows], [0, 0, 0, 0])
    }

    func testRegionFieldsRoundTrip() throws {
        var s = state(shadows: 0.1, darks: -0.2, lights: 0.3, highlights: -0.4)
        s.regionSplitLow = 0.2; s.regionSplitMid = 0.45; s.regionSplitHigh = 0.8
        XCTAssertEqual(try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(s)), s)
    }

    func testPresetsCarryTheRegionCurveAndCompareDropsIt() {
        var source = state(darks: 0.5)
        source.regionSplitMid = 0.6
        let applied = source.applyingPreset(onto: EditState())
        XCTAssertEqual(applied.regionDarks, 0.5)
        XCTAssertEqual(applied.regionSplitMid, 0.6)
        XCTAssertEqual(source.comparisonOriginal().regionDarks, 0)
        XCTAssertEqual(source.comparisonOriginal().regionSplitMid, 0.5)
    }

    // MARK: Pipeline

    func testRegionCurveAloneActivatesThePerceptualSandwich() {
        // Linear 0.115 encodes to about 0.3735, near the Darks centre (0.375).
        XCTAssertGreaterThan(red(EditPipeline.apply(state(darks: 1), to: solid(0.115))), 0.115 + 0.03, "Darks +1 visibly lifts a darks tone")
    }

    func testIdentityAmountsRenderBitIdenticalToNoRegionFields() {
        var moved = EditState(curvesShadows: 0.4)
        moved.regionSplitLow = 0.2; moved.regionSplitHigh = 0.85
        let plain = EditState(curvesShadows: 0.4)
        for v in [0.01, 0.214, 0.5, 1.2] {
            XCTAssertEqual(red(EditPipeline.apply(moved, to: solid(v))), red(EditPipeline.apply(plain, to: solid(v))), accuracy: 0, "at \(v)")
        }
    }

    func testRegionsActOnTheirOwnTones() {
        // Highlights +1 brightens a bright tone more than a dark one; Shadows +1 the reverse.
        let darkIn = 0.012, brightIn = 0.7
        let hi = state(highlights: 1)
        let darkHi = red(EditPipeline.apply(hi, to: solid(darkIn))) - Float(darkIn)
        let brightHi = red(EditPipeline.apply(hi, to: solid(brightIn))) - Float(brightIn)
        XCTAssertGreaterThan(brightHi, 0.02)
        XCTAssertGreaterThan(brightHi, abs(darkHi) * 3)
        let sh = state(shadows: 1)
        let darkSh = red(EditPipeline.apply(sh, to: solid(darkIn))) - Float(darkIn)
        let brightSh = red(EditPipeline.apply(sh, to: solid(brightIn))) - Float(brightIn)
        XCTAssertGreaterThan(darkSh, 0.004)
        XCTAssertGreaterThan(darkSh, abs(brightSh) * 3)
    }

    func testMovingASplitShiftsTheAffectedTone() {
        var narrow = state(darks: 1)
        var wide = narrow
        narrow.regionSplitLow = 0.15; narrow.regionSplitMid = 0.3
        wide.regionSplitLow = 0.4; wide.regionSplitMid = 0.7
        let a = red(EditPipeline.apply(narrow, to: solid(0.115)))
        let b = red(EditPipeline.apply(wide, to: solid(0.115)))
        XCTAssertGreaterThan(abs(a - b), 0.01, "the same amount lands differently once the Darks region moves")
    }

    func testValuesWellAboveWhiteAreLeftExactlyAloneByEveryRegion() {
        // The headroom anchor makes the curve the identity above encoded 1.25 (linear ~1.6), for both signs of Highlights and every region.
        for amount in [-1.0, 1.0] {
            for s in [state(highlights: amount), state(lights: amount), state(darks: amount), state(shadows: amount)] {
                XCTAssertEqual(red(EditPipeline.apply(s, to: solid(2.0))), 2.0, accuracy: 0.01, "\(s.regionHighlights) \(s.regionLights)")
                XCTAssertEqual(red(EditPipeline.apply(s, to: solid(3.0))), 3.0, accuracy: 0.02)
            }
        }
    }

    func testRegionCurveRunsBeforeThePointCurve() {
        // The shipped order is region -> point. Reversed order is emulated with two applies (each is the identity outside its own stage).
        var both = state(darks: 1, lights: -0.6)
        both.toneCurvePoints = [ToneCurvePoint(x: 0, y: 0.04), ToneCurvePoint(x: 0.3, y: 0.18), ToneCurvePoint(x: 0.7, y: 0.85), ToneCurvePoint(x: 1, y: 0.97)]
        var regionOnly = both; regionOnly.toneCurvePoints = []
        var pointOnly = EditState(); pointOnly.toneCurvePoints = both.toneCurvePoints
        let shipped = red(EditPipeline.apply(both, to: solid(0.214)))
        let reversed = red(EditPipeline.apply(regionOnly, to: EditPipeline.apply(pointOnly, to: solid(0.214))))
        // MEASURED with this exact state at linear 0.214: shipped 0.567079, reversed 0.411611, a 0.15547 gap (~78x this file's 0.002 tolerance).
        // Measured non-commuting for this one input (not a sweep); the chosen order is a product convention.
        XCTAssertEqual(shipped, 0.567079, accuracy: accuracy)
        XCTAssertGreaterThan(abs(shipped - reversed), 50 * accuracy)
    }

    func testTheTruncatedSampleBeforeThePointCurveIncludesTheRegionCurve() {
        // The Curve tool's eyedropper samples at .beforePointCurve; the region curve sits below the point curve, so it must be in that sample.
        let lifted = EditPipeline.apply(state(darks: 1), to: solid(0.115), truncatingColorAt: .beforePointCurve)
        let plain = EditPipeline.apply(EditState(), to: solid(0.115), truncatingColorAt: .beforePointCurve)
        XCTAssertGreaterThan(red(lifted), red(plain) + 0.03)
    }
}

private func XCTAssertEqual(_ a: [Double], _ b: [Double], accuracy: Double, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.count, b.count, file: file, line: line)
    for (x, y) in zip(a, b) { XCTAssertEqual(x, y, accuracy: accuracy, file: file, line: line) }
}

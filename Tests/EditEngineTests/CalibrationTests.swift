import XCTest
import CoreImage
import simd
@testable import PhotoApp

/// Calibration: the pure matrix, the state plumbing, and the real kernel through `EditPipeline`.
final class CalibrationTests: XCTestCase {
    private let linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private lazy var context = CIContext(options: [.workingColorSpace: linearSpace, .workingFormat: CIFormat.RGBAf])
    private let accuracy: Float = 0.002

    private func pixel(_ state: EditState, r: Double, g: Double, b: Double, a: Double = 1) -> (r: Float, g: Float, b: Float, a: Float) {
        let color = CIColor(red: r, green: g, blue: b, alpha: a, colorSpace: linearSpace)!
        let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        var buffer = [Float](repeating: 0, count: 4)
        context.render(EditPipeline.apply(state, to: image), toBitmap: &buffer, rowBytes: 16,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: linearSpace)
        return (buffer[0], buffer[1], buffer[2], buffer[3])
    }

    private func state(tint: Double = 0, rh: Double = 0, rs: Double = 0, gh: Double = 0, gs: Double = 0, bh: Double = 0, bs: Double = 0) -> EditState {
        var s = EditState()
        s.calibrationShadowTint = tint
        s.calibrationRedHue = rh; s.calibrationRedSaturation = rs
        s.calibrationGreenHue = gh; s.calibrationGreenSaturation = gs
        s.calibrationBlueHue = bh; s.calibrationBlueSaturation = bs
        return s
    }

    // MARK: Matrix

    func testIdentityHasNoMatrixAndTintAloneHasNoMatrix() {
        XCTAssertNil(CalibrationMath.matrix(for: EditState()))
        XCTAssertFalse(CalibrationMath.isActive(EditState()))
        XCTAssertNil(CalibrationMath.matrix(for: state(tint: 0.7)))
        XCTAssertTrue(CalibrationMath.isActive(state(tint: 0.7)))
    }

    func testEveryCombinationIsInvertibleAndKeepsNeutralsNeutral() throws {
        let values = [-1.0, -0.5, 0, 0.5, 1]
        for rh in values { for rs in values { for gh in values { for gs in values { for bh in values { for bs in values {
            let s = state(rh: rh, rs: rs, gh: gh, gs: gs, bh: bh, bs: bs)
            guard CalibrationMath.matrixIsActive(s) else { continue }
            let m = try XCTUnwrap(CalibrationMath.matrix(for: s), "a matrix always exists (extremes are eased back): \((rh, rs, gh, gs, bh, bs))")
            let white = m * simd_double3(1, 1, 1)
            XCTAssertEqual(white.x, 1, accuracy: 1e-9); XCTAssertEqual(white.y, 1, accuracy: 1e-9); XCTAssertEqual(white.z, 1, accuracy: 1e-9)
        } } } } } }
    }

    func testAnExtremeCombinationIsEasedContinuouslyNotDroppedToIdentity() throws {
        // This corner (one of the many the full grid finds too extreme to invert) is eased back, and a small slider step moves the result a small amount.
        let a = try XCTUnwrap(CalibrationMath.matrix(for: state(rh: -1, rs: -1, gh: -1, gs: -1, bh: 1, bs: -1)))
        let b = try XCTUnwrap(CalibrationMath.matrix(for: state(rh: -1, rs: -1, gh: -1, gs: -1, bh: 1, bs: -0.98)))
        for c in 0..<3 { for r in 0..<3 { XCTAssertEqual(a[c][r], b[c][r], accuracy: 0.1) } }
        XCTAssertNotEqual(a, matrix_identity_double3x3, "eased, not identity")
    }

    func testSaturationScalesTheColumnsChromaAndHueRotatesIt() throws {
        // Red saturation +1 makes the red column more saturated (larger spread) before the neutral correction would matter much.
        let plain = try XCTUnwrap(CalibrationMath.matrix(for: state(rs: 0.001)))
        let more = try XCTUnwrap(CalibrationMath.matrix(for: state(rs: 1)))
        XCTAssertGreaterThan(more[0][0] - more[0][1], plain[0][0] - plain[0][1])
        // Red hue +1: the red column gains green (positive = red towards green, the convention), and loses blue.
        let hue = try XCTUnwrap(CalibrationMath.matrix(for: state(rh: 1)))
        XCTAssertGreaterThan(hue[0][1], plain[0][1])
        XCTAssertLessThan(hue[0][2], plain[0][2], "and loses blue")
    }

    func testNeutralPreservationRescalesTheOtherPrimaries() throws {
        // Measured by the reviewer with a scratch copy of the maths: Red Hue +1 -> green column x0.634, blue column x1.268.
        let m = try XCTUnwrap(CalibrationMath.matrix(for: state(rh: 1)))
        XCTAssertEqual(m[1][1], 0.634, accuracy: 0.02, "pure green gain")
        XCTAssertEqual(m[2][2], 1.268, accuracy: 0.02, "pure blue gain")
        let sat = try XCTUnwrap(CalibrationMath.matrix(for: state(rs: -1)))
        XCTAssertEqual(sat[1][1], 0.667, accuracy: 0.02)
        XCTAssertEqual(sat[2][2], 0.667, accuracy: 0.02)
    }

    func testRowsAreTheMatrixRows() throws {
        let m = try XCTUnwrap(CalibrationMath.matrix(for: state(gh: 0.6, bs: -0.4)))
        for i in 0..<3 {
            let row = CalibrationMath.row(i, of: m)
            for j in 0..<3 { XCTAssertEqual(row[j], m[j][i], accuracy: 1e-12) }
        }
        XCTAssertEqual(CalibrationMath.row(1, of: nil), [0, 1, 0])
    }

    // MARK: State plumbing

    func testStateDefaultsDecodeFromAnEmptyObjectAndRoundTrip() throws {
        let empty = try JSONDecoder().decode(EditState.self, from: Data("{}".utf8))
        XCTAssertFalse(CalibrationMath.isActive(empty))
        let s = state(tint: 0.3, rh: -0.2, rs: 0.5, gh: 0.1, gs: -0.6, bh: 0.9, bs: -1)
        XCTAssertEqual(try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(s)), s)
    }

    func testCompareDropsCalibrationButPresetsDoNotCarryIt() {
        let s = state(tint: 0.5, rh: 0.5)
        XCTAssertFalse(CalibrationMath.isActive(s.comparisonOriginal()))
        XCTAssertFalse(CalibrationMath.isActive(s.applyingPreset(onto: EditState())), "calibration is camera-specific: a preset leaves it alone")
        var target = EditState(); target.calibrationRedHue = 0.4
        XCTAssertEqual(s.applyingPreset(onto: target).calibrationRedHue, 0.4, "the target's own calibration survives a preset")
    }

    // MARK: Kernel

    func testGreyStaysGreyForEveryPrimaryShift() {
        for s in [state(rh: 1), state(gs: -1), state(bh: -1, bs: 1), state(rh: 0.7, rs: 0.5, gh: -0.7, bh: 0.3)] {
            for v in [0.02, 0.214, 0.6, 1.4] {
                let p = pixel(s, r: v, g: v, b: v)
                XCTAssertEqual(p.r, Float(v), accuracy: accuracy); XCTAssertEqual(p.g, Float(v), accuracy: accuracy); XCTAssertEqual(p.b, Float(v), accuracy: accuracy)
            }
        }
    }

    func testRedSaturationRaisesTheSpreadOfARedPixelAndTheKernelMatchesTheMatrix() throws {
        let s = state(rs: 1)
        let base = pixel(EditState(), r: 0.5, g: 0.2, b: 0.2)
        let out = pixel(s, r: 0.5, g: 0.2, b: 0.2)
        XCTAssertGreaterThan(out.r - out.g, base.r - base.g + 0.01)
        let m = try XCTUnwrap(CalibrationMath.matrix(for: s))
        let expected = m * simd_double3(0.5, 0.2, 0.2)
        XCTAssertEqual(Double(out.r), expected.x, accuracy: 0.002)
        XCTAssertEqual(Double(out.g), expected.y, accuracy: 0.002)
        XCTAssertEqual(Double(out.b), expected.z, accuracy: 0.002)
    }

    func testShadowTintActsOnShadowsOnlyAndOnGreenOnly() {
        let s = state(tint: 1)
        let dark = pixel(s, r: 0.02, g: 0.02, b: 0.02)
        XCTAssertLessThan(dark.g, 0.02 * 0.8, "positive tint removes green (more magenta) in the shadows")
        XCTAssertEqual(dark.r, 0.02, accuracy: 0.0005); XCTAssertEqual(dark.b, 0.02, accuracy: 0.0005)
        let bright = pixel(s, r: 0.9, g: 0.9, b: 0.9)
        XCTAssertEqual(bright.g, 0.9, accuracy: accuracy, "no effect on bright tones")
        let greener = pixel(state(tint: -1), r: 0.02, g: 0.02, b: 0.02)
        XCTAssertGreaterThan(greener.g, 0.02 * 1.2, "negative tint adds green")
    }

    func testHeadroomAndAlphaSurvive() {
        let s = state(tint: 0.8, rh: 0.5, bs: 0.5)
        XCTAssertGreaterThan(pixel(s, r: 1.5, g: 1.5, b: 1.5).g, 1.4)
        let half = pixel(state(rs: 1), r: 0.5, g: 0.2, b: 0.2, a: 0.5)
        XCTAssertEqual(half.a, 0.5, accuracy: 0.001)
        let opaque = pixel(state(rs: 1), r: 0.5, g: 0.2, b: 0.2, a: 1)
        // A premultiplied half-alpha pixel must give half the premultiplied output of the same colour at full alpha (colour unchanged).
        XCTAssertEqual(half.r, opaque.r * 0.5, accuracy: 0.003)
    }

    func testCalibrationAloneActivatesTheStage() {
        XCTAssertNotEqual(pixel(state(tint: 1), r: 0.02, g: 0.02, b: 0.02).g, 0.02, "a calibration-only edit must render")
    }
}

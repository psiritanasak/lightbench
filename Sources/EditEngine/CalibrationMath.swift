import Foundation
import simd

/// Calibration's colour matrix (pure maths). Lightroom's Calibration moves the camera's red/green/blue PRIMARIES; this app has no
/// per-camera profile data, so the same idea is applied to the working space's own primaries as RELATIVE shifts.
///
/// Each primary column starts as its basis vector. Its chroma (the part off the grey axis) is rotated about the grey axis by
/// `hue * kMaxHueDegrees` and scaled by `1 + saturation * kSaturationSpan`; its mean (1/3) is untouched. The three shifted columns are
/// then rescaled (a diagonal correction) so that a neutral stays EXACTLY neutral: M * (1,1,1) = (1,1,1). All numbers are by-eye
/// conventions, not measurements. KNOWN, BY DESIGN: keeping neutrals neutral re-weights the OTHER two primaries. Computed with a scratch copy
/// of `build` (reviewer): Red Hue +1 alone scales a pure green to about x0.63 and a pure blue to about x1.27 (Red Saturation -1: both x0.67),
/// pinned by `testNeutralPreservationRescalesTheOtherPrimaries`. About 16% of the 5^6 slider grid (mostly the +-1 corners) is eased back,
/// and combinations at the extremes can produce negative output channels (the working space is extended range, so they pass through).
/// The hue DIRECTION (positive = rotate red towards green) is a convention too. A shift too extreme to
/// invert safely is eased back by one common factor (largest valid, bisection) instead of failing; ordinary shifts are untouched.
enum CalibrationMath {
    static let kMaxHueDegrees = 30.0
    static let kSaturationSpan = 0.6
    /// Stops of GREEN removed (positive tint = more magenta) at full shadow weight and slider +1; a by-eye convention.
    static let kShadowTintStops = 0.5
    /// The shadow weight falls from 1 at black to 0 at this ENCODED (perceptual) luminance (about linear 0.21). It is computed on the
    /// PRE-exposure luma (the stage runs before Exposure), so Exposure / Auto Tone move the band they act on.
    static let kShadowEdge = 0.5

    /// True when any calibration slider is away from 0.
    static func isActive(_ s: EditState) -> Bool { matrixIsActive(s) || s.calibrationShadowTint != 0 }

    static func matrixIsActive(_ s: EditState) -> Bool {
        s.calibrationRedHue != 0 || s.calibrationRedSaturation != 0 || s.calibrationGreenHue != 0
            || s.calibrationGreenSaturation != 0 || s.calibrationBlueHue != 0 || s.calibrationBlueSaturation != 0
    }

    private static func clamp(_ v: Double) -> Double { v.isFinite ? min(max(v, -1), 1) : 0 }

    /// The 3x3 matrix to apply to linear RGB (rows are what the kernel dots with the pixel), or nil for identity.
    static func matrix(for s: EditState) -> simd_double3x3? {
        guard matrixIsActive(s) else { return nil }
        let shifts = [(clamp(s.calibrationRedHue), clamp(s.calibrationRedSaturation)),
                      (clamp(s.calibrationGreenHue), clamp(s.calibrationGreenSaturation)),
                      (clamp(s.calibrationBlueHue), clamp(s.calibrationBlueSaturation))]
        if let full = build(shifts, factor: 1) { return full }
        // Too extreme to invert safely: ease ALL shifts back by one common factor (the largest valid one, found by bisection) rather than
        // jumping to identity. Factor 0 is the identity and always valid.
        var lo = 0.0, hi = 1.0
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            if build(shifts, factor: mid) != nil { lo = mid } else { hi = mid }
        }
        return build(shifts, factor: lo)
    }

    private static func build(_ shifts: [(Double, Double)], factor: Double) -> simd_double3x3? {
        let grey = simd_double3(repeating: 1.0 / 3.0)
        let axis = simd_normalize(simd_double3(1, 1, 1))
        var columns: [simd_double3] = []
        for (index, shift) in shifts.enumerated() {
            var basis = simd_double3(0, 0, 0)
            basis[index] = 1
            let chroma = basis - grey
            let theta = shift.0 * factor * kMaxHueDegrees * Double.pi / 180
            // Rodrigues: rotate `chroma` (perpendicular to the axis) about the grey axis.
            let rotated = chroma * cos(theta) + simd_cross(axis, chroma) * sin(theta)
            columns.append(grey + rotated * (1 + shift.1 * factor * kSaturationSpan))
        }
        let raw = simd_double3x3(columns[0], columns[1], columns[2])
        guard abs(simd_determinant(raw)) > 0.05 else { return nil }
        let d = raw.inverse * simd_double3(1, 1, 1)
        guard d.x.isFinite, d.y.isFinite, d.z.isFinite, d.x > 0.2, d.y > 0.2, d.z > 0.2 else { return nil }
        return simd_double3x3(columns[0] * d.x, columns[1] * d.y, columns[2] * d.z)
    }

    /// Row `i` of `matrix` as an array, or the identity row when there is no matrix.
    static func row(_ i: Int, of matrix: simd_double3x3?) -> [Double] {
        guard let m = matrix else { return (0..<3).map { $0 == i ? 1 : 0 } }
        return (0..<3).map { m[$0][i] }   // simd is column-major: m[column][row]
    }

    /// The tint's green gain exponent (stops, negative = less green) at slider value `tint`, before the per-pixel shadow weight.
    static func tintStops(_ tint: Double) -> Double { -clamp(tint) * kShadowTintStops }
}

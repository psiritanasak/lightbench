import Foundation

/// The Parametric (region) tone curve: four region amounts (Shadows, Darks, Lights, Highlights) between three movable splits become the
/// control points of a monotone curve that the existing point-curve kernel renders. Pure maths, no Core Image.
///
/// DOMAIN: the splits and region centres are fractions of the ordinary sRGB-ENCODED tone axis (what a user reads as "25% / 50% / 75%").
/// `PointToneCurve.cikernel` takes its control points on a doubly encoded axis (it encodes its already-encoded input again), so
/// `points(...)` maps every point through one more `srgbEncode` (x and y; monotone, ends fixed) while `perceptualPoints(...)` is the curve
/// as designed. Without that map the "Darks" centre (x = 0.375) would sit at linear decode(decode(0.375)) = about 0.013 instead of decode(0.375) = about 0.116 (derived by arithmetic, not rendered).
///
/// Shape (all by-eye conventions, not measurements): one control point at the CENTRE of each region, lifted by
/// `amount * kRegionSpan * sin(pi * x)` from the identity line (so the lift fades towards black and white), plus the fixed ends (0,0) and
/// (1,1), plus a HEADROOM anchor at (1.25, 1.25): without it the curve's end tangent is the last secant, which scales values above 1.0 (Highlights -1 pushed linear 1.5 to about 2.06, +1 pulled it to about 1.10, computed by the reviewer). With the anchor the curve is exactly the identity above encoded 1.25 (linear ~1.6) and eases back to it between 1.0 and 1.25. Seven points, under `MonotoneToneCurve.maximumPointCount`. The lift fades towards black and white inside 0...1.
///
/// Monotone guard (the D64 idea): every displacement is scaled by ONE common factor, just far enough that no segment's slope falls below
/// `kMinimumSlope`. A segment's slope is linear in that factor and 1 at factor 0, so the largest safe factor has a closed form; settings
/// that never get near a reversal are returned unchanged (factor exactly 1).
enum RegionToneCurve {
    /// How far a region amount of +/-1 moves the curve at the middle of its region, before the sine fade.
    static let kRegionSpan: Double = 0.25
    /// Encoded position of the identity anchor above white that keeps headroom (values above 1.0) from being scaled by the Highlights region.
    static let kHeadroomAnchor: Double = 1.25
    /// The lowest slope any segment may reach (identity is 1). Keeps the curve invertible and well away from the kernel's steepness limits.
    static let kMinimumSlope: Double = 0.05
    /// The splits are clamped to this range and kept at least `kMinimumSplitGap` apart, in order.
    static let kSplitRange: ClosedRange<Double> = 0.1...0.9
    static let kMinimumSplitGap: Double = 0.05

    /// The three splits made safe: finite, in range, strictly ordered with a gap. A hand-edited sidecar can never produce a degenerate curve.
    static func sanitizedSplits(low: Double, mid: Double, high: Double) -> (low: Double, mid: Double, high: Double) {
        let lo = kSplitRange.lowerBound, hi = kSplitRange.upperBound, gap = kMinimumSplitGap
        func finite(_ v: Double, _ fallback: Double) -> Double { v.isFinite ? v : fallback }
        var l = min(max(finite(low, 0.25), lo), hi - 2 * gap)
        var m = min(max(finite(mid, 0.5), l + gap), hi - gap)
        var h = min(max(finite(high, 0.75), m + gap), hi)
        // Re-settle from the top in case the upper clamps pushed a value back below its neighbour's minimum.
        m = min(m, h - gap)
        l = min(l, m - gap)
        h = max(h, m + gap)
        return (l, m, h)
    }

    /// The control points, or nil when all four amounts are 0 (the stage is skipped; moving a split alone never changes the render).
    static func points(for state: EditState) -> [ToneCurvePoint]? {
        points(shadows: state.regionShadows, darks: state.regionDarks, lights: state.regionLights, highlights: state.regionHighlights,
               splitLow: state.regionSplitLow, splitMid: state.regionSplitMid, splitHigh: state.regionSplitHigh)
    }

    /// The curve as designed, on the sRGB-encoded axis (the UI draws this); `points(...)` is the same curve in the kernel's domain.
    static func perceptualPoints(for state: EditState) -> [ToneCurvePoint]? {
        perceptualPoints(shadows: state.regionShadows, darks: state.regionDarks, lights: state.regionLights, highlights: state.regionHighlights,
                         splitLow: state.regionSplitLow, splitMid: state.regionSplitMid, splitHigh: state.regionSplitHigh)
    }

    static func points(shadows: Double, darks: Double, lights: Double, highlights: Double,
                       splitLow: Double, splitMid: Double, splitHigh: Double) -> [ToneCurvePoint]? {
        perceptualPoints(shadows: shadows, darks: darks, lights: lights, highlights: highlights,
                         splitLow: splitLow, splitMid: splitMid, splitHigh: splitHigh)?
            .map { ToneCurvePoint(x: ToneCurveSpline.srgbEncode($0.x), y: ToneCurveSpline.srgbEncode($0.y)) }
    }

    static func perceptualPoints(shadows: Double, darks: Double, lights: Double, highlights: Double,
                                 splitLow: Double, splitMid: Double, splitHigh: Double) -> [ToneCurvePoint]? {
        let amounts = [shadows, darks, lights, highlights].map { $0.isFinite ? min(max($0, -1), 1) : 0 }
        guard amounts.contains(where: { $0 != 0 }) else { return nil }
        let s = sanitizedSplits(low: splitLow, mid: splitMid, high: splitHigh)
        let centres = [s.low / 2, (s.low + s.mid) / 2, (s.mid + s.high) / 2, (s.high + 1) / 2]
        let displacements = zip(centres, amounts).map { x, a in a * kRegionSpan * sin(Double.pi * x) }

        let xs = [0] + centres + [1, kHeadroomAnchor]
        let ds = [0] + displacements + [0, 0]
        // Largest factor in [0, 1] keeping every segment's slope >= kMinimumSlope: slope(f) = 1 + f * (dd / dx).
        var factor = 1.0
        for i in 1..<xs.count {
            let dx = xs[i] - xs[i - 1]
            let slopeChange = (ds[i] - ds[i - 1]) / dx
            if slopeChange < 0 {
                factor = min(factor, (1 - kMinimumSlope) / -slopeChange)
            }
        }
        return zip(xs, ds).map { ToneCurvePoint(x: $0, y: $0 + factor * $1) }
    }

    // MARK: - Editing helpers (the UI's split thumbs and curve drawing)

    /// Which split a thumb moves.
    enum Split: Int, CaseIterable { case low = 0, mid, high }

    static let defaultSplits: (low: Double, mid: Double, high: Double) = (0.25, 0.5, 0.75)

    /// One split dragged to `value`, the other two untouched: the result is clamped between its neighbours (never past them, always at
    /// least `kMinimumSplitGap` away) and into `kSplitRange`. Starts from the sanitised splits, so a bad stored value cannot leak through.
    static func moving(_ split: Split, to value: Double, from current: (low: Double, mid: Double, high: Double)) -> (low: Double, mid: Double, high: Double) {
        var s = sanitizedSplits(low: current.low, mid: current.mid, high: current.high)
        guard value.isFinite else { return s }
        switch split {
        case .low: s.low = min(max(value, kSplitRange.lowerBound), s.mid - kMinimumSplitGap)
        case .mid: s.mid = min(max(value, s.low + kMinimumSplitGap), s.high - kMinimumSplitGap)
        case .high: s.high = min(max(value, s.mid + kMinimumSplitGap), kSplitRange.upperBound)
        }
        return s
    }

    /// The curve's output at one point of the sRGB-encoded axis, for DRAWING (kernel points in, perceptual value out): the same transfer
    /// the kernel applies, `decode(curve(encode(x)))` on the kernel-domain control points. Nil if the points are not renderable.
    static func perceptualValue(ofKernelPoints kernelPoints: [ToneCurvePoint], at x: Double) -> Double? {
        guard let curve = MonotoneToneCurve(points: kernelPoints) else { return nil }
        return ToneCurveSpline.srgbDecode(curve.curveValue(atEncoded: ToneCurveSpline.srgbEncode(x)))
    }
}

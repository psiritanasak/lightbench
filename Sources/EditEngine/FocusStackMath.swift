import Foundation
import simd

/// Pure reference maths for focus stacking (`FocusStackFilter`'s kernels mirror it; `FocusStackMathTests` compares them). Frames are assumed
/// ALIGNED to one pixel grid. A pixel's merged colour is the weighted mean of every valid frame's colour, each weighted by how sharp that frame is
/// there relative to the sharpest frame there (`weight`). The constants are by-eye conventions tuned on the one synthetic fixture in
/// `FocusStackMergerTests` (see its PROBE output), not derived. `FocusStackMathTests.testKernelMatchesTheMirror...` compares `merge` with the GPU
/// accumulate/finalize passes on solid frames. `Sample.sharpness` is the sharpness AFTER multiplication by the frame's validity (that is what
/// `FocusStackFilter.sharpness(of:)` produces), so the maximum over all samples equals the maximum over the valid ones.
enum FocusStackMath {
    /// Frames beyond this are refused (a stack larger than this is rare and the accumulate passes are sequential). MEASURED once
    /// (`FocusStackMergerTests.testTwelveFramesOfTwentyFourMegapixelsPerf`, opt-in, synthetic 6000x4000 JPEGs, 8 GB M1, chained alignment on): 12 frames
    /// took 218 s end to end. The process peak resident size was 332 MB, which is only the peak reached while BUILDING the fixture (the merge did not raise it above
    /// that); GPU/IOSurface memory was not measured. Caveat: another test suite was running on the machine during that single run, so the time is an
    /// upper bound under load, not a clean figure.
    static let maxFrames = 12
    /// Exponent of the sharpness ratio: 1 is a plain sharpness-proportional blend, large is a hard pick.
    static let power: Float = 4
    /// Added to every weight so the sum stays positive wherever any frame is valid.
    static let floorWeight: Float = 0.004
    /// Added to the largest sharpness in the ratio, so a flat region (where the sharpness is only noise) does not turn noise into a pick. A by-eye convention
    /// (about 1/255 of the encoded-luma range, the size of one 8-bit step); the noise level of real frames was not measured.
    static let noiseFloor: Float = 0.004
    /// Standard deviation, as a fraction of the frame's short edge, of the Gaussian that turns the Laplacian magnitude into local sharpness.
    static let sharpnessBlurFraction: Float = 0.004

    /// The weight of a frame with sharpness `s` at a pixel where the sharpest frame has `maxSharpness` and the frame's coverage is `validity`.
    static func weight(sharpness s: Float, maxSharpness m: Float, validity: Float) -> Float {
        guard validity > 0 else { return 0 }
        let ratio = max(s, 0) / (m + noiseFloor)
        return (pow(ratio, power) + floorWeight) * validity
    }

    struct Sample {
        /// Linear, un-premultiplied colour.
        var color: SIMD3<Float>
        var sharpness: Float
        var validity: Float
    }

    /// Weighted mean colour over `samples`, or nil where no frame is valid.
    static func merge(_ samples: [Sample]) -> SIMD3<Float>? {
        let m = samples.map(\.sharpness).max() ?? 0
        var sum = SIMD3<Float>.zero
        var total: Float = 0
        for s in samples where s.validity > 0 {
            let w = weight(sharpness: s.sharpness, maxSharpness: m, validity: s.validity)
            sum += w * s.color
            total += w
        }
        return total > 0 ? sum / total : nil
    }

    /// sRGB-encoded luma of a linear colour (the signal the Laplacian is taken of).
    static func encodedLuma(_ linear: SIMD3<Float>) -> Float {
        let y = min(max(0.2126 * linear.x + 0.7152 * linear.y + 0.0722 * linear.z, 0), 1)
        return HDRMergeMath.srgbEncode(y)
    }

    /// 4-neighbour Laplacian magnitude of encoded luma; 0 unless `windowValid` (every pixel of the 5x5 window opaque).
    static func laplacianSharpness(center: Float, left: Float, right: Float, up: Float, down: Float, windowValid: Bool) -> Float {
        windowValid ? abs(left + right + up + down - 4 * center) : 0
    }

    /// Reference frame: the middle one in the order given (smallest total warp to the others for a focus sweep).
    static func referenceIndex(count: Int) -> Int { count / 2 }

    /// Gaussian sigma in pixels for a frame of `width x height`.
    static func blurSigma(width: Int, height: Int) -> Float { max(1, sharpnessBlurFraction * Float(min(width, height))) }
}

import Foundation
import simd

/// Pure reference maths for focus stacking (`FocusStackFilter`'s kernels mirror it; `FocusStackMathTests` compares them). Frames are assumed
/// ALIGNED to one pixel grid. A pixel's merged colour is the weighted mean of every valid frame's colour, each weighted by how sharp that frame is
/// there relative to the sharpest frame there (`weight`). The constants are by-eye conventions tuned on the synthetic fixture in
/// `FocusStackMergerTests` (see IMPROVEMENTS.md), not derived.
enum FocusStackMath {
    /// Frames beyond this are refused (a stack larger than this is rare and the accumulate passes are sequential).
    static let maxFrames = 12
    /// Exponent of the sharpness ratio: 1 is a plain sharpness-proportional blend, large is a hard pick.
    static let power: Float = 4
    /// Added to every weight so the sum stays positive wherever any frame is valid.
    static let floorWeight: Float = 0.004
    /// Added to the largest sharpness in the ratio: about the Laplacian magnitude of sensor noise in an 8-bit frame, so a flat region does not turn noise into a pick.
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
        let m = samples.filter { $0.validity > 0 }.map(\.sharpness).max() ?? 0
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

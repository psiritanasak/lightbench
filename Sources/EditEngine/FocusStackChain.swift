import simd

/// Pure bookkeeping for the focus stack's chained registration: each frame is registered onto its neighbour (nearer the reference) and the
/// neighbour's own frame-to-reference homography is composed in front, so errors accumulate along the chain. A composed homography that
/// `FeatureMatcher.isPlausible` refuses means the frames drifted too far apart (each step may be plausible on its own). No UI / Core Image import.
enum FocusStackChain {
    /// One registration: `frame` was registered onto `neighbour` by `homography` (proxy space).
    struct Step: Equatable {
        let frame: Int
        let neighbour: Int
        let homography: simd_float3x3
    }

    enum Failure: Error, Equatable {
        /// The composed homography of this frame (index into the frame list) is implausible.
        case implausible(frameIndex: Int)
    }

    /// The composed frame-to-reference homography of one step, or a failure naming the frame.
    static func compose(previous toReference: [simd_float3x3], step: Step, width: Int, height: Int) -> Result<simd_float3x3, Failure> {
        let composed = toReference[step.neighbour] * step.homography
        guard FeatureMatcher.isPlausible(composed, width: width, height: height) else { return .failure(.implausible(frameIndex: step.frame)) }
        return .success(composed)
    }

    /// All steps in order from identity (the reference's own entry stays identity); stops at the first implausible one.
    static func composeAll(frameCount: Int, steps: [Step], width: Int, height: Int) -> Result<[simd_float3x3], Failure> {
        var toReference = [simd_float3x3](repeating: matrix_identity_float3x3, count: frameCount)
        for step in steps {
            switch compose(previous: toReference, step: step, width: width, height: height) {
            case .success(let composed): toReference[step.frame] = composed
            case .failure(let failure): return .failure(failure)
            }
        }
        return .success(toReference)
    }
}

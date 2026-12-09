import CoreImage
import CoreImage.CIFilterBuiltins

/// Merges already-ALIGNED frames of a focus sweep into one image on the GPU: per frame a local-sharpness image (`FocusSharpness.cikernel`, blurred),
/// the per-pixel maximum over the frames, then one weighted accumulate pass per frame (`FocusAccumulate.cikernel`) and `HDRFinalize`. Maths in
/// `FocusStackMath`. Each frame must be in the reference pixel grid with alpha 0 wherever the warp left no data (the same contract as `HDRMergeFilter`).
enum FocusStackFilter {
    /// Power-of-two scale of the packed accumulator; the bound is derived in `FocusAccumulate.cikernel`.
    static let packingScale: Float = 64

    /// Blurred local sharpness of `frame` TIMES the frame's validity (alpha), all channels equal, alpha 1, on `extent`. The multiplication matters: the
    /// Gaussian spreads a frame's sharpness past its warped border (and `clampedToExtent` repeats its edge), which would otherwise raise the
    /// per-pixel maximum over every frame near each border and pull a band there toward a plain average.
    static func sharpness(of frame: CIImage, extent: CGRect, sigma: Float) -> CIImage? {
        guard let kernel = sharpnessKernel else { return nil }
        let clamped = frame.clampedToExtent()
        guard let raw = kernel.apply(extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -2, dy: -2) }, arguments: [clamped]) else { return nil }
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = raw.clampedToExtent()
        blur.radius = sigma
        guard let blurred = blur.outputImage?.cropped(to: extent) else { return nil }
        // Validity as an opaque grey image: r = g = b = frame alpha.
        let validity = CIFilter.colorMatrix()
        validity.inputImage = frame
        validity.rVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        validity.gVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        validity.bVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        validity.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        validity.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let multiply = CIFilter.multiplyCompositing()
        multiply.inputImage = blurred
        multiply.backgroundImage = validity.outputImage?.cropped(to: extent)
        return multiply.outputImage?.cropped(to: extent)
    }

    /// Lazy merged image cropped to `extent` (linear, alpha 1 where any frame contributed), or nil when a kernel is unavailable or the frame count is outside 1...`maxFrames`.
    /// `materializeBetweenPasses` forces a separate render buffer after every accumulate pass (what Core Image may choose to do on its own); tests use it
    /// to prove the result does not depend on that choice.
    static func merge(_ frames: [CIImage], extent: CGRect, sigma: Float, materializeBetweenPasses: Bool = false) -> CIImage? {
        guard !frames.isEmpty, frames.count <= FocusStackMath.maxFrames else { return nil }
        var sharp: [CIImage] = []
        for frame in frames {
            guard let s = sharpness(of: frame, extent: extent, sigma: sigma) else { return nil }
            sharp.append(s)
        }
        return combine(frames, sharpness: sharp, extent: extent, materializeBetweenPasses: materializeBetweenPasses)
    }

    /// The weighting and accumulate passes alone, for per-frame sharpness images that ALREADY carry the validity factor (what `sharpness(of:)` returns).
    static func combine(_ frames: [CIImage], sharpness sharp: [CIImage], extent: CGRect, materializeBetweenPasses: Bool = false) -> CIImage? {
        guard !frames.isEmpty, frames.count <= FocusStackMath.maxFrames, frames.count == sharp.count, let accumulate = accumulateKernel else { return nil }
        var maxSharp = sharp[0]
        for s in sharp.dropFirst() {
            let m = CIFilter.maximumCompositing()
            m.inputImage = s
            m.backgroundImage = maxSharp
            guard let out = m.outputImage?.cropped(to: extent) else { return nil }
            maxSharp = out
        }
        var acc = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent)
        for (frame, s) in zip(frames, sharp) {
            guard var next = accumulate.apply(extent: extent, arguments: [acc, frame, s, maxSharp, FocusStackMath.power, FocusStackMath.floorWeight,
                                                                         FocusStackMath.noiseFloor, packingScale])
            else { return nil }
            if materializeBetweenPasses { next = next.insertingIntermediate(cache: false) }
            acc = next
        }
        return HDRMergeFilter.finalize(sum: acc, extent: extent)
    }

    private static func source(named name: String) -> String? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "cikernel") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private static let sharpnessKernel: CIKernel? = source(named: "FocusSharpness").flatMap { CIKernel(source: $0) }
    private static let accumulateKernel: CIColorKernel? = source(named: "FocusAccumulate").flatMap { CIColorKernel(source: $0) }
}

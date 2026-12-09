import CoreImage
import CoreImage.CIFilterBuiltins

/// Merges already-ALIGNED frames of a focus sweep into one image on the GPU: per frame a local-sharpness image (`FocusSharpness.cikernel`, blurred),
/// the per-pixel maximum over the frames, then one weighted accumulate pass per frame (`FocusAccumulate.cikernel`) and `HDRFinalize`. Maths in
/// `FocusStackMath`. Each frame must be in the reference pixel grid with alpha 0 wherever the warp left no data (the same contract as `HDRMergeFilter`).
enum FocusStackFilter {
    /// Blurred local sharpness of `frame` (all channels equal, alpha 1), on `extent`.
    static func sharpness(of frame: CIImage, extent: CGRect, sigma: Float) -> CIImage? {
        guard let kernel = sharpnessKernel else { return nil }
        let clamped = frame.clampedToExtent()
        guard let raw = kernel.apply(extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -2, dy: -2) }, arguments: [clamped]) else { return nil }
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = raw.clampedToExtent()
        blur.radius = sigma
        return blur.outputImage?.cropped(to: extent)
    }

    /// Lazy merged image cropped to `extent` (linear, alpha 1 where any frame contributed), or nil when a kernel is unavailable or the frame count is outside 1...`maxFrames`.
    static func merge(_ frames: [CIImage], extent: CGRect, sigma: Float) -> CIImage? {
        guard !frames.isEmpty, frames.count <= FocusStackMath.maxFrames, let accumulate = accumulateKernel else { return nil }
        var sharp: [CIImage] = []
        for frame in frames {
            guard let s = sharpness(of: frame, extent: extent, sigma: sigma) else { return nil }
            sharp.append(s)
        }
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
            guard let next = accumulate.apply(extent: extent, arguments: [acc, frame, s, maxSharp,
                                                                         FocusStackMath.power, FocusStackMath.floorWeight, FocusStackMath.noiseFloor])
            else { return nil }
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

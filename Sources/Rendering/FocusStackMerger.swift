import CoreImage
import Foundation
import simd

/// Focus-stacking engine: orders the frames with `PanoramaPlan.shootingOrder` (by EXIF capture time; when ANY frame has no capture time ALL frames are
/// ordered by file name instead, and the selection order only breaks exact name ties),
/// decodes each source (as turned/flipped in the Library, like the other merges), registers each frame onto its NEIGHBOUR toward the MIDDLE frame with
/// `FeatureMatcher` and chains the homographies (neighbouring focus steps look most alike: registering straight onto a frame two focus steps away
/// failed on the synthetic fixture), and warps each full-resolution frame onto the middle frame's grid (a focus sweep changes the scale a little, "focus
/// breathing", and nudges the camera, both within a homography's reach). The frames are blended by local sharpness (`FocusStackFilter`). Writes a NEW
/// half-float linear TIFF next to the first SELECTED photo through the same temp-file + `commitExclusively` path as the other merges. No UI import; call off-main.
///
/// RAW sources are decoded with the app's default decode (not `PhotoMerger.linearDecodeState`: the frames share one exposure, so nothing here needs
/// proportional pixel values).
///
/// LIMITS: frames must share one pixel size after turning; alignment is a single homography per frame, so subject movement between frames or strong
/// parallax can ghost; there is no exposure matching between frames (flicker or auto-exposure drift shows as soft patches where the weighting hands over);
/// the sharpness measure is one-scale (a 4-neighbour Laplacian, then a Gaussian), so very low-contrast or very noisy regions fall back to an even
/// average of the frames rather than a pick; warped frames are bilinear-resampled, which lowers their Laplacian slightly and biases the weights toward the
/// (unwarped) middle frame where two frames are equally sharp; a neighbour pair that cannot be registered (very blurry, little coarse structure) fails the
/// whole merge; the chained homographies accumulate drift (up to 6 chained steps for 12 frames, and the proxy-space matrix is scaled about 3.75x to full
/// resolution at 24 MP, so a small proxy error grows), and each composed matrix is only checked for plausibility, not refined. Memory and time at the maximum frame count: see `FocusStackMath.maxFrames`.
enum FocusStackMerger {
    static let filenameSuffix = "-FocusStack"
    static let proxyLongEdge: CGFloat = 1600

    static func mergeFocusStack(
        sourceURLs givenURLs: [URL], align: Bool = true, orientations: [PhotoOrientation]? = nil, into folder: URL,
        availabilityProbe: any OriginalAvailabilityProbe = FileSystemOriginalAvailabilityProbe()
    ) async throws -> MergeOutcome {
        guard givenURLs.count >= 2, givenURLs.count <= FocusStackMath.maxFrames else { throw PhotoMergeError.focusStackFrameCount(givenURLs.count) }
        // `orientations` come in the CALLER's order and follow their files through the capture-time sort.
        if let orientations, orientations.count != givenURLs.count { throw PhotoMergeError.orientationCountMismatch }
        // Smart Previews: every source must be reachable; a merge never uses a preview.
        for url in givenURLs { try await OriginalAvailabilityGuard.require(path: url.path, probe: availabilityProbe) }
        for url in givenURLs where SourceIntegrity.verdict(forFileAt: url) == .truncated {
            throw PhotoMergeError.incompleteSource(url.lastPathComponent)
        }
        let order = PanoramaPlan.shootingOrder(dates: givenURLs.map { PanoramaMerger.captureDate(of: $0) }, names: givenURLs.map(\.lastPathComponent))
        let sourceURLs = order.map { givenURLs[$0] }
        let frameOrientations = orientations.map { given in order.map { given[$0] } }

        var frames: [CIImage] = []
        for (i, url) in sourceURLs.enumerated() {
            guard let decoded = await RawDecoder.decode(contentsOf: url, editState: EditState()) else {
                throw PhotoMergeError.unreadableSource(url.lastPathComponent)
            }
            let origin = decoded.transformed(by: CGAffineTransform(translationX: -decoded.extent.minX, y: -decoded.extent.minY))
            frames.append(frameOrientations.map { $0[i].apply(to: origin) } ?? origin)
        }
        let referenceIndex = FocusStackMath.referenceIndex(count: frames.count)
        let extent = frames[referenceIndex].extent
        for (i, f) in frames.enumerated() where f.extent.size != extent.size {
            throw PhotoMergeError.sizeMismatch(sourceURLs[i].lastPathComponent)
        }

        var alignment: [MergeOutcome.FrameAlignment] = []
        var aligned = frames
        if align {
            // Proxy-space homography of every frame onto the reference, chained outward from it: frame i registers onto its neighbour (i + 1 below
            // the reference, i - 1 above it), then onto the reference through that neighbour's own homography.
            var toReference = [simd_float3x3](repeating: matrix_identity_float3x3, count: frames.count)
            var proxies: [Int: (gray: FeatureMatcher.GrayImage, width: Int)] = [:]
            func proxy(_ i: Int) async throws -> (gray: FeatureMatcher.GrayImage, width: Int) {
                if let cached = proxies[i] { return cached }
                guard let bitmap = await MergeProxy.render(frames[i], longEdge: proxyLongEdge),
                      let gray = MergeAlignment.lumaProxy(rgbaFloat: bitmap.rgba, width: bitmap.width, height: bitmap.height, exposureFactor: 1)
                else { throw PhotoMergeError.alignmentFailed(sourceURLs[i].lastPathComponent) }
                proxies[i] = (gray, bitmap.width)
                return (gray, bitmap.width)
            }
            let below = stride(from: referenceIndex - 1, through: 0, by: -1).map { (frame: $0, neighbour: $0 + 1) }
            let above = stride(from: referenceIndex + 1, to: frames.count, by: 1).map { (frame: $0, neighbour: $0 - 1) }
            for step in below + above {
                let target = try await proxy(step.frame), reference = try await proxy(step.neighbour)
                guard let registration = FeatureMatcher.register(target: target.gray, reference: reference.gray) else {
                    throw PhotoMergeError.alignmentFailed(sourceURLs[step.frame].lastPathComponent)
                }
                switch FocusStackChain.compose(
                    previous: toReference,
                    step: .init(frame: step.frame, neighbour: step.neighbour, homography: registration.homography),
                    width: target.gray.width, height: target.gray.height
                ) {
                case .success(let composed): toReference[step.frame] = composed
                case .failure(let failure):
                    switch failure {
                    case .implausible(let index): throw PhotoMergeError.alignmentDrifted(sourceURLs[index].lastPathComponent)
                    }
                }
                alignment.append(.init(name: sourceURLs[step.frame].lastPathComponent, inlierCount: registration.inlierCount, matchCount: registration.matchCount))
            }
            let factor = Float(extent.width) / Float(try await proxy(referenceIndex).width)
            for i in 0..<frames.count where i != referenceIndex {
                guard let warped = MergeAlignment.warped(frames[i], by: FeatureMatcher.scaled(toReference[i], by: factor), extent: extent) else {
                    throw PhotoMergeError.alignmentFailed(sourceURLs[i].lastPathComponent)
                }
                aligned[i] = warped
            }
        }

        let sigma = FocusStackMath.blurSigma(width: Int(extent.width), height: Int(extent.height))
        guard let merged = FocusStackFilter.merge(aligned, extent: extent, sigma: sigma) else { throw PhotoMergeError.mergeFailed }

        let tempURL = folder.appendingPathComponent(".\(UUID().uuidString)").appendingPathExtension("tiff")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let write: @Sendable () throws -> Void = {
            try PhotoExporter.context.writeTIFFRepresentation(of: merged, to: tempURL, format: .RGBAh, colorSpace: PhotoMerger.linearSpace, options: [:])
        }
        if sourceURLs.contains(where: { RawDecoder.isRaw($0) }) {
            try await RawDecoder.RenderGate.shared.run(write)
        } else {
            try write()
        }
        // Named after the first SELECTED photo, because `MergeModel` writes into ITS folder.
        let baseName = (givenURLs[0].lastPathComponent as NSString).deletingPathExtension + filenameSuffix
        let outputURL = try PhotoEnhancer.commitExclusively(tempURL) {
            PhotoExporter.uniqueFileURL(baseName: baseName, fileExtension: "tiff", in: folder)
        }
        var outcome = MergeOutcome(url: outputURL, frameCount: frames.count, referenceName: sourceURLs[referenceIndex].lastPathComponent, alignment: alignment)
        outcome.mode = .focusStack
        outcome.size = extent.size
        return outcome
    }
}

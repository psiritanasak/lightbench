import CoreImage
import Foundation
import simd

/// Focus-stacking engine: decodes each source (as turned/flipped in the Library, like the other merges), registers every frame onto the MIDDLE frame
/// of the selection with `FeatureMatcher` (a focus sweep changes the scale a little — "focus breathing" — and nudges the camera, both within a
/// homography's reach), warps each full-resolution frame onto the reference grid and blends them by local sharpness (`FocusStackFilter`). Writes a NEW
/// half-float linear TIFF next to the first SELECTED photo through the same temp-file + `commitExclusively` path as the other merges. No UI import; call off-main.
///
/// The frames are used in the order given (the reference is the middle one; sources are not re-ordered by capture time, since the result does not depend on
/// order apart from which frame is the reference). RAW sources are decoded with the app's default decode (not `PhotoMerger.linearDecodeState`: the frames
/// share one exposure, so nothing here needs proportional pixel values).
///
/// LIMITS: frames must share one pixel size after turning; alignment is a single homography per frame, so subject movement between frames or strong
/// parallax can ghost; there is no exposure matching between frames (flicker or auto-exposure drift shows as soft patches where the weighting hands over);
/// the sharpness measure is one-scale (a 4-neighbour Laplacian, then a Gaussian), so very low-contrast or very noisy regions fall back to an even
/// average of the frames rather than a pick.
enum FocusStackMerger {
    static let filenameSuffix = "-Stack"
    static let proxyLongEdge: CGFloat = 1600

    static func mergeFocusStack(
        sourceURLs: [URL], align: Bool = true, orientations: [PhotoOrientation]? = nil, into folder: URL,
        availabilityProbe: any OriginalAvailabilityProbe = FileSystemOriginalAvailabilityProbe()
    ) async throws -> MergeOutcome {
        guard sourceURLs.count >= 2, sourceURLs.count <= FocusStackMath.maxFrames else { throw PhotoMergeError.focusStackFrameCount(sourceURLs.count) }
        if let orientations, orientations.count != sourceURLs.count { throw PhotoMergeError.orientationCountMismatch }
        // Smart Previews: every source must be reachable; a merge never uses a preview.
        for url in sourceURLs { try await OriginalAvailabilityGuard.require(path: url.path, probe: availabilityProbe) }
        for url in sourceURLs where SourceIntegrity.verdict(forFileAt: url) == .truncated {
            throw PhotoMergeError.incompleteSource(url.lastPathComponent)
        }

        var frames: [CIImage] = []
        for (i, url) in sourceURLs.enumerated() {
            guard let decoded = await RawDecoder.decode(contentsOf: url, editState: EditState()) else {
                throw PhotoMergeError.unreadableSource(url.lastPathComponent)
            }
            let origin = decoded.transformed(by: CGAffineTransform(translationX: -decoded.extent.minX, y: -decoded.extent.minY))
            frames.append(orientations.map { $0[i].apply(to: origin) } ?? origin)
        }
        let referenceIndex = FocusStackMath.referenceIndex(count: frames.count)
        let extent = frames[referenceIndex].extent
        for (i, f) in frames.enumerated() where f.extent.size != extent.size {
            throw PhotoMergeError.sizeMismatch(sourceURLs[i].lastPathComponent)
        }

        var alignment: [MergeOutcome.FrameAlignment] = []
        var aligned: [CIImage] = []
        let referenceProxy = await MergeProxy.render(frames[referenceIndex], longEdge: proxyLongEdge)
        let referenceGray = referenceProxy.flatMap { MergeAlignment.lumaProxy(rgbaFloat: $0.rgba, width: $0.width, height: $0.height, exposureFactor: 1) }
        for (i, image) in frames.enumerated() {
            if i == referenceIndex || !align {
                aligned.append(image)
                continue
            }
            guard let referenceProxy, let referenceGray,
                  let targetProxy = await MergeProxy.render(image, longEdge: proxyLongEdge),
                  let targetGray = MergeAlignment.lumaProxy(rgbaFloat: targetProxy.rgba, width: targetProxy.width, height: targetProxy.height, exposureFactor: 1),
                  let registration = FeatureMatcher.register(target: targetGray, reference: referenceGray)
            else { throw PhotoMergeError.alignmentFailed(sourceURLs[i].lastPathComponent) }
            let full = FeatureMatcher.scaled(registration.homography, by: Float(extent.width) / Float(referenceProxy.width))
            guard let warped = MergeAlignment.warped(image, by: full, extent: extent) else {
                throw PhotoMergeError.alignmentFailed(sourceURLs[i].lastPathComponent)
            }
            aligned.append(warped)
            alignment.append(.init(name: sourceURLs[i].lastPathComponent, inlierCount: registration.inlierCount, matchCount: registration.matchCount))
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
        let baseName = (sourceURLs[0].lastPathComponent as NSString).deletingPathExtension + filenameSuffix
        let outputURL = try PhotoEnhancer.commitExclusively(tempURL) {
            PhotoExporter.uniqueFileURL(baseName: baseName, fileExtension: "tiff", in: folder)
        }
        var outcome = MergeOutcome(url: outputURL, frameCount: frames.count, referenceName: sourceURLs[referenceIndex].lastPathComponent, alignment: alignment)
        outcome.mode = .focusStack
        outcome.size = extent.size
        return outcome
    }
}

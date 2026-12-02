import CoreImage
import CoreImage.CIFilterBuiltins
import XCTest
@testable import PhotoApp

/// Pixel-scale audit for editing on a Smart Preview (2560 px) what will later render on the original. The pipeline derives its
/// radii from the image EXTENT (fractions of `min(extent)`), so a proportionally smaller image should render the same look; these
/// tests compare "pipeline on the half-size image" with "pipeline on the full image, then halved", the way D18 did for the stages
/// it measured. The numbers pinned here were measured by this suite's own harness (see `docs/SMART_PREVIEWS_NOTES.md`); each
/// bound is the measured value with headroom, not a claim of equality.
final class SmartPreviewPixelScaleTests: XCTestCase {
    private let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB) as Any])
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    // MARK: Fixture

    /// A band-limited, photo-like picture: soft blobs of structure about 16 px across at `size` 800, a gradient, a few bright
    /// highlights and a purple/green fringed edge. Deterministic (no randomness).
    private func fixture(size: Int) -> CIImage {
        let scale = Double(size) / 800
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for y in 0..<size {
            let value = 0.25 + 0.4 * Double(y) / Double(size)
            context.setFillColor(CGColor(red: value, green: value * 0.9, blue: value * 0.8, alpha: 1))
            context.fill(CGRect(x: 0, y: y, width: size, height: 1))
        }
        for row in 0..<10 {
            for column in 0..<10 {
                let shade = ((row * 7 + column * 3) % 5) < 2 ? 0.15 : 0.7
                context.setFillColor(CGColor(red: shade, green: shade * 0.95, blue: shade * 0.85, alpha: 0.55))
                context.fillEllipse(in: CGRect(
                    x: (Double(column) * 80 + 10) * scale, y: (Double(row) * 80 + 10) * scale, width: 60 * scale, height: 60 * scale))
            }
        }
        context.setFillColor(CGColor(red: 0.98, green: 0.97, blue: 0.9, alpha: 1))
        context.fillEllipse(in: CGRect(x: 300 * scale, y: 300 * scale, width: 40 * scale, height: 40 * scale))
        context.setFillColor(CGColor(red: 0.5, green: 0.1, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 500 * scale, y: 100 * scale, width: 6 * scale, height: 300 * scale))
        context.setFillColor(CGColor(red: 0.1, green: 0.6, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 506 * scale, y: 100 * scale, width: 6 * scale, height: 300 * scale))
        return CIImage(cgImage: context.makeImage()!)
    }

    /// Downscaled exactly the way `ProxyBuilder` does (clamp to extent, Lanczos, origin at zero).
    private func halved(_ image: CIImage) -> CIImage {
        let clamped = image.clampedToExtent()
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = clamped
        filter.scale = 0.5
        filter.aspectRatio = 1
        let out = filter.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: image.extent.width / 2, height: image.extent.height / 2))
        return out
    }

    private func pixels(_ image: CIImage) -> [Float] {
        let extent = image.extent
        let width = Int(extent.width), height = Int(extent.height)
        var buffer = [Float](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &buffer, rowBytes: width * 16, bounds: extent, format: .RGBAf, colorSpace: linear)
        return buffer
    }

    private struct Delta { var maxAbs: Float; var meanAbs: Float }

    private func delta(_ a: [Float], _ b: [Float]) -> Delta {
        precondition(a.count == b.count)
        var maxAbs: Float = 0, sum: Float = 0, count = 0
        for index in 0..<a.count where index % 4 != 3 {
            let d = abs(a[index] - b[index])
            maxAbs = max(maxAbs, d); sum += d; count += 1
        }
        return Delta(maxAbs: maxAbs, meanAbs: sum / Float(count))
    }

    /// Pipeline on the half-size image vs. the full-size result halved. The 4 px border is ignored (the halved full render and the
    /// proxy resample their frame edges differently; that is not what this audit is about).
    private func scaleGap(_ state: EditState) -> Delta {
        let full = fixture(size: 800)
        let direct = EditPipeline.apply(state, to: halved(full))
        let viaFull = halved(EditPipeline.apply(state, to: full))
        let inset = CGRect(x: 4, y: 4, width: 392, height: 392)
        return delta(pixels(direct.cropped(to: inset)), pixels(viaFull.cropped(to: inset)))
    }

    /// The same measurement with no edit at all: what the downscale alone costs (the floor every stage below sits on).
    private func baselineGap() -> Delta { scaleGap(EditState()) }

    private func gap(_ configure: (inout EditState) -> Void) -> Delta {
        var state = EditState()
        configure(&state)
        return scaleGap(state)
    }

    // MARK: Pinned measurements
    //
    // Measured by this suite's own harness (800 px fixture vs its 400 px proxy, band-limited content, effect alone):
    //                          max abs   mean abs
    //   exposure+contrast        0.03485   0.00027   (control: no pixel-scale parameter at all; a point curve does not commute with averaging)
    //   vignette                 0.00168   0.00013
    //   glow                     0.01723   0.00012
    //   defringe                 0.31317   0.00027   (a 6 px fringe at 800 px is 3 px at 400 px: the max sits on that edge)
    //   texture                  0.08984   0.00066
    //   clarity                  0.10703   0.00063
    //   sharpness                0.10392   0.00227
    //   dehaze                   0.30273   0.00341
    //   noise reduction          0.12808   0.00392
    // Each bound below is the measured value with roughly 2x headroom. Mean differences of 0.002 to 0.004 are about one level of 255;
    // the maxima sit on hard edges. This is one synthetic fixture at one scale (0.5); a real preview is 0.2 to 0.45 of the original.

    func testControlStageWithNoPixelParameterSitsAtTheFloor() {
        let g = gap { $0.exposureEV = 0.5; $0.contrast = 0.3 }
        XCTAssertLessThan(g.meanAbs, 0.0006)
    }

    func testVignetteAndGlowFollowTheExtentExactly() {
        let vignette = gap { $0.vignetteStrength = -0.8; $0.vignetteRadius = 0.5; $0.vignetteSoftness = 0.4 }
        XCTAssertLessThan(vignette.maxAbs, 0.004)
        XCTAssertLessThan(vignette.meanAbs, 0.0003)
        let glow = gap { $0.styleTexture = "glow"; $0.styleTextureAmount = 1 }
        XCTAssertLessThan(glow.maxAbs, 0.04)
        XCTAssertLessThan(glow.meanAbs, 0.0003)
    }

    func testTextureClarityAndDefringeStayWithinAboutOneLevelOnAverage() {
        XCTAssertLessThan(gap { $0.texture = 0.8 }.meanAbs, 0.0015)
        XCTAssertLessThan(gap { $0.clarity = 0.8 }.meanAbs, 0.0015)
        XCTAssertLessThan(gap { $0.defringePurple = 1; $0.defringeGreen = 1 }.meanAbs, 0.0006)
    }

    /// Divergent by documented mechanism (D18): absolute-pixel radii that quantise per scale (sharpness), a whole-frame statistic (dehaze)
    /// and no extent term at all (noise reduction). These are the effects the Editor's "fine detail may differ" note is about.
    func testSharpnessDehazeAndNoiseReductionDivergeAndAreBoundedHere() {
        let sharpness = gap { $0.sharpness = 0.8 }
        let dehaze = gap { $0.dehaze = 0.6 }
        let noise = gap { $0.noiseReduction = 0.6 }
        XCTAssertLessThan(sharpness.meanAbs, 0.005)
        XCTAssertLessThan(dehaze.meanAbs, 0.008)
        XCTAssertLessThan(noise.meanAbs, 0.009)
        let control = gap { $0.exposureEV = 0.5; $0.contrast = 0.3 }
        XCTAssertGreaterThan(noise.meanAbs, control.meanAbs * 3, "the divergence is real: this note is not decoration")
    }

    // MARK: Stored geometry is in extent fractions

    /// A retouch spot's radius and source offset, a brush dab's radius and a spot's position are all fractions of the image, so the
    /// same edit covers the same part of a preview and of the original (a brush floors its radius at a few pixels: only a tiny
    /// brush on a small image differs).
    func testBrushRadiusScalesWithTheExtentAboveItsPixelFloor() {
        let full = BrushMaskGeometry.radiusInPixels(brushSize: 0.05, extent: CGRect(x: 0, y: 0, width: 6000, height: 4000))
        let preview = BrushMaskGeometry.radiusInPixels(brushSize: 0.05, extent: CGRect(x: 0, y: 0, width: 2560, height: 1707))
        XCTAssertEqual(full / preview, 4000 / 1707, accuracy: 0.001)
        let tinyPreview = BrushMaskGeometry.radiusInPixels(brushSize: 0.005, extent: CGRect(x: 0, y: 0, width: 2560, height: 1707))
        XCTAssertEqual(tinyPreview, max(0.005 * 1707, BrushMaskGeometry.minimumRadiusPixels), accuracy: 0.01,
                       "the smallest brush hits its pixel floor on a small image: the one stored size that is not a pure fraction")
    }

    func testRetouchSpotCoversTheSameRegionOnAHalfSizeImage() {
        var state = EditState()
        var spot = RetouchSpot()
        spot.x = 0.3; spot.y = 0.4; spot.radius = 0.03; spot.sourceDX = 0.1; spot.sourceDY = 0.05; spot.mode = .clone
        state.retouchSpots = [spot]
        let full = fixture(size: 800)
        let direct = EditPipeline.apply(state, to: halved(full))
        let viaFull = halved(EditPipeline.apply(state, to: full))
        let changedDirect = pixelsChangedByRetouch(base: halved(full), edited: direct)
        let changedViaFull = pixelsChangedByRetouch(base: halved(full), edited: viaFull)
        XCTAssertGreaterThan(changedDirect, 0)
        // Same region: the changed-pixel counts agree within a quarter (edge pixels differ with the resample).
        XCTAssertEqual(Double(changedDirect), Double(changedViaFull), accuracy: Double(max(changedDirect, changedViaFull)) * 0.25)
    }

    private func pixelsChangedByRetouch(base: CIImage, edited: CIImage) -> Int {
        let a = pixels(base), b = pixels(edited)
        var count = 0
        var index = 0
        while index < a.count {
            if abs(a[index] - b[index]) + abs(a[index + 1] - b[index + 1]) + abs(a[index + 2] - b[index + 2]) > 0.02 { count += 1 }
            index += 4
        }
        return count
    }
}

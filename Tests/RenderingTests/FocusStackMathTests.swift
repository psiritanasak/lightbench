import CoreImage
import simd
import XCTest
@testable import PhotoApp

final class FocusStackMathTests: XCTestCase {
    private let linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private lazy var context = CIContext(options: [.workingColorSpace: linearSpace, .workingFormat: CIFormat.RGBAh])
    private let extent = CGRect(x: 0, y: 0, width: 16, height: 16)

    // MARK: Pure maths

    func testWeightIsZeroWithoutCoverageAndGrowsWithSharpness() {
        XCTAssertEqual(FocusStackMath.weight(sharpness: 0.3, maxSharpness: 0.3, validity: 0), 0)
        let blurry = FocusStackMath.weight(sharpness: 0.05, maxSharpness: 0.3, validity: 1)
        let sharp = FocusStackMath.weight(sharpness: 0.3, maxSharpness: 0.3, validity: 1)
        XCTAssertGreaterThan(sharp, blurry * 50, "power 4: a frame 6x less sharp gets a small fraction of the weight")
        XCTAssertEqual(FocusStackMath.weight(sharpness: 0.3, maxSharpness: 0.3, validity: 0.5), sharp * 0.5, accuracy: 1e-6, "weight scales with coverage")
    }

    func testFlatRegionAveragesTheFramesInsteadOfPicking() {
        // Equal noise-level sharpness: a plain average. A 2x difference at noise level only leans toward the frame; it is not a pick (measured 0.245 for 0.2 / 0.4).
        let equal = FocusStackMath.merge([
            .init(color: SIMD3(0.2, 0.2, 0.2), sharpness: 0.002, validity: 1),
            .init(color: SIMD3(0.4, 0.4, 0.4), sharpness: 0.002, validity: 1)
        ])
        XCTAssertEqual(equal?.x ?? 0, 0.3, accuracy: 1e-5)
        let leaning = FocusStackMath.merge([
            .init(color: SIMD3(0.2, 0.2, 0.2), sharpness: 0.002, validity: 1),
            .init(color: SIMD3(0.4, 0.4, 0.4), sharpness: 0.001, validity: 1)
        ])
        XCTAssertEqual(leaning?.x ?? 0, 0.245, accuracy: 0.01)
    }

    func testSharpFrameWinsAndInvalidFramesAreIgnored() throws {
        let merged = try XCTUnwrap(FocusStackMath.merge([
            .init(color: SIMD3(0.9, 0.9, 0.9), sharpness: 0.4, validity: 1),
            .init(color: SIMD3(0.1, 0.1, 0.1), sharpness: 0.02, validity: 1),
            .init(color: SIMD3(0.5, 0.5, 0.5), sharpness: 0, validity: 0) // no coverage: its sharpness is 0 (validity-weighted)
        ]))
        XCTAssertEqual(merged.x, 0.9, accuracy: 0.01)
        XCTAssertNil(FocusStackMath.merge([.init(color: .zero, sharpness: 1, validity: 0)]))
        XCTAssertNil(FocusStackMath.merge([]))
    }

    func testLaplacianIsZeroOnAFlatPatchAndOutsideTheValidWindow() {
        XCTAssertEqual(FocusStackMath.laplacianSharpness(center: 0.5, left: 0.5, right: 0.5, up: 0.5, down: 0.5, windowValid: true), 0)
        XCTAssertEqual(FocusStackMath.laplacianSharpness(center: 1, left: 0, right: 0, up: 0, down: 0, windowValid: true), 4, accuracy: 1e-6)
        XCTAssertEqual(FocusStackMath.laplacianSharpness(center: 1, left: 0, right: 0, up: 0, down: 0, windowValid: false), 0)
    }

    func testReferenceIsTheMiddleFrameAndBlurSigmaHasAFloor() {
        XCTAssertEqual([2, 3, 4, 5, 9].map { FocusStackMath.referenceIndex(count: $0) }, [1, 1, 2, 2, 4])
        XCTAssertEqual(FocusStackMath.blurSigma(width: 100, height: 100), 1)
        XCTAssertEqual(FocusStackMath.blurSigma(width: 6000, height: 4000), 16, accuracy: 1e-4)
    }

    // MARK: Kernels against the maths

    private func solid(_ v: Float, alpha: Float = 1) -> CIImage {
        CIImage(color: CIColor(red: CGFloat(v), green: CGFloat(v), blue: CGFloat(v), alpha: CGFloat(alpha), colorSpace: linearSpace)!).cropped(to: extent)
    }

    private func pixel(_ image: CIImage, x: Int = 8, y: Int = 8) -> SIMD4<Float> {
        var buffer = [Float](repeating: 0, count: 4)
        context.render(image, toBitmap: &buffer, rowBytes: 16, bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBAf, colorSpace: linearSpace)
        return SIMD4(buffer[0], buffer[1], buffer[2], buffer[3])
    }

    /// A checkerboard of linear 0.1 / 0.7 cells of `cell` pixels.
    private func checker(cell: Int, lo: Float = 0.1, hi: Float = 0.7) -> CIImage {
        var buffer = [Float](repeating: 1, count: 16 * 16 * 4)
        for y in 0..<16 { for x in 0..<16 {
            let v = ((x / cell + y / cell) % 2 == 0) ? lo : hi
            let i = (y * 16 + x) * 4
            buffer[i] = v; buffer[i + 1] = v; buffer[i + 2] = v; buffer[i + 3] = 1
        } }
        let data = buffer.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: 16 * 16, size: CGSize(width: 16, height: 16), format: .RGBAf, colorSpace: linearSpace)
    }

    func testSharpnessKernelIsZeroOnFlatContentAndLargeOnFineDetail() throws {
        let flat = try XCTUnwrap(FocusStackFilter.sharpness(of: solid(0.4), extent: extent, sigma: 1))
        XCTAssertEqual(pixel(flat).x, 0, accuracy: 1e-3)
        let fine = try XCTUnwrap(FocusStackFilter.sharpness(of: checker(cell: 1), extent: extent, sigma: 1))
        let coarse = try XCTUnwrap(FocusStackFilter.sharpness(of: checker(cell: 8), extent: extent, sigma: 1))
        XCTAssertGreaterThan(pixel(fine).x, 0.2)
        XCTAssertLessThan(pixel(coarse, x: 4, y: 4).x, pixel(fine).x / 5)
    }

    /// Opaque checkerboard (linear 0.1 / 0.7, 1 px cells) for x < 8, a PARTIAL-alpha column at x = 8, transparent beyond: a 5x5 validity window zeroes x = 6
    /// (it reaches the ramp column), a 3x3 window would not.
    private func texturedFrameWithAlphaRamp() -> CIImage {
        var buffer = [Float](repeating: 0, count: 16 * 16 * 4)
        for y in 0..<16 { for x in 0..<9 {
            let v: Float = ((x + y) % 2 == 0) ? 0.1 : 0.7
            let a: Float = x < 8 ? 1 : 0.5
            let i = (y * 16 + x) * 4
            buffer[i] = v * a; buffer[i + 1] = v * a; buffer[i + 2] = v * a; buffer[i + 3] = a // premultiplied
        } }
        let data = buffer.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: 16 * 16, size: CGSize(width: 16, height: 16), format: .RGBAf, colorSpace: linearSpace)
    }

    func testSharpnessIsSuppressedWithinTheFiveByFiveWindowOfAPartialAlphaEdge() throws {
        let s = try XCTUnwrap(FocusStackFilter.sharpness(of: texturedFrameWithAlphaRamp(), extent: extent, sigma: 0.3))
        let interior = pixel(s, x: 3).x
        XCTAssertGreaterThan(interior, 0.2, "textured opaque interior responds")
        // x = 6: a 3x3 window (x 5...7) is opaque and would respond like the interior; the 5x5 window (x 4...8) reaches the ramp column.
        XCTAssertLessThan(pixel(s, x: 6).x, interior * 0.4, "5x5 rule: x = 6 is suppressed (a 3x3 rule would leave it at the interior value)")
        XCTAssertEqual(pixel(s, x: 12).x, 0, accuracy: 1e-4, "transparent region has no sharpness")
    }

    /// The Gaussian spreads texture energy past the border, but the validity factor zeroes it where the frame has no data, so it cannot raise the maximum there.
    func testSharpnessIsZeroWhereTheFrameHasNoDataEvenAfterTheBlur() throws {
        let s = try XCTUnwrap(FocusStackFilter.sharpness(of: texturedFrameWithAlphaRamp(), extent: extent, sigma: 3))
        for x in [10, 12, 14] { XCTAssertEqual(pixel(s, x: x).x, 0, accuracy: 1e-4, "x = \(x)") }
        XCTAssertGreaterThan(pixel(s, x: 2).x, 0.05)
    }

    func testMergedKernelKeepsTheSharpFrameOfASharpVersusFlatPair() throws {
        let a = checker(cell: 1), b = solid(0.4)
        let merged = try XCTUnwrap(FocusStackFilter.merge([a, b], extent: extent, sigma: 1))
        let aPixel = pixel(a).x, bPixel = pixel(b).x, got = pixel(merged).x
        XCTAssertEqual(got, aPixel, accuracy: abs(aPixel - bPixel) * 0.05, "the sharp frame's value is kept (got \(got), sharp \(aPixel), flat \(bPixel))")
    }

    func testTransparentFrameContributesNothing() throws {
        let merged = try XCTUnwrap(FocusStackFilter.merge([solid(0.3), solid(0.9, alpha: 0)], extent: extent, sigma: 1))
        XCTAssertEqual(pixel(merged).x, 0.3, accuracy: 2e-3)
        XCTAssertEqual(pixel(merged).w, 1, accuracy: 1e-3)
    }

    private func solidRGB(_ v: Float, alpha: Float) -> CIImage {
        CIImage(color: CIColor(red: CGFloat(v), green: CGFloat(v), blue: CGFloat(v), alpha: CGFloat(alpha), colorSpace: linearSpace)!).cropped(to: extent)
    }

    /// Solid frames with known (validity-weighted) sharpness, colour and alpha: the GPU accumulate + finalize passes against `FocusStackMath.merge`.
    func testKernelMatchesTheMirrorOnSolidFramesWithKnownSharpnessAndAlpha() throws {
        let cases: [[(colour: Float, sharp: Float, alpha: Float)]] = [
            [(0.8, 0.30, 1), (0.2, 0.05, 1)],
            [(0.8, 0.30, 1), (0.2, 0.28, 1), (0.5, 0.10, 1)],
            [(0.6, 0.0, 0), (0.3, 0.12, 1)], // an uncovered frame contributes nothing
            [(0.7, 0.20, 0.5), (0.1, 0.20, 1)], // a partially covered frame is weighted by its coverage
            [(0.4, 0.001, 1), (0.6, 0.002, 1)], // noise-level sharpness everywhere
            [(0.001, 0.0005, 1), (0.002, 0.0005, 1)] // a very dark flat region
        ]
        for (n, frames) in cases.enumerated() {
            let images = frames.map { solidRGB($0.colour, alpha: $0.alpha) }
            // The accumulate kernel reads only the .r channel of the sharpness images.
            let sharp = frames.map { solid($0.sharp) }
            let combined = try XCTUnwrap(FocusStackFilter.combine(images, sharpness: sharp, extent: extent))
            let expected = try XCTUnwrap(FocusStackMath.merge(frames.map { .init(color: SIMD3(repeating: $0.colour), sharpness: $0.sharp, validity: $0.alpha) }))
            let got = pixel(combined)
            XCTAssertEqual(got.x, expected.x, accuracy: max(expected.x * 0.02, 1e-4), "case \(n): got \(got.x), mirror \(expected.x)")
            XCTAssertEqual(got.w, 1, accuracy: 1e-3, "case \(n)")
        }
    }

    /// A dark flat region (weights near the floor, colours near 2e-4 (8-bit sRGB code 2-3)) must not depend on whether Core Image keeps a half-float buffer between passes.
    func testDarkFlatRegionIsTheSameWithAndWithoutIntermediateBuffers() throws {
        let images = [solid(0.0002), solid(0.00024), solid(0.00018)]
        let sharp = [solid(0.0005), solid(0.0004), solid(0.0003)]
        let plain = try XCTUnwrap(FocusStackFilter.combine(images, sharpness: sharp, extent: extent))
        let materialised = try XCTUnwrap(FocusStackFilter.combine(images, sharpness: sharp, extent: extent, materializeBetweenPasses: true))
        let expected = try XCTUnwrap(FocusStackMath.merge(zip(images.indices, [(0.0002, 0.0005), (0.00024, 0.0004), (0.00018, 0.0003)]).map {
            .init(color: SIMD3(repeating: Float($0.1.0)), sharpness: Float($0.1.1), validity: 1)
        }))
        XCTAssertEqual(pixel(plain).x, pixel(materialised).x, accuracy: expected.x * 0.01)
        XCTAssertEqual(pixel(materialised).x, expected.x, accuracy: expected.x * 0.02, "within 2% of the maths (got \(pixel(materialised).x), maths \(expected.x))")
    }

    func testFrameCountLimits() {
        XCTAssertNil(FocusStackFilter.merge([], extent: extent, sigma: 1))
        XCTAssertNil(FocusStackFilter.merge(Array(repeating: solid(0.5), count: FocusStackMath.maxFrames + 1), extent: extent, sigma: 1))
    }
}

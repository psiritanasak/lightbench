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
            .init(color: SIMD3(0.5, 0.5, 0.5), sharpness: 5, validity: 0) // huge sharpness but no coverage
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

    func testSharpnessIgnoresTheEdgeOfAWarpedFrame() throws {
        // Left half opaque bright, right half transparent: the step is NOT detail.
        let opaque = CIImage(color: CIColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1, colorSpace: linearSpace)!).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 16))
        let frame = opaque.composited(over: CIImage(color: .clear).cropped(to: extent))
        let s = try XCTUnwrap(FocusStackFilter.sharpness(of: frame, extent: extent, sigma: 1))
        XCTAssertLessThan(pixel(s, x: 6, y: 8).x, 0.02, "within 2 px of the frame border the signal is suppressed (the blur may spread a little)")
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

    func testFrameCountLimits() {
        XCTAssertNil(FocusStackFilter.merge([], extent: extent, sigma: 1))
        XCTAssertNil(FocusStackFilter.merge(Array(repeating: solid(0.5), count: FocusStackMath.maxFrames + 1), extent: extent, sigma: 1))
    }
}

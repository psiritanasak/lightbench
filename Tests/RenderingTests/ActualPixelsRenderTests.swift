import CoreImage
import Metal
import XCTest
@testable import PhotoApp

/// What decides whether the 1:1 view LOOKS right: at exactly one image pixel per device pixel the picture must be drawn with scale 1 on
/// whole device pixels, so Core Image does not resample it.
@MainActor
final class ActualPixelsRenderTests: XCTestCase {
    private func renderer() throws -> ImageRenderer { ImageRenderer(device: try XCTUnwrap(MTLCreateSystemDefaultDevice(), "no Metal device")) }

    private func checkerboard(_ side: Int) -> CIImage {
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side { for x in 0..<side where (x + y) % 2 == 0 {
            let i = (y * side + x) * 4
            bytes[i] = 0; bytes[i + 1] = 0; bytes[i + 2] = 0
        } }
        return CIImage(bitmapData: Data(bytes), bytesPerRow: side * 4, size: CGSize(width: side, height: side), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    func testAScaleWithinToleranceOfOneIsDrawnExactlyOne() throws {
        let image = checkerboard(64)
        // fit width 32.0016 at zoom 2 gives a scale of 1.00005: inside the tolerance, so a 64 px image stays 64 px wide
        // (an unsnapped 1.00005 would be 64.0032 wide, which Core Image's integral extent reports as 65).
        let out = try renderer().fitted(image, into: CGRect(x: 10.3, y: 20.7, width: 32.0016, height: 32.0016), zoomScale: 2)
        XCTAssertEqual(out.extent.width, 64)
        XCTAssertEqual(out.extent.height, 64)
    }

    func testTheSnapDoesNotTouchAnyOtherZoom() throws {
        let image = checkerboard(64)
        let out = try renderer().fitted(image, into: CGRect(x: 10.3, y: 20.7, width: 32, height: 32), zoomScale: 2.01) // scale 1.005
        XCTAssertGreaterThan(out.extent.width, 64.3, "scaled by 1.005 (64.32), reported rounded outward")
    }

    /// The picture is placed 0.3 device pixels off the pixel grid (the fit rect's origin is fractional, as a centred picture in an odd-sized
    /// pane is). At 1:1 the draw must round that away, or every pixel is blended with its neighbour.
    func testTheRenderedPixelsEqualTheSourcePixelsAtOneToOneEvenFromAFractionalOrigin() throws {
        let image = checkerboard(64)
        let fit = CGRect(x: 16.0008 + 0.3, y: 16.0008 + 0.3, width: 32.0016, height: 32.0016)
        let out = try renderer().fitted(image, into: fit, zoomScale: 2)
        let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        var rendered = [UInt8](repeating: 0, count: 64 * 64 * 4)
        context.render(out, toBitmap: &rendered, rowBytes: 64 * 4, bounds: CGRect(x: 0, y: 0, width: 64, height: 64), format: .RGBA8, colorSpace: nil)
        var source = [UInt8](repeating: 0, count: 64 * 64 * 4)
        context.render(image, toBitmap: &source, rowBytes: 64 * 4, bounds: CGRect(x: 0, y: 0, width: 64, height: 64), format: .RGBA8, colorSpace: nil)
        XCTAssertEqual(rendered, source, "no resampling and no half-pixel blend at 1:1")
    }
}

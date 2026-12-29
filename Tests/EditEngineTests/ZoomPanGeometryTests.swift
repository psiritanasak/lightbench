import XCTest
@testable import PhotoApp

/// Verifies `ZoomPanGeometry`'s pure math — extracted from `ImageRenderer`/
/// `PanOverlay`/`ContentView`'s scroll handler specifically so the trickiest
/// arithmetic in the zoom/pan feature (cursor-centered zoom, pan clamping)
/// gets direct unit test coverage, matching the rigor already applied to
/// `CompareLayoutTests`/`CropAspectMathTests`/`ThinSliderGeometryTests`.
final class ZoomPanGeometryTests: XCTestCase {
    private let accuracy: Double = 0.0001

    // MARK: - steppedZoom

    func testSteppedZoomPositiveDeltaIncreasesZoom() {
        let result = ZoomPanGeometry.steppedZoom(current: 1, scrollDelta: 10)
        XCTAssertGreaterThan(result, 1)
    }

    func testSteppedZoomNegativeDeltaDecreasesZoom() {
        let result = ZoomPanGeometry.steppedZoom(current: 2, scrollDelta: -10)
        XCTAssertLessThan(result, 2)
    }

    func testSteppedZoomZeroDeltaIsANoOp() {
        let result = ZoomPanGeometry.steppedZoom(current: 1.5, scrollDelta: 0)
        XCTAssertEqual(result, 1.5, accuracy: accuracy)
    }

    func testSteppedZoomClampsAtMinZoom() {
        let result = ZoomPanGeometry.steppedZoom(current: 1, scrollDelta: -1000)
        XCTAssertEqual(result, ZoomPanGeometry.minZoom, accuracy: accuracy)
    }

    func testSteppedZoomClampsAtMaxZoom() {
        let result = ZoomPanGeometry.steppedZoom(current: 1, scrollDelta: 1000)
        XCTAssertEqual(result, ZoomPanGeometry.maxZoom, accuracy: accuracy)
    }

    // MARK: - panForZoomAboutCursor

    func testPanForZoomAboutCursorAtCenterStaysCentered() {
        let result = ZoomPanGeometry.panForZoomAboutCursor(
            oldZoom: 1, newZoom: 4, cursorFraction: CGPoint(x: 0.5, y: 0.5), oldPan: .zero
        )
        XCTAssertEqual(result.width, 0, accuracy: accuracy)
        XCTAssertEqual(result.height, 0, accuracy: accuracy)
    }

    func testPanForZoomAboutCursorAtLeftEdgeKeepsLeftEdgeFixed() {
        // Zooming 1 -> 2 with the cursor at the fit rect's left edge
        // (fraction 0): the content's own left edge must still be under
        // that same fraction after the zoom, which requires panning by
        // exactly +0.5 (half a fit-rect-width) per the derivation.
        let result = ZoomPanGeometry.panForZoomAboutCursor(
            oldZoom: 1, newZoom: 2, cursorFraction: CGPoint(x: 0, y: 0.5), oldPan: .zero
        )
        XCTAssertEqual(result.width, 0.5, accuracy: accuracy)
    }

    func testPanForZoomAboutCursorAtRightEdgeKeepsRightEdgeFixed() {
        let result = ZoomPanGeometry.panForZoomAboutCursor(
            oldZoom: 1, newZoom: 2, cursorFraction: CGPoint(x: 1, y: 0.5), oldPan: .zero
        )
        XCTAssertEqual(result.width, -0.5, accuracy: accuracy)
    }

    func testPanForZoomAboutCursorIsSymmetricBetweenXAndY() {
        let x = ZoomPanGeometry.panForZoomAboutCursor(
            oldZoom: 1, newZoom: 3, cursorFraction: CGPoint(x: 0.2, y: 0.5), oldPan: .zero
        ).width
        let y = ZoomPanGeometry.panForZoomAboutCursor(
            oldZoom: 1, newZoom: 3, cursorFraction: CGPoint(x: 0.5, y: 0.2), oldPan: .zero
        ).height
        XCTAssertEqual(x, y, accuracy: accuracy)
    }

    func testPanForZoomAboutCursorWithNoZoomChangeLeavesPanUnchanged() {
        let oldPan = CGSize(width: 0.3, height: -0.2)
        let result = ZoomPanGeometry.panForZoomAboutCursor(
            oldZoom: 2, newZoom: 2, cursorFraction: CGPoint(x: 0.1, y: 0.9), oldPan: oldPan
        )
        XCTAssertEqual(result.width, oldPan.width, accuracy: accuracy)
        XCTAssertEqual(result.height, oldPan.height, accuracy: accuracy)
    }

    // MARK: - clampedPan

    func testClampedPanForcesZeroAtFit() {
        let result = ZoomPanGeometry.clampedPan(CGSize(width: 5, height: -5), zoom: 1)
        XCTAssertEqual(result, .zero)
    }

    func testClampedPanBoundsAreHalfOfZoomMinusOne() {
        let maxOffset = (3.0 - 1) / 2 // zoom = 3 -> ±1.0
        let overLimit = ZoomPanGeometry.clampedPan(CGSize(width: 5, height: -5), zoom: 3)
        XCTAssertEqual(overLimit.width, maxOffset, accuracy: accuracy)
        XCTAssertEqual(overLimit.height, -maxOffset, accuracy: accuracy)
    }

    func testClampedPanLeavesInRangeValuesUnchanged() {
        let pan = CGSize(width: 0.1, height: -0.1)
        let result = ZoomPanGeometry.clampedPan(pan, zoom: 3)
        XCTAssertEqual(result.width, pan.width, accuracy: accuracy)
        XCTAssertEqual(result.height, pan.height, accuracy: accuracy)
    }

    func testClampedPanAxesAreIndependent() {
        let result = ZoomPanGeometry.clampedPan(CGSize(width: 5, height: 0), zoom: 3)
        XCTAssertEqual(result.width, 1, accuracy: accuracy)
        XCTAssertEqual(result.height, 0, accuracy: accuracy)
    }

    // MARK: - cursorFractionInFitRect

    func testCursorFractionInFitRectAtCenter() {
        let fitRect = CGRect(x: 10, y: 20, width: 200, height: 100)
        let result = ZoomPanGeometry.cursorFractionInFitRect(cursor: CGPoint(x: 110, y: 70), fitRect: fitRect)
        XCTAssertEqual(result.x, 0.5, accuracy: accuracy)
        XCTAssertEqual(result.y, 0.5, accuracy: accuracy)
    }

    func testCursorFractionInFitRectAtCorners() {
        let fitRect = CGRect(x: 0, y: 0, width: 200, height: 100)
        let topLeft = ZoomPanGeometry.cursorFractionInFitRect(cursor: CGPoint(x: 0, y: 0), fitRect: fitRect)
        XCTAssertEqual(topLeft.x, 0, accuracy: accuracy)
        XCTAssertEqual(topLeft.y, 0, accuracy: accuracy)
        let bottomRight = ZoomPanGeometry.cursorFractionInFitRect(cursor: CGPoint(x: 200, y: 100), fitRect: fitRect)
        XCTAssertEqual(bottomRight.x, 1, accuracy: accuracy)
        XCTAssertEqual(bottomRight.y, 1, accuracy: accuracy)
    }

    func testCursorFractionInFitRectOnDegenerateZeroSizeRectReturnsCenterNotNaN() {
        let result = ZoomPanGeometry.cursorFractionInFitRect(cursor: CGPoint(x: 5, y: 5), fitRect: .zero)
        XCTAssertFalse(result.x.isNaN)
        XCTAssertFalse(result.y.isNaN)
        XCTAssertEqual(result.x, 0.5, accuracy: accuracy)
        XCTAssertEqual(result.y, 0.5, accuracy: accuracy)
    }

    // MARK: - Round-trip stability

    func testZoomInThenOutByTheInverseFactorReturnsToIdentity() {
        let cursor = CGPoint(x: 0.3, y: 0.7)
        let zoomedIn = ZoomPanGeometry.panForZoomAboutCursor(
            oldZoom: 1, newZoom: 4, cursorFraction: cursor, oldPan: .zero
        )
        let zoomedOut = ZoomPanGeometry.panForZoomAboutCursor(
            oldZoom: 4, newZoom: 1, cursorFraction: cursor, oldPan: zoomedIn
        )
        let clamped = ZoomPanGeometry.clampedPan(zoomedOut, zoom: 1)
        XCTAssertEqual(clamped, .zero)
    }
}

// MARK: - Displayed rect (where the zoomed picture is)

final class ZoomPanDisplayedRectTests: XCTestCase {
    private let fit = CGRect(x: 40, y: 25, width: 600, height: 400)

    func testAtFitSizeTheDisplayedRectIsTheFitRect() {
        XCTAssertEqual(ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 1, pan: .zero), fit)
    }

    func testZoomingAboutTheCentreScalesTheRectAroundItsCentre() {
        let r = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 2, pan: .zero)
        XCTAssertEqual(r.width, 1200); XCTAssertEqual(r.height, 800)
        XCTAssertEqual(r.midX, fit.midX, accuracy: 1e-9); XCTAssertEqual(r.midY, fit.midY, accuracy: 1e-9)
    }

    /// Pan is y-DOWN and fit-normalised: a positive pan moves the picture right and DOWN on screen.
    func testPositivePanMovesThePictureRightAndDown() {
        let base = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 2, pan: .zero)
        let moved = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 2, pan: CGSize(width: 0.25, height: 0.1))
        XCTAssertEqual(moved.minX - base.minX, 0.25 * fit.width, accuracy: 1e-9)
        XCTAssertEqual(moved.minY - base.minY, 0.1 * fit.height, accuracy: 1e-9, "y down: positive pan = lower on screen")
        XCTAssertEqual(moved.size, base.size)
    }

    /// `clampedPan`'s bound is exactly "the displayed picture still covers the fit rect": at pan = ±(z-1)/2 an edge sits on the fit edge.
    func testAtTheClampBoundsAnEdgeOfThePictureSitsOnTheFitRectEdge() {
        let z: CGFloat = 3, m = (z - 1) / 2
        let right = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: z, pan: CGSize(width: m, height: 0))
        XCTAssertEqual(right.minX, fit.minX, accuracy: 1e-9, "panned fully right: the picture's left edge is at the fit rect's left edge")
        let left = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: z, pan: CGSize(width: -m, height: 0))
        XCTAssertEqual(left.maxX, fit.maxX, accuracy: 1e-9)
        let down = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: z, pan: CGSize(width: 0, height: m))
        XCTAssertEqual(down.minY, fit.minY, accuracy: 1e-9, "panned fully down: the picture's TOP edge is at the fit rect's top edge")
        let up = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: z, pan: CGSize(width: 0, height: -m))
        XCTAssertEqual(up.maxY, fit.maxY, accuracy: 1e-9)
    }

    /// The y-DOWN rect and the renderer's y-UP origin are the same placement: mirroring the rect about the fit rect's centre gives
    /// the renderer's bottom-left origin, which is exactly what `ImageRenderer.fitted` uses (it calls `zoomedOriginYUp`).
    func testTheDisplayedRectAgreesWithTheRenderersYUpOrigin() {
        for (z, p) in [(1.0, CGSize.zero), (2.0, CGSize(width: 0.3, height: -0.2)), (5.0, CGSize(width: -1.5, height: 1.9))] as [(CGFloat, CGSize)] {
            let up = ZoomPanGeometry.zoomedOriginYUp(fitRect: fit, zoom: z, panNorm: p)
            let down = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: z, pan: p)
            XCTAssertEqual(down.minX, up.x, accuracy: 1e-9)
            XCTAssertEqual(2 * fit.midY - down.maxY, up.y, accuracy: 1e-9, "y-up bottom edge = mirror of the y-down bottom edge")
        }
    }

    /// The cursor-anchored zoom keeps the point under the cursor fixed — expressed through the displayed rect: the image point under
    /// the cursor before and after the zoom is the same.
    func testZoomAboutTheCursorKeepsTheImagePointUnderIt() {
        let cursor = CGPoint(x: 500, y: 150)
        let f = ZoomPanGeometry.cursorFractionInFitRect(cursor: cursor, fitRect: fit)
        let z0: CGFloat = 2, pan0 = CGSize(width: 0.2, height: -0.1)
        let z1: CGFloat = 4
        let pan1 = ZoomPanGeometry.clampedPan(ZoomPanGeometry.panForZoomAboutCursor(oldZoom: z0, newZoom: z1, cursorFraction: f, oldPan: pan0), zoom: z1)
        func imagePoint(_ z: CGFloat, _ p: CGSize) -> CGPoint {
            let r = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: z, pan: p)
            return CGPoint(x: (cursor.x - r.minX) / r.width, y: (cursor.y - r.minY) / r.height)
        }
        let a = imagePoint(z0, pan0), b = imagePoint(z1, pan1)
        XCTAssertEqual(a.x, b.x, accuracy: 1e-9); XCTAssertEqual(a.y, b.y, accuracy: 1e-9)
    }

    func testNonFiniteInputFallsBackToTheFitRect() {
        XCTAssertEqual(ZoomPanGeometry.displayedRect(fitRect: fit, zoom: .nan, pan: .zero), fit)
        XCTAssertEqual(ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 2, pan: CGSize(width: CGFloat.infinity, height: 0)), fit)
        XCTAssertEqual(ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 0, pan: .zero), fit)
    }

    func testVisiblePictureRectIsTheIntersectionWithThePane() {
        let pane = CGRect(x: 0, y: 0, width: 700, height: 450)
        let displayed = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 2, pan: .zero)   // spills well past the pane
        XCTAssertEqual(ZoomPanGeometry.visiblePictureRect(displayedRect: displayed, paneBounds: pane), pane,
                       "a zoomed picture covers the whole pane (it fills the letterbox too)")
        XCTAssertEqual(ZoomPanGeometry.visiblePictureRect(displayedRect: fit, paneBounds: pane), fit, "at fit size: the fit rect")
        XCTAssertTrue(ZoomPanGeometry.visiblePictureRect(displayedRect: CGRect(x: 900, y: 0, width: 10, height: 10), paneBounds: pane).isNull)
    }
}

final class ZoomPanToCenterTests: XCTestCase {
    private let fit = CGRect(x: 40, y: 25, width: 600, height: 400)

    func testASpotAtTheCentreNeedsNoPan() {
        XCTAssertEqual(ZoomPanGeometry.panToCenter(spotX: 0.5, spotYUp: 0.5, zoom: 4), .zero)
    }

    /// The point really lands at the centre of the fit rect: checked THROUGH `displayedRect`, not by re-deriving the formula.
    func testThePannedSpotSitsAtTheFitRectCentre() {
        for (x, yUp, z) in [(0.55, 0.45, 4.0), (0.4, 0.6, 3.0), (0.52, 0.5, 8.0)] as [(Double, Double, CGFloat)] {
            let pan = ZoomPanGeometry.panToCenter(spotX: x, spotYUp: yUp, zoom: z)
            let r = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: z, pan: pan)
            XCTAssertEqual(r.minX + CGFloat(x) * r.width, fit.midX, accuracy: 1e-6, "x \(x) z \(z)")
            XCTAssertEqual(r.minY + CGFloat(1 - yUp) * r.height, fit.midY, accuracy: 1e-6, "y-up \(yUp) z \(z) (spot y runs UP)")
        }
    }

    func testCornerSpotsClampSoThePictureStillCoversTheFitRect() {
        let pan = ZoomPanGeometry.panToCenter(spotX: 0.02, spotYUp: 0.98, zoom: 2)
        XCTAssertEqual(pan, ZoomPanGeometry.clampedPan(pan, zoom: 2), "already within the clamp")
        let r = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 2, pan: pan)
        XCTAssertLessThanOrEqual(r.minX, fit.minX + 1e-9); XCTAssertGreaterThanOrEqual(r.maxX, fit.maxX - 1e-9)
        XCTAssertLessThanOrEqual(r.minY, fit.minY + 1e-9); XCTAssertGreaterThanOrEqual(r.maxY, fit.maxY - 1e-9)
    }

    func testBadInputGivesNoPan() {
        XCTAssertEqual(ZoomPanGeometry.panToCenter(spotX: .nan, spotYUp: 0.5, zoom: 2), .zero)
        XCTAssertEqual(ZoomPanGeometry.panToCenter(spotX: 0.2, spotYUp: 0.5, zoom: 0.5), .zero)
        XCTAssertEqual(ZoomPanGeometry.panToCenter(spotX: 0.2, spotYUp: 0.5, zoom: .infinity), .zero)
    }

    // MARK: - Pinch (magnifiedZoom) and its gating

    func testMagnifiedZoomIdentityAtZero() {
        for z: CGFloat in [1, 2.5, 8] {
            XCTAssertEqual(ZoomPanGeometry.magnifiedZoom(current: z, magnification: 0), z, accuracy: 1e-12)
        }
    }

    func testMagnifiedZoomIsMonotoneAndClamped() {
        var last: CGFloat = 0
        for m in stride(from: -0.5 as CGFloat, through: 0.5, by: 0.05) {
            let z = ZoomPanGeometry.magnifiedZoom(current: 2, magnification: m)
            XCTAssertGreaterThanOrEqual(z, last); last = z
            XCTAssertTrue(z >= ZoomPanGeometry.minZoom && z <= ZoomPanGeometry.maxZoom)
        }
        XCTAssertEqual(ZoomPanGeometry.magnifiedZoom(current: 7, magnification: 5), ZoomPanGeometry.maxZoom)
        XCTAssertEqual(ZoomPanGeometry.magnifiedZoom(current: 1.5, magnification: -5), ZoomPanGeometry.minZoom)
        XCTAssertGreaterThan(ZoomPanGeometry.magnifiedZoom(current: 2, magnification: 0.1), 2)
        XCTAssertLessThan(ZoomPanGeometry.magnifiedZoom(current: 2, magnification: -0.1), 2)
    }

    func testMagnifiedZoomNonFiniteInputsAreSafe() {
        XCTAssertEqual(ZoomPanGeometry.magnifiedZoom(current: 3, magnification: .nan), 3)
        XCTAssertEqual(ZoomPanGeometry.magnifiedZoom(current: 3, magnification: .infinity), 3, "a non-finite pinch is ignored (treated as 0), never a jump to the limit")
        XCTAssertEqual(ZoomPanGeometry.magnifiedZoom(current: .nan, magnification: 0.2), ZoomPanGeometry.minZoom)
    }

    /// Source pin: pinch must go through the same `canZoom` guard as scroll-zoom (both via `applyZoom`), and the
    /// view's pinch monitor must honour `zoomEnabled`.
    func testPinchSharesScrollZoomGating() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let cv = try String(contentsOf: root.appendingPathComponent("Sources/UI/ContentView.swift"), encoding: .utf8)
        let mv = try String(contentsOf: root.appendingPathComponent("Sources/Rendering/MetalImageView.swift"), encoding: .utf8)
        XCTAssertTrue(cv.contains("private func applyZoom(paneFraction: CGPoint, newZoomFor: (CGFloat) -> CGFloat) {\n        guard canZoom else { return }"))
        // Both read the raised cap (1:1 must be reachable) and then go through `applyZoom`, which holds the `canZoom` guard.
        XCTAssertTrue(cv.contains("handleScrollZoom(paneFraction: CGPoint, delta: CGFloat) {\n        let cap = max(ZoomPanGeometry.maxZoom(oneToOne: oneToOneZoom), zoomScale)"))
        XCTAssertTrue(cv.contains("handleMagnifyZoom(paneFraction: CGPoint, magnification: CGFloat) {\n        let cap = max(ZoomPanGeometry.maxZoom(oneToOne: oneToOneZoom), zoomScale)"))
        let magnify = try XCTUnwrap(mv.range(of: "matching: .magnify"))
        XCTAssertTrue(mv[magnify.upperBound...].prefix(400).contains("self.zoomEnabled"))
    }
}

// MARK: - Actual pixels (1:1)

final class ActualPixelsGeometryTests: XCTestCase {
    private let wide = CGSize(width: 6000, height: 4000)

    func testOneToOneZoomForATypicalPhotoAtOneAndTwoTimes() throws {
        // 6000 px wide shown 900 pt wide: 6.667x of fit at 1x, 3.333x at 2x (a retina pane has twice the device pixels).
        let fit = CGRect(x: 0, y: 0, width: 900, height: 600)
        XCTAssertEqual(try XCTUnwrap(ZoomPanGeometry.oneToOneZoom(extent: wide, fitRect: fit, backingScale: 1)), 6000.0 / 900, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(ZoomPanGeometry.oneToOneZoom(extent: wide, fitRect: fit, backingScale: 2)), 6000.0 / 1800, accuracy: 1e-9)
    }

    func testOneToOneZoomIsTheZoomAtWhichTheDrawnScaleIsExactlyOne() throws {
        // The renderer's scale is (fitWidthInDevicePixels / extentWidth) * zoom: at the 1:1 zoom it must be 1.
        let fit = CGRect(x: 10, y: 20, width: 733.5, height: 489)
        let zoom = try XCTUnwrap(ZoomPanGeometry.oneToOneZoom(extent: wide, fitRect: fit, backingScale: 2))
        XCTAssertEqual((fit.width * 2 / wide.width) * zoom, 1, accuracy: 1e-12)
    }

    func testDegenerateInputGivesNoZoom() {
        let fit = CGRect(x: 0, y: 0, width: 900, height: 600)
        XCTAssertNil(ZoomPanGeometry.oneToOneZoom(extent: .zero, fitRect: fit, backingScale: 2))
        XCTAssertNil(ZoomPanGeometry.oneToOneZoom(extent: wide, fitRect: .zero, backingScale: 2))
        XCTAssertNil(ZoomPanGeometry.oneToOneZoom(extent: wide, fitRect: fit, backingScale: 0))
        XCTAssertNil(ZoomPanGeometry.oneToOneZoom(extent: CGSize(width: CGFloat.nan, height: 1), fitRect: fit, backingScale: 2))
        XCTAssertNil(ZoomPanGeometry.oneToOneZoom(extent: wide, fitRect: CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 1), backingScale: 2))
    }

    func testTheCapAlwaysReachesOneToOneAndNeverExceedsTheHardMax() {
        XCTAssertEqual(ZoomPanGeometry.maxZoom(oneToOne: nil), 8)
        XCTAssertEqual(ZoomPanGeometry.maxZoom(oneToOne: 3.3), 8, "a small 1:1 keeps the old cap")
        XCTAssertEqual(ZoomPanGeometry.maxZoom(oneToOne: 6.4), 12.8, accuracy: 1e-9, "a 100 MP photo: 1:1 and a little past it")
        XCTAssertEqual(ZoomPanGeometry.maxZoom(oneToOne: 9.7), 19.4, accuracy: 1e-9)
        XCTAssertEqual(ZoomPanGeometry.maxZoom(oneToOne: 20), ZoomPanGeometry.hardMaxZoom, "2x of 1:1 is limited to the hard max")
        XCTAssertEqual(ZoomPanGeometry.maxZoom(oneToOne: 33), 33, "but 1:1 itself is always allowed, or a zoom-in would clamp down from it")
        XCTAssertEqual(ZoomPanGeometry.maxZoom(oneToOne: 100), 100)
        for oneToOne in stride(from: 1.5, through: 16.0, by: 0.5) {
            XCTAssertGreaterThanOrEqual(ZoomPanGeometry.maxZoom(oneToOne: oneToOne), oneToOne, "1:1 must be reachable at \(oneToOne)")
        }
        XCTAssertEqual(ZoomPanGeometry.maxZoom(oneToOne: .nan), 8)
        XCTAssertEqual(ZoomPanGeometry.maxZoom(oneToOne: -1), 8)
    }

    func testTheCapRaisesWhatScrollAndPinchCanReach() {
        let cap = ZoomPanGeometry.maxZoom(oneToOne: 9.7)
        XCTAssertEqual(ZoomPanGeometry.steppedZoom(current: 9, scrollDelta: 1000, maxZoom: cap), cap)
        XCTAssertEqual(ZoomPanGeometry.magnifiedZoom(current: 9, magnification: 5, maxZoom: cap), cap)
        XCTAssertEqual(ZoomPanGeometry.steppedZoom(current: 7, scrollDelta: 1000), 8, "without a cap argument it is still 8")
    }

    func testTheHUDAndTheRendererAgreeOnWhatCountsAsOneToOne() {
        // The drawn scale is exactly zoom / oneToOne, so the two tolerances must be the same number.
        for ratio in [0.99999, 0.99995, 1.0, 1.00005, 1.00009, 1.00011, 1.0005, 0.999] as [CGFloat] {
            XCTAssertEqual(ZoomPanGeometry.isActualPixels(zoom: 4 * ratio, oneToOne: 4), ZoomPanGeometry.snappedScale(ratio).snapped, "\(ratio)")
        }
    }

    func testZoomingFromTheKeyboardKeepsTheCentreOfThePictureAtTheCentre() {
        let result = ZoomPanGeometry.centredZoom(from: 1, pan: .zero, to: 6)
        XCTAssertEqual(result.zoom, 6)
        XCTAssertEqual(result.pan.width, 0, accuracy: 1e-12)
        XCTAssertEqual(result.pan.height, 0, accuracy: 1e-12)
        // From a panned state the point at the centre stays there: pan scales with the zoom ratio (p' = r * p) and is clamped.
        let panned = ZoomPanGeometry.centredZoom(from: 2, pan: CGSize(width: 0.2, height: -0.1), to: 4)
        XCTAssertEqual(panned.pan.width, 0.4, accuracy: 1e-12)
        XCTAssertEqual(panned.pan.height, -0.2, accuracy: 1e-12)
        // And never past the picture's edge.
        let edge = ZoomPanGeometry.centredZoom(from: 2, pan: CGSize(width: 0.5, height: 0), to: 3)
        XCTAssertLessThanOrEqual(abs(edge.pan.width), (3 - 1) / 2)
    }

    func testIsActualPixelsHasADisplayTolerance() {
        XCTAssertTrue(ZoomPanGeometry.isActualPixels(zoom: 3.333, oneToOne: 3.333))
        XCTAssertTrue(ZoomPanGeometry.isActualPixels(zoom: 3.3331, oneToOne: 3.333), "3e-5 off: inside the renderer's snap")
        XCTAssertFalse(ZoomPanGeometry.isActualPixels(zoom: 3.3345, oneToOne: 3.333), "4.5e-4 off: Core Image would resample, so it is not 1:1")
        XCTAssertFalse(ZoomPanGeometry.isActualPixels(zoom: 3.4, oneToOne: 3.333))
        XCTAssertFalse(ZoomPanGeometry.isActualPixels(zoom: 3.333, oneToOne: nil))
        XCTAssertFalse(ZoomPanGeometry.isActualPixels(zoom: .nan, oneToOne: 3.333))
    }

    func testTheSnapMakesAnAlmostOneScaleExactlyOneAndLeavesOthersAlone() {
        XCTAssertEqual(ZoomPanGeometry.snappedScale(1).scale, 1)
        XCTAssertTrue(ZoomPanGeometry.snappedScale(1 + 5e-5).snapped)
        XCTAssertEqual(ZoomPanGeometry.snappedScale(1 - 5e-5).scale, 1)
        XCTAssertFalse(ZoomPanGeometry.snappedScale(1.001).snapped)
        XCTAssertEqual(ZoomPanGeometry.snappedScale(1.001).scale, 1.001)
        XCTAssertFalse(ZoomPanGeometry.snappedScale(0.5).snapped)
        XCTAssertFalse(ZoomPanGeometry.snappedScale(.nan).snapped)
    }

    func testTheHUDShowsOneToOneOtherwiseThePercentageOfActualPixels() {
        XCTAssertEqual(ZoomPercentageHUD.label(zoomScale: 3.333, oneToOne: 3.333), "1:1")
        XCTAssertEqual(ZoomPercentageHUD.label(zoomScale: 1.6665, oneToOne: 3.333), "50%", "half of the photo's pixels per device pixel")
        XCTAssertEqual(ZoomPercentageHUD.label(zoomScale: 6.666, oneToOne: 3.333), "200%")
        XCTAssertEqual(ZoomPercentageHUD.label(zoomScale: 2, oneToOne: nil), "200%", "unknown 1:1: the old percent of fit")
    }

    func testTheDisplayedRectStillCoversThePaneAtZoomsPastTheOldCap() {
        // A mask / crop overlay is positioned from `displayedRect`; at 20x about a corner it must still contain the fit rect's centre.
        let fit = CGRect(x: 50, y: 40, width: 800, height: 600)
        let pan = ZoomPanGeometry.clampedPan(CGSize(width: -10, height: 10), zoom: 20)
        let rect = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 20, pan: pan)
        XCTAssertEqual(rect.width, 16000, accuracy: 1e-6)
        XCTAssertEqual(rect.height, 12000, accuracy: 1e-6)
        XCTAssertTrue(rect.contains(CGPoint(x: fit.midX, y: fit.midY)), "the clamped pan keeps the picture covering the pane")
    }

    func testTheZoomKeyMeansCropZoomOnCropAndActualPixelsElsewhere() {
        XCTAssertEqual(ViewCommandRules.resolvingZoomKey(.toggleCropZoom, selectedTab: .crop), .toggleCropZoom)
        for tab in [EditorTab.adjust, .looks, .retouch, .masks] {
            XCTAssertEqual(ViewCommandRules.resolvingZoomKey(.toggleCropZoom, selectedTab: tab), .toggleActualPixels, "\(tab)")
        }
        XCTAssertEqual(ViewCommandRules.resolvingZoomKey(.toggleSideBySide, selectedTab: .adjust), .toggleSideBySide, "other commands pass through")
    }

    func testTheActualPixelsCommandsFollowTheZoomGate() {
        var c = ViewCommandContext()
        c.mode = .editor
        c.hasOpenImage = true
        c.canZoom = true
        for command in [ViewCommand.toggleActualPixels, .zoomToFit] {
            XCTAssertTrue(ViewCommandRules.isEnabled(command, context: c), "\(command)")
            var noGate = c; noGate.canZoom = false
            XCTAssertFalse(ViewCommandRules.isEnabled(command, context: noGate), "a point tool / the crop tool owns the pane: \(command)")
            var noImage = c; noImage.hasOpenImage = false
            XCTAssertFalse(ViewCommandRules.isEnabled(command, context: noImage))
            var modal = c; modal.modalUp = true
            XCTAssertFalse(ViewCommandRules.isEnabled(command, context: modal))
            var library = c; library.mode = .library
            XCTAssertFalse(ViewCommandRules.isEnabled(command, context: library))
            var cull = c; cull.mode = .cull
            XCTAssertFalse(ViewCommandRules.isEnabled(command, context: cull))
        }
    }

    func testTheWiringIsInPlace() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        let content = try source("Sources/UI/ContentView.swift")
        XCTAssertTrue(content.contains("max(ZoomPanGeometry.maxZoom(oneToOne: oneToOneZoom), zoomScale)"), "scroll and pinch use the raised cap, never below the current zoom")
        XCTAssertTrue(content.contains("@Environment(\\.displayScale) private var displayScale"))
        XCTAssertTrue(content.contains("ViewCommandRules.resolvingZoomKey(command, selectedTab: selectedTab)"))
        XCTAssertTrue(content.contains("ZoomPercentageHUD(zoomScale: zoomScale, oneToOne: oneToOneZoom, onToggle: canZoom && !isCroppingActive ? { performViewCommand(.toggleActualPixels) } : nil)"), "clickable only while zooming is allowed and never on the Crop tab (Z does the crop zoom there); the same gate as the menu item")
        XCTAssertTrue(content.contains("ZoomPanGeometry.centredZoom(from: zoomScale, pan: panOffset, to: oneToOne)"), "about the picture's centre, not the pane's")
        let app = try source("Sources/App/PhotoAppApp.swift")
        XCTAssertTrue(app.contains("Button(\"Actual Pixels (1:1)\") { bridge.request = .toggleActualPixels }"))
        XCTAssertTrue(app.contains("Button(\"Zoom to Fit\") { bridge.request = .zoomToFit }"))
        let renderer = try source("Sources/Rendering/ImageRenderer.swift")
        XCTAssertTrue(renderer.contains("ZoomPanGeometry.snappedScale("))
        XCTAssertTrue(renderer.contains("atActualPixels ? origin.x.rounded() : origin.x"))
    }
}

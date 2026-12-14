import XCTest
@testable import PhotoApp

final class CropZoomRulesTests: XCTestCase {
    private let fit = CGRect(x: 50, y: 20, width: 400, height: 300)
    private let pane = CGRect(x: 0, y: 0, width: 500, height: 340)

    private func close(_ a: CGRect, _ b: CGRect, line: UInt = #line) {
        XCTAssertEqual(a.minX, b.minX, accuracy: 1e-9, line: line)
        XCTAssertEqual(a.minY, b.minY, accuracy: 1e-9, line: line)
        XCTAssertEqual(a.width, b.width, accuracy: 1e-9, line: line)
        XCTAssertEqual(a.height, b.height, accuracy: 1e-9, line: line)
    }

    /// insets -> crop rect -> insets recovered from the rect against the displayed rect, at several zooms and pans.
    func testInsetsRoundTripThroughTheCropRectAtZoomAndPan() {
        let insets: CropZoomRules.Insets = (top: 0.1, bottom: 0.2, left: 0.15, right: 0.05)
        let cases: [(CGFloat, CGSize)] = [(1, .zero), (2, CGSize(width: 0.3, height: -0.2)), (4, CGSize(width: -1.0, height: 0.9))]
        for (zoom, pan) in cases {
            let displayed = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: zoom, pan: ZoomPanGeometry.clampedPan(pan, zoom: zoom))
            let rect = CropZoomRules.cropRect(fromInsets: insets, displayedRect: displayed)
            XCTAssertEqual(Double((rect.minX - displayed.minX) / displayed.width), insets.left, accuracy: 1e-9)
            XCTAssertEqual(Double((displayed.maxX - rect.maxX) / displayed.width), insets.right, accuracy: 1e-9)
            XCTAssertEqual(Double((rect.minY - displayed.minY) / displayed.height), insets.top, accuracy: 1e-9)
            XCTAssertEqual(Double((displayed.maxY - rect.maxY) / displayed.height), insets.bottom, accuracy: 1e-9)
        }
        close(CropZoomRules.cropRect(fromInsets: (0, 0, 0, 0), displayedRect: fit), fit)
    }

    /// The same pointer travel moves an edge half as far at zoom 2 as at zoom 1, a quarter at zoom 4.
    func testAHandleDragAtZoom2ProducesHalfTheInsetDelta() {
        let start: CropZoomRules.Insets = (0.1, 0.1, 0.1, 0.1)
        let travel = CGSize(width: 40, height: 30)
        func moved(_ zoom: CGFloat) -> CropZoomRules.Insets {
            let displayed = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: zoom, pan: .zero)
            return CropZoomRules.insets(start: start, translation: travel, displayedRect: displayed, handle: .topLeft)
        }
        let one = moved(1), two = moved(2), four = moved(4)
        XCTAssertEqual(one.left - 0.1, 40.0 / 400.0, accuracy: 1e-9)
        XCTAssertEqual(one.top - 0.1, 30.0 / 300.0, accuracy: 1e-9)
        XCTAssertEqual((two.left - 0.1) * 2, one.left - 0.1, accuracy: 1e-9)
        XCTAssertEqual((two.top - 0.1) * 2, one.top - 0.1, accuracy: 1e-9)
        XCTAssertEqual((four.left - 0.1) * 4, one.left - 0.1, accuracy: 1e-9)
    }

    func testEveryHandleMovesTheRightSides() {
        let s: CropZoomRules.Insets = (0.2, 0.2, 0.2, 0.2)
        func d(_ h: CropZoomRules.Handle) -> CropZoomRules.Insets { CropZoomRules.insets(start: s, dx: 0.05, dy: 0.03, handle: h) }
        XCTAssertEqual(d(.top).top, 0.23, accuracy: 1e-9)
        XCTAssertEqual(d(.top).left, 0.2)
        XCTAssertEqual(d(.bottom).bottom, 0.17, accuracy: 1e-9)
        XCTAssertEqual(d(.left).left, 0.25, accuracy: 1e-9)
        XCTAssertEqual(d(.right).right, 0.15, accuracy: 1e-9)
        let br = d(.bottomRight)
        XCTAssertEqual(br.bottom, 0.17, accuracy: 1e-9)
        XCTAssertEqual(br.right, 0.15, accuracy: 1e-9)
        let tr = d(.topRight)
        XCTAssertEqual(tr.top, 0.23, accuracy: 1e-9)
        XCTAssertEqual(tr.right, 0.15, accuracy: 1e-9)
        XCTAssertEqual(tr.left, 0.2, accuracy: 1e-9)
        XCTAssertEqual(tr.bottom, 0.2, accuracy: 1e-9)
        let bl = d(.bottomLeft)
        XCTAssertEqual(bl.bottom, 0.17, accuracy: 1e-9)
        XCTAssertEqual(bl.left, 0.25, accuracy: 1e-9)
        XCTAssertEqual(bl.top, 0.2, accuracy: 1e-9)
        XCTAssertEqual(bl.right, 0.2, accuracy: 1e-9)
        let interior = d(.interior)
        XCTAssertEqual(interior.left, 0.25, accuracy: 1e-9)
        XCTAssertEqual(interior.right, 0.15, accuracy: 1e-9)
        XCTAssertEqual(interior.top, 0.23, accuracy: 1e-9)
        XCTAssertEqual(interior.bottom, 0.17, accuracy: 1e-9)
    }

    func testDragsClampToMaxInsetAndZero() {
        let s: CropZoomRules.Insets = (0.2, 0.2, 0.2, 0.2)
        let big = CropZoomRules.insets(start: s, dx: 5, dy: 5, handle: .topLeft)
        XCTAssertEqual(big.left, 0.45)
        XCTAssertEqual(big.top, 0.45)
        let neg = CropZoomRules.insets(start: s, dx: -5, dy: -5, handle: .topLeft)
        XCTAssertEqual(neg.left, 0)
        XCTAssertEqual(neg.top, 0)
        // Interior: no side may pile past maxInset.
        let i = CropZoomRules.insets(start: (0.1, 0.4, 0.1, 0.4), dx: 5, dy: 5, handle: .interior)
        XCTAssertLessThanOrEqual(max(i.top, i.bottom, i.left, i.right), 0.45 + 1e-12)
        XCTAssertEqual(i.left + i.right, 0.5, accuracy: 1e-9)
        // Interior, negative direction: right/bottom may not pile past maxInset, sums kept.
        let n = CropZoomRules.insets(start: (0.1, 0.1, 0.4, 0.4), dx: -5, dy: -5, handle: .interior)
        XCTAssertLessThanOrEqual(max(n.top, n.bottom, n.left, n.right), 0.45 + 1e-12)
        XCTAssertEqual(n.left + n.right, 0.8, accuracy: 1e-9)
        XCTAssertEqual(n.top + n.bottom, 0.2, accuracy: 1e-9)
        XCTAssertEqual(n.right, 0.45, accuracy: 1e-9)
        XCTAssertEqual(n.bottom, 0.2, accuracy: 1e-9)
        // And the mirrored case: left/top at the limit going positive.
        let m = CropZoomRules.insets(start: (0.4, 0.4, 0.1, 0.1), dx: 5, dy: 5, handle: .interior)
        XCTAssertLessThanOrEqual(max(m.top, m.bottom, m.left, m.right), 0.45 + 1e-12)
        XCTAssertEqual(m.top, 0.45, accuracy: 1e-9)
        XCTAssertEqual(m.top + m.bottom, 0.8, accuracy: 1e-9)
        let nv = CropZoomRules.insets(start: (0.4, 0.4, 0.1, 0.1), dx: -5, dy: -5, handle: .interior)
        XCTAssertLessThanOrEqual(max(nv.top, nv.bottom, nv.left, nv.right), 0.45 + 1e-12)
        XCTAssertEqual(nv.bottom, 0.45, accuracy: 1e-9)
        XCTAssertEqual(nv.top + nv.bottom, 0.8, accuracy: 1e-9)
        let vert = CropZoomRules.insets(start: (0.4, 0.1, 0.4, 0.4), dx: -5, dy: -5, handle: .interior)
        XCTAssertEqual(vert.bottom, 0.45, accuracy: 1e-9)
        XCTAssertEqual(vert.top, 0.05 + 0.0, accuracy: 1e-9)
        // At zoom, a huge translation still stops at the same limit.
        let displayed = ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 4, pan: .zero)
        let z = CropZoomRules.insets(start: s, translation: CGSize(width: 1e6, height: 1e6), displayedRect: displayed, handle: .topLeft)
        XCTAssertEqual(z.left, 0.45)
        XCTAssertEqual(z.top, 0.45)
    }

    func testNonFiniteOrDegenerateInputChangesNothing() {
        let s: CropZoomRules.Insets = (0.1, 0.2, 0.3, 0.1)
        for t in [CGSize(width: CGFloat.nan, height: 1), CGSize(width: 1, height: CGFloat.infinity)] {
            let r = CropZoomRules.insets(start: s, translation: t, displayedRect: fit, handle: .left)
            XCTAssertEqual(r.left, s.left)
        }
        let r = CropZoomRules.insets(start: s, translation: CGSize(width: 10, height: 10), displayedRect: .zero, handle: .right)
        XCTAssertEqual(r.right, s.right)
    }

    func testOverlayRectFallsBackToFitForBadZoomOrOffscreenPicture() {
        close(CropZoomRules.overlayRect(fitRect: fit, zoom: .nan, pan: .zero, paneBounds: pane), fit)
        close(CropZoomRules.overlayRect(fitRect: fit, zoom: 2, pan: CGSize(width: CGFloat.nan, height: 0), paneBounds: pane), fit)
        close(CropZoomRules.overlayRect(fitRect: fit, zoom: 0, pan: .zero, paneBounds: pane), fit)
        // A pane that the displayed picture never overlaps.
        close(CropZoomRules.overlayRect(fitRect: fit, zoom: 2, pan: .zero, paneBounds: CGRect(x: 5000, y: 5000, width: 10, height: 10)), fit)
        // Normal case equals ZoomPanGeometry.displayedRect.
        let pan = CGSize(width: 0.25, height: 0)
        close(CropZoomRules.overlayRect(fitRect: fit, zoom: 2, pan: pan, paneBounds: pane),
              ZoomPanGeometry.displayedRect(fitRect: fit, zoom: 2, pan: pan))
        close(CropZoomRules.overlayRect(fitRect: fit, zoom: 1, pan: .zero, paneBounds: pane), fit)
    }

    func testZToggleGoesInAndBackToFitRememberingTheZoom() {
        var r = CropZoomRules.toggledZoom(current: 1, remembered: nil)
        XCTAssertEqual(r.zoom, CropZoomRules.defaultZoomIn)
        r = CropZoomRules.toggledZoom(current: 3.5, remembered: nil)
        XCTAssertEqual(r.zoom, 1)
        XCTAssertEqual(r.remembered, 3.5)
        r = CropZoomRules.toggledZoom(current: 1, remembered: 3.5)
        XCTAssertEqual(r.zoom, 3.5)
        XCTAssertEqual(CropZoomRules.toggledZoom(current: 1, remembered: 99).zoom, ZoomPanGeometry.maxZoom)
        XCTAssertEqual(CropZoomRules.toggledZoom(current: 1, remembered: 0.5).zoom, CropZoomRules.defaultZoomIn)
        XCTAssertEqual(CropZoomRules.toggledZoom(current: .nan, remembered: nil).zoom, 1)
    }

    func testZoomAvailabilityWhileCropping() {
        XCTAssertTrue(CropZoomRules.canZoomWhileCropping(isPickingWhiteBalance: false, isPlacingRedEye: false, compareIsSplit: false))
        XCTAssertFalse(CropZoomRules.canZoomWhileCropping(isPickingWhiteBalance: true, isPlacingRedEye: false, compareIsSplit: false))
        XCTAssertFalse(CropZoomRules.canZoomWhileCropping(isPickingWhiteBalance: false, isPlacingRedEye: true, compareIsSplit: false))
        XCTAssertFalse(CropZoomRules.canZoomWhileCropping(isPickingWhiteBalance: false, isPlacingRedEye: false, compareIsSplit: true))
    }

    func testPanLayerPlacement() {
        func layer(_ canZoom: Bool, _ zoom: CGFloat, split: Bool = false, space: Bool = false) -> CropZoomRules.PanLayer {
            CropZoomRules.panLayer(canZoom: canZoom, zoomScale: zoom, compareIsSplit: split, spaceHeld: space)
        }
        XCTAssertEqual(layer(true, 1), .none)
        XCTAssertEqual(layer(true, 2), .belowOverlay)
        XCTAssertEqual(layer(true, 2, space: true), .aboveOverlay)
        XCTAssertEqual(layer(false, 2), .none)
        XCTAssertEqual(layer(true, 2, split: true), .none)
        XCTAssertTrue(CropZoomRules.spaceIsHandTool(cropTabShowing: true, zoomScale: 2))
        XCTAssertFalse(CropZoomRules.spaceIsHandTool(cropTabShowing: true, zoomScale: 1))
        XCTAssertFalse(CropZoomRules.spaceIsHandTool(cropTabShowing: false, zoomScale: 2))
    }

    /// An aspect-locked corner drag only uses the container's RATIO: scaling both sides by the zoom gives the same insets.
    func testCornerResizeRatioIsScaleInvariant() {
        let start: CropZoomRules.Insets = (0.1, 0.1, 0.1, 0.1)
        let a = CropAspectMath.cornerResize(.bottomRight, start: start, dx: -0.1, ratio: 1, containerSize: fit.size, maxInset: 0.45)
        let big = CGSize(width: fit.width * 3, height: fit.height * 3)
        let b = CropAspectMath.cornerResize(.bottomRight, start: start, dx: -0.1, ratio: 1, containerSize: big, maxInset: 0.45)
        XCTAssertEqual(a.bottom, b.bottom, accuracy: 1e-12)
        XCTAssertEqual(a.right, b.right, accuracy: 1e-12)
    }

    func testViewsUseTheRules() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let overlay = try String(contentsOf: root.appendingPathComponent("Sources/UI/CropOverlayView.swift"), encoding: .utf8)
        XCTAssertTrue(overlay.contains("CropZoomRules.insets("))
        XCTAssertTrue(overlay.contains("CropZoomRules.fractions("))
        let content = try String(contentsOf: root.appendingPathComponent("Sources/UI/ContentView.swift"), encoding: .utf8)
        XCTAssertTrue(content.contains("CropZoomRules.overlayRect("))
        XCTAssertTrue(content.contains("case .toggleCropZoom:"))
    }
}

import CoreGraphics

/// The pure decisions behind "zoom while cropping" (Lightroom's Z key), kept out of the views so they are unit-tested.
///
/// Zoom policy while the Crop tab is showing: the picture is shown UNCROPPED (`displayEditState` zeroes the crop insets), so zoom and
/// pan stay in uncropped coordinates and the crop overlay is positioned against `ZoomPanGeometry.displayedRect` (the zoomed, panned
/// picture) instead of the un-zoomed fit rect. Insets are fractions of the FULL picture, so a drag translation is divided by the
/// DISPLAYED size: at zoom 2 the same pointer travel moves an edge half as many fractions. Panning is a drag outside the crop rect
/// (the pan layer sits BELOW the overlay, whose dimmed area does not take hits) or Space + drag anywhere (the pan layer sits ABOVE it).
/// NOT checked on screen: these rules are unit-tested only.
///
/// Known v1 limits: (1) with no crop yet and zoom > 1 the crop rect covers the whole pane, so a plain drag does nothing (it grabs the
/// interior); panning is then Space + drag or the arrow keys (Lightroom pans with a drag inside the box). (2) Entering or leaving
/// Crop while zoomed keeps zoom/pan in normalised units, so the view shows a different region of the picture (the cropped picture
/// outside, the uncropped one inside); it never shows anything outside the picture.
enum CropZoomRules {
    /// Mirrors `EditPipeline.kMaxCropInset` (private there), like `CropOverlayView` always did.
    static let maxInset = 0.45

    /// The zoom a first Z press goes to when there is no remembered zoom to return to.
    static let defaultZoomIn: CGFloat = 2

    typealias Insets = (top: Double, bottom: Double, left: Double, right: Double)

    enum Handle: Equatable {
        case top, bottom, left, right
        case topLeft, topRight, bottomLeft, bottomRight
        case interior
    }

    // MARK: - Whether zoom is available

    /// Zoom on the Crop tab is allowed unless a point picker is armed or Compare is split (their tap/divider maths assume an un-zoomed
    /// fit rect). The pickers cannot normally be armed on the Crop tab; this is the belt-and-braces check.
    static func canZoomWhileCropping(isPickingWhiteBalance: Bool, isPlacingRedEye: Bool, compareIsSplit: Bool) -> Bool {
        !isPickingWhiteBalance && !isPlacingRedEye && !compareIsSplit
    }

    // MARK: - Geometry

    /// The crop rectangle on screen: the four insets are fractions of the full (uncropped) picture, which occupies `displayedRect`.
    static func cropRect(fromInsets insets: Insets, displayedRect: CGRect) -> CGRect {
        CGRect(
            x: displayedRect.minX + displayedRect.width * insets.left,
            y: displayedRect.minY + displayedRect.height * insets.top,
            width: displayedRect.width * (1 - insets.left - insets.right),
            height: displayedRect.height * (1 - insets.top - insets.bottom))
    }

    /// A drag translation (points) as picture fractions, against the displayed (zoomed) size. Zero for a degenerate rect.
    static func fractions(translation: CGSize, displayedRect: CGRect) -> (dx: Double, dy: Double) {
        guard displayedRect.width > 0, displayedRect.height > 0,
              displayedRect.width.isFinite, displayedRect.height.isFinite,
              translation.width.isFinite, translation.height.isFinite else { return (0, 0) }
        return (Double(translation.width / displayedRect.width), Double(translation.height / displayedRect.height))
    }

    /// The freeform insets a handle drag produces: `start` plus the translation as picture fractions, clamped to `0...maxInset` per
    /// side (the interior drag keeps the size and is confined so no side crosses the frame or exceeds `maxInset`).
    static func insets(start: Insets, translation: CGSize, displayedRect: CGRect, handle: Handle, maxInset: Double = maxInset) -> Insets {
        let (dx, dy) = fractions(translation: translation, displayedRect: displayedRect)
        return insets(start: start, dx: dx, dy: dy, handle: handle, maxInset: maxInset)
    }

    /// The same, from fractions already computed (the aspect-locked corner path shares `dx`).
    static func insets(start: Insets, dx: Double, dy: Double, handle: Handle, maxInset: Double = maxInset) -> Insets {
        func clamp(_ x: Double) -> Double { min(max(x, 0), maxInset) }
        var r = start
        switch handle {
        case .top: r.top = clamp(start.top + dy)
        case .bottom: r.bottom = clamp(start.bottom - dy)
        case .left: r.left = clamp(start.left + dx)
        case .right: r.right = clamp(start.right - dx)
        case .topLeft:
            r.top = clamp(start.top + dy); r.left = clamp(start.left + dx)
        case .topRight:
            r.top = clamp(start.top + dy); r.right = clamp(start.right - dx)
        case .bottomLeft:
            r.bottom = clamp(start.bottom - dy); r.left = clamp(start.left + dx)
        case .bottomRight:
            r.bottom = clamp(start.bottom - dy); r.right = clamp(start.right - dx)
        case .interior:
            // Translate the whole rect: confined so no side crosses the frame and none exceeds `maxInset` (bounding by the sums
            // alone would let one side pile past `maxInset` and desync the overlay from `applyCrop`'s own clamp).
            let tx = min(max(dx, max(-start.left, start.right - maxInset)), min(start.right, maxInset - start.left))
            let ty = min(max(dy, max(-start.top, start.bottom - maxInset)), min(start.bottom, maxInset - start.top))
            r.left = start.left + tx; r.right = start.right - tx
            r.top = start.top + ty; r.bottom = start.bottom - ty
        }
        return r
    }

    /// The rect to draw the overlay against: the displayed (zoomed, panned) picture, or the fit rect when the zoom/pan input is
    /// unusable (non-finite, non-positive zoom, or a picture that does not overlap the pane at all).
    static func overlayRect(fitRect: CGRect, zoom: CGFloat, pan: CGSize, paneBounds: CGRect) -> CGRect {
        let displayed = ZoomPanGeometry.displayedRect(fitRect: fitRect, zoom: zoom, pan: pan)
        let visible = ZoomPanGeometry.visiblePictureRect(displayedRect: displayed, paneBounds: paneBounds)
        guard displayed.width.isFinite, displayed.height.isFinite, displayed.minX.isFinite, displayed.minY.isFinite,
              !visible.isNull, !visible.isEmpty else { return fitRect }
        return displayed
    }

    // MARK: - Z key

    /// The zoom and the remembered zoom after a Z press: from fit (1) go to the remembered zoom (or `defaultZoomIn`); from anywhere
    /// zoomed go back to fit and remember where we were. Pan is reset by the caller (`.zero` is correct for both results).
    static func toggledZoom(current: CGFloat, remembered: CGFloat?) -> (zoom: CGFloat, remembered: CGFloat?) {
        guard current.isFinite, current > 0 else { return (1, remembered) }
        if current > 1 { return (1, current) }
        var target = defaultZoomIn
        if let remembered, remembered.isFinite, remembered > 1 { target = remembered }
        return (min(target, ZoomPanGeometry.maxZoom), remembered)
    }

    // MARK: - Panning

    enum PanLayer: Equatable { case none, belowOverlay, aboveOverlay }

    /// Where the drag-to-pan layer goes: nothing at fit; ABOVE the crop overlay while Space is held (grabs drags anywhere); otherwise
    /// BELOW it when zoomed, so only drags the overlay leaves alone (outside the crop rect and its handles) pan.
    static func panLayer(canZoom: Bool, zoomScale: CGFloat, compareIsSplit: Bool, spaceHeld: Bool) -> PanLayer {
        guard canZoom, zoomScale > 1, !compareIsSplit else { return .none }
        return spaceHeld ? .aboveOverlay : .belowOverlay
    }

    /// Space is the hand tool on the Crop tab only while zoomed in (at fit it keeps its normal meaning).
    static func spaceIsHandTool(cropTabShowing: Bool, zoomScale: CGFloat) -> Bool { cropTabShowing && zoomScale > 1 }
}

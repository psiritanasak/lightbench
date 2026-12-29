import SwiftUI

/// Small transient overlays the Editor lays over its image pane and control
/// sidebar. Each is a pure function of its inputs — no state, no access to
/// `ContentView`'s own — which is exactly why they were extracted out of it.

/// Small feedback badge while zoomed past fit — same solid `solidPanel`
/// styling the activity strip uses, so it reads as the
/// same family of transient overlay. Purely informational, matches
/// `zoomScale`'s own "1 = fit" convention (shown as 100%).
struct ZoomPercentageHUD: View {
    let zoomScale: CGFloat
    /// The zoom at which one image pixel covers one device pixel (`ZoomPanGeometry.oneToOneZoom`); nil when not known yet.
    var oneToOne: CGFloat?

    /// "1:1" at actual pixels, otherwise the percentage of ACTUAL pixels shown (so 50% is half as many device pixels as the photo has);
    /// the old "% of fit" only while the 1:1 zoom is unknown.
    static func label(zoomScale: CGFloat, oneToOne: CGFloat?) -> String {
        if ZoomPanGeometry.isActualPixels(zoom: zoomScale, oneToOne: oneToOne) { return "1:1" }
        let magnification = ZoomPanGeometry.pixelMagnification(zoom: zoomScale, oneToOne: oneToOne) ?? zoomScale
        return "\(Int((magnification * 100).rounded()))%"
    }

    var body: some View {
        Text(Self.label(zoomScale: zoomScale, oneToOne: oneToOne))
            .font(.caption)
            .monospacedDigit()
            .padding(.horizontal, Theme.Space.s)
            .padding(.vertical, Theme.Space.xs)
            .solidPanel(cornerRadius: Theme.Radius.m)
            .padding(Theme.Space.m)
            .allowsHitTesting(false)
    }
}


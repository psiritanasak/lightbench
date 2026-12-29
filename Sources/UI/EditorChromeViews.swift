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
    /// Clicking the chip runs the same command as the View menu item and the `Z` key (actual pixels, or back to fit); ContentView passes nil on the Crop tab, where `Z` is the crop zoom. nil = a plain, click-through readout. The chip
    /// exists only while zoomed in, so at fit the way in stays the key and the View menu: no second control for it.
    var onToggle: (() -> Void)?

    /// "1:1" at actual pixels, otherwise the percentage of ACTUAL pixels shown (so 50% is half as many device pixels as the photo has);
    /// the old "% of fit" only while the 1:1 zoom is unknown.
    static func label(zoomScale: CGFloat, oneToOne: CGFloat?) -> String {
        if ZoomPanGeometry.isActualPixels(zoom: zoomScale, oneToOne: oneToOne) { return "1:1" }
        let magnification = ZoomPanGeometry.pixelMagnification(zoom: zoomScale, oneToOne: oneToOne) ?? zoomScale
        return "\(Int((magnification * 100).rounded()))%"
    }

    private var chip: some View {
        Text(Self.label(zoomScale: zoomScale, oneToOne: oneToOne))
            .font(.caption)
            .monospacedDigit()
            .padding(.horizontal, Theme.Space.s)
            .padding(.vertical, Theme.Space.xs)
            .solidPanel(cornerRadius: Theme.Radius.m)
    }

    var body: some View {
        Group {
            if let onToggle {
                Button(action: onToggle) { chip }
                    .buttonStyle(.plain)
                    .help("Zoom to actual pixels (1:1), or back to fit")
                    .accessibilityLabel("Zoom")
                    .accessibilityValue(Self.label(zoomScale: zoomScale, oneToOne: oneToOne))
                    .accessibilityHint("Switches between actual pixels and fit")
            } else {
                chip.allowsHitTesting(false)
            }
        }
        .padding(Theme.Space.m)
    }
}


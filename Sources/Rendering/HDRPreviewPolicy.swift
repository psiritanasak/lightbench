import AppKit
import CoreGraphics
import QuartzCore

/// How the Editor's Metal view presents the picture: `.sdr` is the app's long-standing path (sRGB-tagged layer, final render encoded as
/// sRGB), `.edr` is the opt-in HDR preview (extended-linear Display P3 on an EDR-enabled layer, so values above 1.0 reach the display).
enum HDRPreviewMode: Equatable, Sendable {
    case sdr, edr

    /// The colour space of the final `ciContext.render(... colorSpace:)` AND of the presenting layer's tag. ONE value for both, so the two can
    /// never disagree (that disagreement was the old Editor-vs-Preview colour bug, see `ImageRenderer.outputColorSpace`).
    /// `.sdr` is exactly the constant the renderer has always used.
    var outputColorSpace: CGColorSpace {
        switch self {
        case .sdr: return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        case .edr: return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpaceCreateDeviceRGB()
        }
    }

    var wantsExtendedDynamicRangeContent: Bool { self == .edr }
}

/// Pure decisions for the HDR preview. No display is read here: callers pass the numbers in (`NSScreen`'s
/// `maximumPotentialExtendedDynamicRangeColorComponentValue` / `maximumExtendedDynamicRangeColorComponentValue`).
enum HDRPreviewPolicy {
    /// EDR only when the user turned it on AND the screen can show more than SDR white at all. A non-finite or <= 1 potential means no EDR.
    static func mode(userEnabled: Bool, potentialEDR: CGFloat) -> HDRPreviewMode {
        userEnabled && isAvailable(potentialEDR: potentialEDR) ? .edr : .sdr
    }

    /// Whether a screen with this potential headroom can show an HDR preview (the Preferences control is disabled otherwise).
    static func isAvailable(potentialEDR: CGFloat) -> Bool {
        potentialEDR.isFinite && potentialEDR > 1.0
    }

    /// The largest potential headroom over the given screens (nil screens or none usable: 1).
    static func bestPotentialEDR(of screens: [NSScreen]) -> CGFloat {
        screens.map { $0.maximumPotentialExtendedDynamicRangeColorComponentValue }
            .filter { $0.isFinite && $0 >= 1 }.max() ?? 1
    }

    /// Sets EVERY layer property the mode decides, together, so no caller can set one and forget the other. The pixel format is not touched:
    /// the view already presents `.rgba16Float` in both modes (an EDR layer needs a float format; it has no `_sRGB` variant to imply a space).
    static func configure(_ layer: CAMetalLayer, for mode: HDRPreviewMode) {
        layer.wantsExtendedDynamicRangeContent = mode.wantsExtendedDynamicRangeContent
        layer.colorspace = mode.outputColorSpace
    }

    /// The ONE place the renderer's mode and the layer's tag are set, in this order, so the final render's colour space and the layer's
    /// colour space come from the same mode (`ImageRenderer.outputColorSpace` is derived from `previewMode`). Used by `makeNSView` and
    /// `refreshHDRMode`.
    @MainActor
    static func apply(_ mode: HDRPreviewMode, renderer: ImageRenderer, layer: CAMetalLayer) {
        renderer.previewMode = mode
        configure(layer, for: mode)
    }

    /// Re-derives the mode from the user's switch and the screen's potential headroom (read through `potentialEDR`, so a test can fake it)
    /// and applies it when it differs from the renderer's. Returns true when the mode changed (the caller must redraw).
    @MainActor
    @discardableResult
    static func refresh(userEnabled: Bool, potentialEDR: () -> CGFloat, renderer: ImageRenderer, layer: CAMetalLayer) -> Bool {
        let mode = mode(userEnabled: userEnabled, potentialEDR: potentialEDR())
        guard mode != renderer.previewMode else { return false }
        apply(mode, renderer: renderer, layer: layer)
        return true
    }
}

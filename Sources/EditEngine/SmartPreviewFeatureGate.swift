import Foundation

/// What the Editor's pixels come from. `.smartPreview` means the original is offline and the photo is shown from its cached
/// preview; edits then wait in the offline spool (`PendingEditStore`) instead of the sidecar.
enum EditorSourceKind: Equatable, Sendable {
    case original
    case smartPreview
}

/// Things the Editor (or a tool beside it) can do that need the ORIGINAL file's pixels or decoder, so they are switched off while
/// a photo is shown from its Smart Preview. One table, `SmartPreviewFeatureGate.rules`, decides for every surface; no view keeps
/// its own copy of the rule.
enum SmartPreviewFeature: CaseIterable, Sendable {
    /// The RAW section: Boost, RAW Exposure, Shadow Boost, RAW noise reduction / sharpness / contrast / detail / moire. They are
    /// decoder settings; the preview is an 8-bit HEIC built at identity RAW settings, so they would do nothing visible.
    case rawNativeControls
    /// The White Balance eyedropper on a RAW photo (it writes RAW-decoder white balance; non-RAW photos use the ordinary sampler).
    case rawWhiteBalanceEyedropper
    /// Placing / adding retouch spots (their source search and heal sample real pixels). Spots already in the edit still render.
    case retouchPlacement
    case detectDust
    /// Vision foreground-instance mask, which reads the full-resolution image.
    case subjectMask
    case depthMask
    /// Style's "Protect skin" (Vision person segmentation + skin window, computed once from the full image).
    case protectSkin
    case autoStraighten
    case autoUpright
    case autoCrop
    /// The Editor's Enhance button (a 2x render from the original; the engine already refuses an offline original).
    case enhance
    /// Export and Merge are listed so the table is complete; their engines refuse an offline original on their own (batch 4).
    case export
    case merge

    /// Short name used in the reason text.
    var title: String {
        switch self {
        case .rawNativeControls: return "RAW controls"
        case .rawWhiteBalanceEyedropper: return "The RAW white balance picker"
        case .retouchPlacement: return "Placing retouch spots"
        case .detectDust: return "Detect Dust"
        case .subjectMask: return "Subject masks"
        case .depthMask: return "Depth masks"
        case .protectSkin: return "Protect skin"
        case .autoStraighten: return "Auto Straighten"
        case .autoUpright: return "Upright"
        case .autoCrop: return "Auto Crop"
        case .enhance: return "Enhance"
        case .export: return "Exporting"
        case .merge: return "Merging photos"
        }
    }
}

enum SmartPreviewFeatureGate {
    /// Which photos a feature is switched off for while on a preview.
    enum Applies: Equatable, Sendable {
        /// Every photo.
        case always
        /// RAW photos only (a JPEG's preview is a faithful stand-in for the feature's input).
        case rawOnly
    }

    /// THE table. Every case of `SmartPreviewFeature` is present (a test asserts it exhaustively). Not listed = never gated, which
    /// is deliberate for everything else: sliders that act on the pipeline's own extent fractions (see the pixel-scale audit in
    /// docs/SMART_PREVIEWS_NOTES.md) and the point tools whose stored data are fractions (red-eye, brush masks, crop).
    static let rules: [SmartPreviewFeature: Applies] = [
        .rawNativeControls: .rawOnly,
        .rawWhiteBalanceEyedropper: .rawOnly,
        .retouchPlacement: .always,
        .detectDust: .always,
        .subjectMask: .always,
        .depthMask: .always,
        .protectSkin: .always,
        .autoStraighten: .always,
        .autoUpright: .always,
        .autoCrop: .always,
        .enhance: .always,
        .export: .always,
        .merge: .always
    ]

    /// nil = available. Otherwise the reason to show as the tooltip / caption, always saying the original is needed.
    static func reason(for feature: SmartPreviewFeature, source: EditorSourceKind, isRaw: Bool) -> String? {
        guard source == .smartPreview, let applies = rules[feature] else { return nil }
        if applies == .rawOnly && !isRaw { return nil }
        return "\(feature.title) needs the original. Reconnect the drive to use it."
    }

    static func isAvailable(_ feature: SmartPreviewFeature, source: EditorSourceKind, isRaw: Bool) -> Bool {
        reason(for: feature, source: source, isRaw: isRaw) == nil
    }

    /// Shown while a preview is open ONLY when this app has no copy of the edit file from before the drive went offline (no snapshot, or
    /// one that cannot be read): the edits saved beside the original cannot be read now. With a snapshot the preview opens with them.
    static let baselineNote = "Edits saved with the original are not shown on this preview."

    /// The one-line note shown in the Editor while a preview is open (resolution-dependent effects).
    static let resolutionNote = "Edited on a preview: fine detail (sharpening, noise reduction, grain) may differ on the original."
}

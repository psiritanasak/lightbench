import Foundation

/// The groups of adjustments "Sync Settings" can carry from one photo to others. Pure: field lists come from `AdjustSection.fields`
/// (the Edit tab's sections) plus the Looks tab's and Crop tab's fields, so a field cannot silently belong to no group (the coverage
/// test in `SyncGroupTests` fails when a new `EditState` field is in no group and not on its excluded list).
///
/// `defaultOn` reproduces EXACTLY what Paste Settings carried before this existed (`EditState.applyingPreset(onto:)`): Point Color,
/// Calibration and geometry stay with each photo unless ticked.
enum SyncGroup: String, CaseIterable, Identifiable {
    case light, curve, color, selectiveColor, pointColor, blackAndWhite, colorGrading, effects, calibration, look, style, geometry

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: return "Light"
        case .curve: return "Curve"
        case .color: return "Color (white balance, hue, vibrance, saturation)"
        case .selectiveColor: return "Selective Color"
        case .pointColor: return "Point Color"
        case .blackAndWhite: return "Black & White"
        case .colorGrading: return "Color Grading"
        case .effects: return "Effects (vignette, clarity, sharpening, noise, grain, red-eye size and strength)"
        case .calibration: return "Calibration"
        case .look: return "Look"
        case .style: return "Style"
        case .geometry: return "Crop, straighten, perspective and flip"
        }
    }

    /// What Paste carried before Sync Settings: everything except Point Color, Calibration and geometry.
    static let defaultOn: Set<SyncGroup> = Set(allCases).subtracting([.pointColor, .calibration, .geometry])

    var fields: [EditStateField] {
        switch self {
        case .light: return AdjustSection.light.fields
        case .curve: return AdjustSection.curve.fields
        case .color: return AdjustSection.color.fields
        case .selectiveColor: return AdjustSection.selectiveColor.fields
        case .pointColor: return AdjustSection.pointColor.fields
        case .blackAndWhite: return AdjustSection.blackAndWhite.fields
        case .colorGrading: return AdjustSection.colorGrading.fields
        case .effects: return AdjustSection.effects.fields + [.of(\.redEyeSize), .of(\.redEyeStrength)]
        case .calibration: return AdjustSection.calibration.fields
        case .look: return [.of(\.lookID), .of(\.lookIntensity)]
        case .style:
            return [.of(\.styleID), .of(\.styleTone), .of(\.styleColor), .of(\.styleStrength), .of(\.styleTexture),
                    .of(\.styleTextureAmount), .of(\.styleGrain)]
        case .geometry:
            return [.of(\.straightenAngle), .of(\.verticalPerspective), .of(\.horizontalPerspective), .of(\.transformScale),
                    .of(\.transformAspect), .of(\.rotationQuarterTurns), .of(\.flipHorizontal), .of(\.flipVertical),
                    .of(\.cropInsetTop), .of(\.cropInsetBottom), .of(\.cropInsetLeft), .of(\.cropInsetRight)]
        }
    }

    /// `EditState` fields no group ever carries: placement and per-photo data (red-eye points, retouch spots, masks, the skin raster and
    /// its flags) and every RAW decoder setting incl. the determinism pin (carrying them would trigger RAW re-decodes / is wrong across photos).
    static let neverCarried: Set<String> = [
        "redEyePoints", "retouchSpots", "masks", "styleProtectSkin", "styleProtectAmount", "styleSkinMaskPNG", "styleSkinMaskRevision",
        "boostAmount", "rawExposureEV", "shadowBoostScale", "rawWhiteBalanceNeutralPoints", "rawLuminanceNoiseReductionAdjust",
        "rawColorNoiseReductionScale", "rawSharpnessScale", "rawContrastAdjust", "rawDetailAdjust", "rawMoireReductionAdjust",
        "rawDecoderVersionPin"
    ]
}

extension EditState {
    /// `self` (the copied look) merged onto `target`: ONLY the ticked groups' fields are copied; everything else stays `target`'s own.
    /// With `SyncGroup.defaultOn` this equals `applyingPreset(onto:)` exactly (pinned by a test).
    func syncing(_ groups: Set<SyncGroup>, onto target: EditState) -> EditState {
        var result = target
        for group in SyncGroup.allCases where groups.contains(group) {
            for field in group.fields { field.copy(self, &result) }
        }
        return result
    }
}

import Foundation

/// When each Editor rail action is available. These are the SAME expressions the top toolbar used before the actions moved into the
/// rail, moved here verbatim so each term can be tested on its own. Pure: callers pass the facts.
enum EditorRailActionRules {
    /// Revert to Original. `isEffectivelyIdentity`, not `== .identity`: a RAW photo's `rawDecoderVersionPin` is invisible bookkeeping
    /// set on every open, not a user edit (see `EditState.isEffectivelyIdentity`).
    /// A photo load in flight blocks it too (the open photo is about to change): the rail and the Revert menu item / key share this one rule.
    /// The preview -> original hot swap blocks it too (the model already ignores it then; the control must LOOK off, like Undo/Redo).
    static func canRevert(hasImage: Bool, isEffectivelyIdentity: Bool, loadInFlight: Bool, isSwitchingToOriginal: Bool = false) -> Bool {
        hasImage && !isEffectivelyIdentity && !loadInFlight && !isSwitchingToOriginal
    }

    /// Enhance is blocked while a photo load, another enhance, or a batch rename is in flight (a second click must not start a second
    /// one on top of it).
    static func canEnhance(hasImage: Bool, isLoadInFlight: Bool, isEnhancing: Bool, isRenameWorking: Bool) -> Bool {
        hasImage && !isLoadInFlight && !isEnhancing && !isRenameWorking
    }

    /// Compare is off the Crop tab and while any point-interaction mode is armed (the one-at-a-time invariant the WB / red-eye buttons
    /// keep too). Brush painting and mask editing are deliberately NOT here: masks stay applied and Compare is the way to see them.
    struct ArmedModes: Equatable {
        var whiteBalance = false
        var redEye = false
        var colorRange = false
        var pointColor = false
        var subject = false
        var retouchSpot = false
        var targeted = false

        var any: Bool { whiteBalance || redEye || colorRange || pointColor || subject || retouchSpot || targeted }
    }

    static func canCompare(hasImage: Bool, isCropping: Bool, armed: ArmedModes) -> Bool {
        hasImage && !isCropping && !armed.any
    }

    /// Undo / Redo: the history must have a step AND the preview -> original hot swap must not be running (the model ignores both
    /// actions then, so the controls must not look usable). The rail, the Edit menu and the History rows share this one rule.
    static func canStepHistory(available: Bool, isSwitchingToOriginal: Bool) -> Bool { available && !isSwitchingToOriginal }

    /// History needs an open photo.
    static func canShowHistory(hasImage: Bool) -> Bool { hasImage }
}

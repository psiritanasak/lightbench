import Foundation

/// How visible a Library grid cell's chrome is: the star / flag / options row under the thumbnail and the unselected check circle on it.
/// Both only DIM (opacity) — never removed — so the controls keep their size, hit area and VoiceOver presence (a touchpad has no hover, and
/// the cell's width budget was measured against the full row). A cell the pointer is on, a selected or keyboard-focused one, and any photo
/// that carries a rating, flag or label (information that must stay readable) are drawn at full strength.
enum CellChrome {
    /// The resting opacity of the control row / the unselected check circle (tune here).
    static let dimmedRowOpacity = 0.3
    static let dimmedCheckOpacity = 0.4

    /// The resting opacities under macOS "Increase contrast" (`ContrastObserver.shared.highContrast`): by-eye conventions, NOT measured values.
    /// Full-strength states stay 1 in both modes. The grid cell observes `ContrastObserver` and reads the flag through it, so a real change of the setting
    /// re-evaluates the cell. MEASURED earlier, BEFORE the cell observed the observer (scratch build, a real System Settings toggle, star-row luminance
    /// 72 off / 86 just after turning on / 136 on a fresh launch with it on / 109 just after turning off / 72 after the grid was rebuilt): the
    /// opacities did not follow a live toggle then. AFTER the cell observed the observer, the same measurement (a real toggle, no relaunch, no redraw, main window, one cell row) read 72 off / 136 just after turning on / 72 just after turning off: it follows in both directions. Sheets and other windows have no grid cells and were not looked at.
    static let highContrastRowOpacity = 0.6
    static let highContrastCheckOpacity = 0.7

    static func rowOpacity(isHovered: Bool, isSelected: Bool, isFocused: Bool, hasRatingFlagOrLabel: Bool,
                           highContrast: Bool = false) -> Double {
        (isHovered || isSelected || isFocused || hasRatingFlagOrLabel) ? 1 : (highContrast ? highContrastRowOpacity : dimmedRowOpacity)
    }

    /// The check circle: full when hovered, when this photo is selected, or when ANY photo is selected (so building a multi-selection
    /// stays easy without hunting for faint circles).
    static func checkOpacity(isHovered: Bool, isSelected: Bool, anySelected: Bool, highContrast: Bool = false) -> Double {
        (isHovered || isSelected || anySelected) ? 1 : (highContrast ? highContrastCheckOpacity : dimmedCheckOpacity)
    }

    /// The selection card behind a selected cell: it reaches this far past the cell on every side, so it must stay under half the grid
    /// spacing (12) to leave a gap between neighbouring cards.
    static let selectionPlateOutset = 4.0
    static let selectionPlateCornerRadius = 8.0

    /// Only a FULLY selected cell gets the card; a partly selected stack keeps just its mixed checkbox.
    static func showsSelectionPlate(_ state: StackSelection.State) -> Bool { state == .all }
}

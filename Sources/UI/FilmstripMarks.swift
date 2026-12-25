import SwiftUI

/// What the Editor's filmstrip cell shows about a photo's rating, flag and colour label (IMPROVEMENTS.md D58 item 5), as pure values so the
/// rule is testable. The Library grid already dims a Rejected thumbnail and draws the colour dot; the strip did neither, so a rejected or
/// labelled photo looked like any other while culling from the Editor. Stars are NOT drawn (a 56 pt cell has no room), but the rating is
/// spoken. Nothing here changes any layout: the marks are overlays on the existing cell.
struct FilmstripMarks: Equatable {
    /// Rejected photos are dimmed like the Library grid (which keeps its own 0.45 literal in `LibraryThumbnailCell`; keep them in step).
    var isDimmed: Bool
    /// A Picked photo carries the flag glyph; a Rejected one is shown by the dimming alone (no second symbol on a small cell).
    var showsPickFlag: Bool
    /// The colour-label dot, nil for no label.
    var label: ColorLabel?
    /// Spoken after the file name: "3 stars", "picked" / "rejected", "Red label". Empty for an unmarked photo.
    var accessibilityParts: [String]

    static let dimmedOpacity = 0.45

    static func marks(for photo: Photo) -> FilmstripMarks {
        var parts: [String] = []
        if photo.rating > 0 { parts.append(photo.rating == 1 ? "1 star" : "\(photo.rating) stars") }
        switch photo.flagStatus {
        case .picked: parts.append("picked")
        case .rejected: parts.append("rejected")
        case .none: break
        }
        if photo.colorLabel != .none { parts.append(photo.colorLabel.accessibilityName) }
        return FilmstripMarks(
            isDimmed: photo.flagStatus == .rejected,
            showsPickFlag: photo.flagStatus == .picked,
            label: photo.colorLabel == .none ? nil : photo.colorLabel,
            accessibilityParts: parts)
    }
}

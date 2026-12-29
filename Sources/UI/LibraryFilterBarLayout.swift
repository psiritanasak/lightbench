import CoreGraphics
import Foundation

/// Pure layout rules for the Library filter bar (A5): the width constants of its full row, and which of its two rows (full, or
/// collapsed with one "Filters" menu) fits a given width. Foundation/CoreGraphics only.
///
/// The view's `ViewThatFits` is the runtime switch; `mode(forWidth:showsPeople:)` is its exact PREDICTION, valid because every child
/// of the full row has a constant ideal width. A render test (batch 3) keeps the two equal.
///
/// The pop-up widths are measured (see `ratingWidth`); the other constants are by-eye choices that a render test pins to the real view.
enum LibraryFilterBarLayout {
    /// Left and right padding of the bar.
    static let horizontalPadding: CGFloat = 12
    /// Gap between the children of the row.
    static let spacing: CGFloat = 12
    /// The fixed slot of an icon button (search help / warning, Clear).
    static let iconSlot: CGFloat = 18
    /// The search field's ideal AND minimum width in the full row (equal on purpose: `ViewThatFits` measures ideal sizes).
    static let searchIdealWidth: CGFloat = 220
    static let searchMaxWidth: CGFloat = 420
    /// The search field's minimum width in the collapsed row.
    static let searchCollapsedMinWidth: CGFloat = 140

    /// Pop-up widths. Measured 2026-11-18 (offscreen NSHostingView, `.fixedSize()`, a default menu-style Picker with hidden label,
    /// all options present): a pop-up is as wide as its LONGEST option whichever one is selected. Rating 121.5 pt, Flag 132.5 pt
    /// ("Hide Rejected"), Label 106.0 pt (measured with the colour swatches in the options); each rounded up to the next 10 pt.
    /// Keyword and Person show a variable name (with a count), so they were not measured: they keep their old caps and truncate.
    static let ratingWidth: CGFloat = 130
    static let flagWidth: CGFloat = 140
    static let labelWidth: CGFloat = 110
    static let keywordWidth: CGFloat = 150
    static let personWidth: CGFloat = 140
    /// The availability pop-up ("Any Availability" / "Has Smart Preview" / "Offline"). Measured (offscreen NSHostingView, `.fixedSize()`, a
    /// menu-style Picker with hidden label, all options present): 162.0 pt, rounded up to the next 10 pt. It shows only while the catalog has
    /// Smart Previews or offline photos (or the filter is on).
    static let availabilityWidth: CGFloat = 170
    /// The date pop-up ("Any Date" / "2023 (412)" / "March 2023 (31)" / "No Date (5)"). NOT measured: a convention, like Keyword and Person
    /// (a long month name with a count truncates). It shows only while some photo in the scope has a capture date (or the filter is on).
    static let dateWidth: CGFloat = 140

    enum Mode: Equatable {
        case full
        case collapsed
    }

    /// The full row's ideal width: 2 x padding + search + help slot + the pop-ups + Clear slot + one gap between each pair of children.
    /// Children: search, help slot, a zero-width Spacer (it still takes a gap), Rating, Flag, Label, Keyword, [Person], [Availability], [Date], Clear slot.
    static func fullRowWidth(showsPeople: Bool, showsAvailability: Bool = false, showsDate: Bool = false) -> CGFloat {
        var widths: [CGFloat] = [searchIdealWidth, iconSlot, 0, ratingWidth, flagWidth, labelWidth, keywordWidth]
        if showsPeople { widths.append(personWidth) }
        if showsAvailability { widths.append(availabilityWidth) }
        if showsDate { widths.append(dateWidth) }
        widths.append(iconSlot)
        let gaps = CGFloat(widths.count - 1) * spacing
        return 2 * horizontalPadding + widths.reduce(0, +) + gaps
    }

    /// `.full` exactly when the width holds the full row, else `.collapsed`. Depends on nothing but the width and whether People exist.
    static func mode(forWidth width: CGFloat, showsPeople: Bool, showsAvailability: Bool = false, showsDate: Bool = false) -> Mode {
        width >= fullRowWidth(showsPeople: showsPeople, showsAvailability: showsAvailability, showsDate: showsDate) ? .full : .collapsed
    }

    /// The Filters menu's title: "Filters", or "Filters (n)" while n > 0 filters inside it are active.
    static func filtersTitle(count: Int) -> String {
        count > 0 ? "Filters (\(count))" : "Filters"
    }

    /// The Filters menu's VoiceOver value.
    static func filtersAccessibilityValue(count: Int) -> String {
        count > 0 ? "\(count) active" : "none active"
    }
}

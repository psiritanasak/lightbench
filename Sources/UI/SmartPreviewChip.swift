import SwiftUI

/// The small availability chip on a grid cell or filmstrip cell: "Preview" (an original that is here and has a Smart Preview), "Offline"
/// (the original's drive is gone; with a Smart Preview the photo is still editable) and, when offline edits wait, their state. It is an
/// overlay, so it never changes a cell's size (`CellChrome` rule), and its help text and VoiceOver label carry the full meaning.
struct SmartPreviewChip: View {
    let badge: SmartPreviewBadge?
    let pending: PendingEditStatus?
    /// The filmstrip's cells are small: icon only.
    var compact = false

    var body: some View {
        if badge != nil || pending != nil {
            HStack(spacing: Theme.Space.px2) {
                if let badge { chip(symbol: badge.symbol, title: badge.title, tint: badge == .offline ? Theme.warning : Theme.textPrimary, help: badge.help) }
                if let pending {
                    chip(symbol: pending.needsAttention ? "exclamationmark.triangle.fill" : "clock", title: pending.chipTitle,
                         tint: pending.needsAttention ? Theme.warning : Theme.textPrimary, help: pending.chipHelp)
                }
            }
            .padding(Theme.Space.xs)
        }
    }

    private func chip(symbol: String, title: String, tint: Color, help: String) -> some View {
        HStack(spacing: Theme.Space.px2) {
            Image(systemName: symbol).font(Theme.Font.micro())
            if !compact { Text(title).font(Theme.Font.micro()).lineLimit(1) }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, Theme.Space.xs)
        .padding(.vertical, Theme.Space.px2)
        .background(Capsule().fill(.black.opacity(0.55)))
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

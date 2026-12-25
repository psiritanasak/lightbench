import SwiftUI

/// A collapsible horizontal strip of Library thumbnails along the bottom of
/// the Editor (IMPROVEMENTS.md D1(b), the follow-on to D1(a)'s ⌘←/⌘→
/// commands) — lets the user browse between photos with the mouse without
/// leaving the Editor, Lightroom/Photos-style. A separate `View` type
/// rather than inlined into `ContentView.editorContent`, mainly for
/// organization — NOT a guaranteed invalidation-scope win: `onSelect` is a
/// fresh closure built on every `ContentView` body pass, so this view is
/// non-`Equatable` and SwiftUI can't prove it unchanged when unrelated
/// state (e.g. `document.editState`, on every slider tick) publishes; its
/// `body` likely still re-runs then. The cost of that is small regardless
/// (`LazyHStack` diffing over `catalog.filmstripItems` is cheap, each
/// `FilmstripCell`'s `.task(id:)` only re-fires if `photo.path` changes,
/// and `@State private var image` persists across re-renders), so this
/// wasn't worth chasing further — see the D1(b) review that caught this
/// doc comment overclaiming the guarantee.
struct EditorFilmstripView: View {
    @ObservedObject var catalog: CatalogModel
    let currentURL: URL?
    /// `Photo.editKey` of the open version (the path for a master): what "current" and scroll targets are matched on, since a master and
    /// its virtual copies share one URL.
    var currentEditKey: String?
    let onSelect: (Photo) -> Void

    private let cellSize: CGFloat = 56

    var body: some View {
        // First `ScrollViewReader` use in this codebase: scrolls the strip
        // to keep the current photo in view whether it changed via a
        // filmstrip tap OR via ⌘←/⌘→ (both funnel through
        // `ImageDocumentModel.load(from:)`, which is the sole writer of
        // `currentURL`).
        // The cells, not the flat list: a collapsed stack is one cell with a count, and the open photo's own stack is expanded here
        // (`CatalogModel.filmstripItems`). The scroll id is the stack-aware `cellID`, so a photo that changes role gets a fresh cell view.
        let items = catalog.filmstripItems(openEditKey: currentEditKey)
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Theme.Space.s) {
                    ForEach(items, id: \.cellID) { item in
                        FilmstripCell(
                            catalog: catalog,
                            photo: item.photo,
                            isCurrent: item.photo.editKey == currentEditKey,
                            badge: StackCellPresentation.badge(for: item),
                            badgeLabel: StackCellPresentation.badgeAccessibilityLabel(for: item),
                            cellSize: cellSize,
                            thumbnailRevision: catalog.thumbnailRevisions[item.photo.editKey, default: 0],
                            availability: catalog.smartPreviewSnapshot.badge(for: item.photo),
                            pendingEdit: catalog.smartPreviewSnapshot.pendingStatus(for: item.photo),
                            onTap: { onSelect(item.photo) }
                        )
                        .id(item.cellID)
                    }
                }
                .padding(.horizontal, Theme.Space.s)
                .padding(.vertical, Theme.Space.s)
            }
            .onAppear {
                if let target = StackCellPresentation.scrollTarget(forFocusedKey: currentEditKey, in: items) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
            .onChange(of: currentEditKey) { _, newKey in
                // Resolved against the cells of the NEW open photo (its stack may have just expanded).
                // The body pass that saw the new key already built them; reuse unless the strip changed meanwhile.
                let fresh = newKey == currentEditKey ? items : catalog.filmstripItems(openEditKey: newKey)
                if let target = StackCellPresentation.scrollTarget(forFocusedKey: newKey, in: fresh) {
                    withAnimation {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }
        }
        .frame(height: cellSize + 16)
        .background(Theme.panel)
    }
}

/// A single filmstrip thumbnail. Intentionally much lighter than
/// `LibraryThumbnailCell` (`LibraryGridView.swift`) — no rating/flag/
/// filename/selection-checkbox, those are Library-grid management
/// concerns. Fetches through the exact same
/// `catalog.thumbnail(for:)` path `LibraryThumbnailCell` uses, so it
/// shares that actor's cache — anything the Library grid already decoded
/// is a free hit here, and this cell's on-screen size is well under the
/// cache's own 240px decode size, so it never forces a re-decode either.
/// `FilmstripCell`'s `.task(id:)` key: the photo plus its thumbnail revision (see `FilmstripCell.thumbnailRevision`).
private struct FilmstripThumbnailKey: Equatable {
    let editKey: String
    let revision: Int
}

private struct FilmstripCell: View {
    let catalog: CatalogModel
    let photo: Photo
    let isCurrent: Bool
    var badge: StackCellPresentation.Badge = .none
    var badgeLabel = ""
    let cellSize: CGFloat
    /// `catalog.thumbnailRevisions[photo.editKey]`, read by the PARENT (which observes the catalog) and passed down like the grid does: an
    /// edit or a reset of the OPEN photo invalidates its thumbnail while this cell is on screen showing the same photo, which a task keyed
    /// on the photo alone never notices (the strip kept the old brightness until you went back to the Library).
    let thumbnailRevision: Int
    /// Smart Preview availability / offline-edit state, read by the observed parent (this cell's `catalog` is not observed).
    let availability: SmartPreviewBadge?
    let pendingEdit: PendingEditStatus?
    let onTap: () -> Void

    @State private var image: CGImage?
    /// Rating / flag / label marks, read from the photo the (observed) parent passes in, so a rating change in the Editor shows here at once.
    private var marks: FilmstripMarks { FilmstripMarks.marks(for: photo) }
    /// D5 (IMPROVEMENTS.md): mirrors `LibraryThumbnailCell`'s own field —
    /// see its doc comment for why this is computed unconditionally, not
    /// gated on the decode failing.
    @State private var isMissing = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.Radius.s)
                .fill(Color.gray.opacity(0.2))
            // D5 (IMPROVEMENTS.md): `isMissing` takes priority over a
            // cached `image` — see `LibraryThumbnailCell`'s own doc
            // comment for why (a `ThumbnailCache` hit never fails, so
            // gating on decode failure alone misses an already-cached
            // photo whose file was deleted afterward).
            if isMissing {
                // D6 (IMPROVEMENTS.md): this row's own `.accessibilityLabel`
                // would previously have announced "Missing" on its own, but
                // the cell-wide `.accessibilityElement(children: .ignore)`
                // added below discards it as a child — folded into the
                // cell's own label instead (see below) so nothing regresses.
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(Theme.Font.glyph14())
                    .foregroundStyle(Theme.warning)
                    .frame(width: cellSize, height: cellSize)
            } else if let image {
                // `.frame` BEFORE `.clipShape` — same load-bearing ordering
                // as `LibraryThumbnailCell` (see its own doc comment):
                // without it, `.aspectRatio(.fill)` reports a different
                // size per photo's native aspect ratio, which would throw
                // off the current-photo border below.
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: cellSize, height: cellSize)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: cellSize, height: cellSize)
            }
        }
        .frame(width: cellSize, height: cellSize)
        .clipped()
        .opacity(marks.isDimmed ? FilmstripMarks.dimmedOpacity : 1) // Rejected, as in the Library grid (the outline and marks below stay full)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.s)
                .stroke(Theme.selectedOutline, lineWidth: isCurrent ? 2 : 0)
        )
        .overlay(alignment: .topLeading) {
            if marks.showsPickFlag {
                Image(systemName: "flag.fill")
                    .font(Theme.Font.micro())
                    .foregroundStyle(FlagStatus.picked.tint)
                    .padding(Theme.Space.xs)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let label = marks.label {
                Circle()
                    .fill(label.color)
                    .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 1))
                    .frame(width: Theme.Space.s, height: Theme.Space.s)
                    .padding(Theme.Space.xs)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topTrailing) { stackBadge }
        .overlay(alignment: .bottomLeading) {
            SmartPreviewChip(badge: availability, pending: pendingEdit, compact: true)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        // D6 (IMPROVEMENTS.md): same gap as `LibraryThumbnailCell` — an
        // `.onTapGesture` on a plain view isn't AT-actionable, the
        // thumbnail is `Image(decorative:)` (deliberately silent), and
        // "current photo" is a white ring only. `children:
        // .ignore` (not `.contain`) since this cell, unlike the Library
        // grid's, has no child controls of its own to preserve.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((isMissing ? "\(photo.filename), missing" : photo.filename) + (badgeLabel.isEmpty ? "" : ", \(badgeLabel)")
            + marks.accessibilityParts.map { ", \($0)" }.joined()
            + ([availability?.title, pendingEdit?.chipTitle].compactMap { $0 }).map { ", \($0)" }.joined())
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction { onTap() }
        .task(id: FilmstripThumbnailKey(editKey: photo.editKey, revision: thumbnailRevision)) {
            // Reset immediately — see `LibraryThumbnailCell`'s own
            // `.task(id:)` for why a reused cell must not carry over the
            // previous photo's `isMissing` value.
            isMissing = false
            // Computed unconditionally, concurrently with the thumbnail
            // fetch — see `LibraryThumbnailCell`'s own `.task(id:)` for
            // why this can't be gated on the decode failing.
            async let thumbnail = catalog.thumbnail(for: photo)
            async let missingCheck = catalog.isPhotoConfirmedMissing(photo)
            // A RAW's real thumbnail waits its turn behind `RawDecoder.RenderGate`; show the camera's embedded preview meanwhile (same rule and
            // Preferences switch as the Library grid: only into an empty cell, unedited RAW only, never cached).
            if image == nil, let quick = await catalog.quickThumbnailPreview(for: photo), !Task.isCancelled, image == nil {
                image = quick
            }
            let thumb = await thumbnail
            let missing = await missingCheck
            // See `LibraryThumbnailCell`'s own `.task(id:)` for why this
            // guard matters even though `.task(id:)` should only recycle
            // onto a genuinely different path.
            guard !Task.isCancelled else { return }
            image = thumb
            isMissing = missing
        }
    }
}

extension FilmstripCell {
    /// A collapsed stack's size, or the stack glyph on an expanded member (the Library grid's convention, smaller).
    @ViewBuilder
    fileprivate var stackBadge: some View {
        switch badge {
        case .count(let count):
            Text("\(count)")
                .font(Theme.Font.caption(.bold)).monospacedDigit()
                .padding(.horizontal, Theme.Space.px5).padding(.vertical, Theme.Space.px1)
                .background(Theme.raised, in: Capsule())
                .foregroundStyle(Theme.textPrimary)
                .padding(Theme.Space.px3)
        case .marker:
            Image(systemName: "square.stack")
                .font(Theme.Font.micro(.bold))
                .padding(Theme.Space.px3)
                .background(Theme.raised, in: Circle())
                .foregroundStyle(Theme.textPrimary)
                .padding(Theme.Space.px3)
        case .none:
            EmptyView()
        }
    }
}

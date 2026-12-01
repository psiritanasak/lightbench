import SwiftUI

/// The Library's right-hand info panel (slice A6): a read-only summary of the focused photo, built by the pure
/// `LibraryInfoPanelContent`. Editing reuses the existing sheets (the Title and Keywords buttons here); rating, flag and label are
/// controls that write the focused photo's own row through the grid's single-photo `CatalogModel` setters, gated by
/// `LibraryInfoPanelEditing` (the cell menu's gates).
struct LibraryInfoPanelView: View {
    @ObservedObject var catalog: CatalogModel
    /// The busy state the photo action menu gates on, read by `ContentView` (rating, flag and label are off while a sheet or tool runs).
    let actionContext: PhotoActionContext
    /// Confirmed-missing state of the focused photo, checked off the main actor (`isPhotoConfirmedMissing`).
    @State private var missingKey: String?

    private var focusedPhoto: Photo? {
        guard let key = catalog.focusedPhotoPath else { return nil }
        return catalog.photos.first { $0.editKey == key }
    }

    private var content: LibraryInfoPanelContent? {
        guard let photo = focusedPhoto, let id = photo.id else { return nil }
        let master = photo.masterId ?? id
        // Keywords belong to each VERSION (a virtual copy's own id); info and metadata are keyed by the master.
        let names = catalog.keywords(for: photo).map(\.name)
        return LibraryInfoPanelContent.make(photo: photo, metadata: catalog.metadataByPhotoID[master], info: catalog.infoByPhotoID[master],
                                            keywords: names, isMissing: missingKey == photo.editKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            let selection = catalog.visibleSelectionForInfoPanel
            switch LibraryInfoSelectionSummary.mode(hasFocusedPhoto: content != nil, visibleSelectedCount: selection.count) {
            case .photo:
                // The grid's cells are built ONCE per body (it filters and sorts); the photo keys act only on a photo the grid shows.
                if let content {
                    panel(content, isShown: LibraryInfoPanelEditing.isShown(editKey: catalog.focusedPhotoPath, in: catalog.gridPhotos))
                }
            case .summary:
                if let summary = LibraryInfoSelectionSummary.make(photos: selection, keywordNames: { catalog.keywords(for: $0).map(\.name) }) {
                    summaryPanel(summary, ids: selection.compactMap(\.id))
                }
            case .empty:
                Text("Select a photo to see its details.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.panel)
        .task(id: "\(catalog.focusedPhotoPath ?? "")|\(catalog.photos.count)") {   // re-checks when the rows arrive after the focus is set
            guard let photo = focusedPhoto else { missingKey = nil; return }
            let missing = await catalog.isPhotoConfirmedMissing(photo)
            if !Task.isCancelled { missingKey = missing ? photo.editKey : nil }
        }
    }

    @ViewBuilder
    private func panel(_ content: LibraryInfoPanelContent, isShown: Bool) -> some View {
        Text(content.fileName)
            .font(.headline)
            .foregroundStyle(Theme.textPrimary)
            .lineLimit(2)
            .truncationMode(.middle)
        Text(content.folderPath)
            .font(.caption2)
            .foregroundStyle(Theme.textTertiary)
            .lineLimit(2)
            .truncationMode(.head)
        if content.isMissing {
            Text("This file is missing on disk.")
                .font(.caption)
                .foregroundStyle(Theme.warning)
        }
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if content.metadataState == .reading {
                Text("Reading details…").font(.caption).foregroundStyle(Theme.textSecondary)
            }
            ForEach([content.captureLine, content.cameraLine, content.exposureLine, content.dimensionsLine, content.fileSizeLine].compactMap { $0 }, id: \.self) { line in
                Text(line).font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        Divider()
        if let photo = focusedPhoto {
            let enabled = LibraryInfoPanelEditing.isEnabled(context: actionContext, isShown: isShown)
            HStack(spacing: Theme.Space.m) {
                StarRatingRow(rating: content.rating) { catalog.setRating($0, for: photo) }
                ForEach([FlagStatus.picked, .rejected], id: \.self) { target in
                    FlagToggleButton(target: target, current: content.flag, isEnabled: enabled,
                                     help: target == .picked ? "Pick (P)" : "Reject (X)") {
                        catalog.setFlagStatus(LibraryInfoPanelEditing.flag(pressing: $0, current: content.flag), for: photo)
                    }
                }
                ColorLabelDots(current: content.label, isEnabled: enabled) {
                    catalog.setColorLabel(LibraryInfoPanelEditing.label(pressing: $0, current: content.label), for: photo)
                }
            }
            .disabled(!enabled)
            .font(.caption)
        }
        if let photo = focusedPhoto {
            // Rebuilt per photo (`.id`), so a draft can only ever belong to the photo it was typed for. Same gate as the controls above.
            LibraryInfoTextFields(catalog: catalog, photo: photo, title: content.title, caption: content.caption,
                                  enabled: LibraryInfoPanelEditing.isEnabled(context: actionContext, isShown: isShown))
                .id(photo.editKey)
        }
        if !content.keywords.isEmpty {
            Text(content.keywords.joined(separator: ", ")).font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        if let id = focusedPhoto?.id {
            // Title and Caption are edited inline above; the Info sheet (Creator, Copyright) stays on the Info… button.
            let target = PhotoActionTarget(count: 1, visibleCount: isShown ? 1 : 0)
            sheetButtons(ids: [id], target: target)
        }
    }

    /// Info… and Keywords…, off in exactly the states the menu items are (`PhotoActionMenu.isEnabled`). Unsaved Title / Caption drafts are
    /// written first (`flushInfoPanelDrafts`), so opening a sheet never drops typed text.
    private func sheetButtons(ids: [Int64], target: PhotoActionTarget) -> some View {
        HStack(spacing: Theme.Space.s) {
            Button("Info…") { catalog.flushInfoPanelDrafts(); catalog.infoSheetPhotoIDs = ids }
                .disabled(!PhotoActionMenu.isEnabled(.editInfo, target: target, context: actionContext))
            Button("Keywords…") { catalog.flushInfoPanelDrafts(); catalog.keywordSheetPhotoIDs = ids }
                .disabled(!PhotoActionMenu.isEnabled(.editKeywords, target: target, context: actionContext))
        }
        .buttonStyle(FlatButtonStyle(fullWidth: true))
        .lineLimit(1)
    }

    @ViewBuilder
    private func summaryPanel(_ summary: LibraryInfoSelectionSummary, ids: [Int64]) -> some View {
        Text("\(summary.count) photos selected")
            .font(.headline)
            .foregroundStyle(Theme.textPrimary)
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            summaryRow("Rating:", summary.rating) { String(repeating: "★", count: $0) + String(repeating: "☆", count: 5 - $0) }
            summaryRow("Flag:", summary.flag) { $0.menuTitle }
            summaryRow("Label:", summary.label) { $0.menuTitle }
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                Text("Keywords:").foregroundStyle(Theme.textTertiary)
                Text(LibraryInfoSelectionSummary.keywordsText(summary.keywords)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption)
        }
        // Both sheets edit exactly the visible selected photos listed in the summary.
        sheetButtons(ids: ids, target: PhotoActionTarget(count: ids.count, visibleCount: ids.count))
    }

    private func summaryRow<V>(_ title: String, _ value: LibraryInfoSelectionSummary.Agreement<V>, text: (V) -> String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Text(title).foregroundStyle(Theme.textTertiary)
            switch value {
            case .same(let v): Text(text(v)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            case .mixed: Text("Mixed").foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.caption)
    }
}

/// The focused photo's Title and Caption as text fields. Owned per photo (`.id(photo.editKey)` at the call site): every draft carries
/// that photo's key, a commit writes to THIS `photo` only (`CatalogModel.setInfo`, one field at a time, like the Info sheet), and the
/// view going away (another photo focused, panel hidden) commits an edited draft to its own photo, or discards it when the fields are
/// disabled. The shown text is the draft while one exists, otherwise the stored value, so a catalog refresh never overwrites typing.
private struct LibraryInfoTextFields: View {
    @ObservedObject var catalog: CatalogModel
    let photo: Photo
    let title: String
    let caption: String
    let enabled: Bool

    @State private var drafts: [InfoText.Field: LibraryInfoPanelEditing.Draft] = [:]
    /// This instance's identity in `InfoPanelFieldRegistry` (views are rebuilt per photo and can overlap).
    @State private var token = UUID()
    @FocusState private var focused: InfoText.Field?

    /// The write is possible while the photo's row is still loaded (`CatalogModel.setInfo` resolves its master).
    private var photoExists: Bool { catalog.photos.contains { $0.editKey == photo.editKey } }

    private func stored(_ field: InfoText.Field) -> String { field == .title ? title : caption }

    private func binding(_ field: InfoText.Field) -> Binding<String> {
        Binding(
            get: { drafts[field]?.text ?? stored(field) },
            set: { newText in
                var draft = drafts[field] ?? LibraryInfoPanelEditing.Draft(photoKey: photo.editKey, field: field, baseline: stored(field))
                draft.edit(newText)
                drafts[field] = draft
            })
    }

    /// Writes an edited draft (normalized, only if it changes the CURRENT stored value) to this view's photo, then drops it.
    private func commit(_ field: InfoText.Field) {
        guard let draft = drafts[field] else { return }
        drafts[field] = nil
        guard LibraryInfoPanelEditing.draftApplies(draft, toPhotoKey: photo.editKey), photoExists,
              let value = draft.valueToWrite(stored: InfoSheetDraft.value(catalog.info(for: photo), field)) else { return }
        let change = LibraryInfoPanelEditing.change(field: field, value: value)
        catalog.setInfo(change.info, fields: change.fields, forPhotos: [photo])
    }

    /// Commits every edited draft to this view's own photo (`leaveOutcome`).
    private func flush() {
        for field in LibraryInfoPanelEditing.fields
        where LibraryInfoPanelEditing.leaveOutcome(draft: drafts[field], photoExists: photoExists) == .commit { commit(field) }
    }

    private func revert(_ field: InfoText.Field) {
        drafts[field] = nil
        focused = nil
    }

    /// Tab in the Caption editor would insert a tab character: move on instead (Shift-Tab: back to the Title).
    private func captionTab(_ press: KeyPress) -> KeyPress.Result {
        guard !press.modifiers.contains(.option), !press.modifiers.contains(.control) else { return .ignored }
        focused = press.modifiers.contains(.shift) ? .title : nil
        return .handled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            TextField("Title", text: binding(.title))
                .textFieldStyle(.roundedBorder)
                .focused($focused, equals: .title)
                .onSubmit { commit(.title) }
                .onExitCommand { revert(.title) }
                .accessibilityLabel("Title")
            TextEditor(text: binding(.caption))
                .font(.body)
                .frame(height: Theme.Metrics.infoCaptionHeight)
                .focused($focused, equals: .caption)
                .onKeyPress(.escape) { revert(.caption); return .handled }
                .onKeyPress(keys: [.tab], action: captionTab)
                .accessibilityLabel("Caption")
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.s).stroke(Theme.hairline))
            if photo.isVirtualCopy {
                Text(InfoFieldsView.copyNote(count: 1)).font(.caption2).foregroundStyle(Theme.textSecondary)
            }
        }
        .disabled(!enabled)
        .onChange(of: focused) { old, new in
            if let old, old != new { commit(old) }
        }
        .onChange(of: focused) { _, now in catalog.infoPanelFields.setFocused(now != nil, token: token) }
        .onChange(of: enabled) { _, now in
            if !now { flush() }   // a sheet or tool took over: write the typed text to its own photo first, then the fields go off
        }
        .onAppear { catalog.infoPanelFields.register(editKey: photo.editKey, token: token, flush: flush) }
        .onDisappear {
            flush()
            catalog.infoPanelFields.unregister(editKey: photo.editKey, token: token)
            catalog.infoPanelFields.setFocused(false, token: token)   // only THIS instance's token: a newer focused instance is untouched
        }
    }
}

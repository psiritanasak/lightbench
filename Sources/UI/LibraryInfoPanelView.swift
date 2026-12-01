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
            if let content {
                // The grid's cells are built ONCE per body (it filters and sorts); the photo keys act only on a photo the grid shows.
                panel(content, isShown: LibraryInfoPanelEditing.isShown(editKey: catalog.focusedPhotoPath, in: catalog.gridPhotos))
            } else {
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
        if !content.title.isEmpty {
            Text(content.title).font(.callout).foregroundStyle(Theme.textPrimary)
        }
        if !content.caption.isEmpty {
            Text(content.caption).font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        if !content.keywords.isEmpty {
            Text(content.keywords.joined(separator: ", ")).font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        if let id = focusedPhoto?.id {
            HStack(spacing: Theme.Space.s) {
                Button("Info…") { catalog.infoSheetPhotoIDs = [id] }
                Button("Keywords…") { catalog.keywordSheetPhotoIDs = [id] }
            }
            .buttonStyle(FlatButtonStyle(fullWidth: true))
            .lineLimit(1)
        }
    }
}

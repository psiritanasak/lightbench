import SwiftUI

/// The Library's right-hand info panel (slice A6): a read-only summary of the focused photo, built by the pure
/// `LibraryInfoPanelContent`. Editing reuses the existing sheets (the Title and Keywords buttons here); rating, flag and label are changed
/// with the keys and the cell menu as before.
struct LibraryInfoPanelView: View {
    @ObservedObject var catalog: CatalogModel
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
                panel(content)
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
    private func panel(_ content: LibraryInfoPanelContent) -> some View {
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
        HStack(spacing: Theme.Space.s) {
            Text(String(repeating: "★", count: content.rating) + String(repeating: "☆", count: 5 - content.rating))
                .foregroundStyle(Theme.markOn)
            if content.flag != .none { Text(content.flag.menuTitle).foregroundStyle(Theme.textSecondary) }
            if content.label != .none { Text(content.label.menuTitle).foregroundStyle(Theme.textSecondary) }
        }
        .font(.caption)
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

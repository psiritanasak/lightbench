import SwiftUI

/// The preview sheet of "Relocate Folder…": what was found at the new location, what stays as it is, and the note that no file is touched.
/// Nothing is written until Relocate is pressed.
struct RelocateFolderSheetView: View {
    let preview: RelocateFolderRules.Preview
    let onCancel: () -> Void
    let onRelocate: () -> Void

    var body: some View {
        SheetScaffold(
            title: "Relocate Folder",
            size: .medium,
            status: RelocateFolderRules.blockedReason(preview).map { SheetStatus(text: $0, tone: .caution) },
            actions: .commit(verb: "Relocate", enabled: preview.canApply, primaryIsDefault: true),
            onDismiss: onCancel,
            onPrimary: onRelocate,
            content: { bodyContent }
        )
    }

    private var bodyContent: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                pathRow("Old location", preview.plan.oldRoot)
                pathRow("New location", preview.plan.newRoot)
            }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                ForEach(RelocateFolderRules.countLines(preview), id: \.self) { line in
                    Text(line).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(RelocateFolderRules.identityNote)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(RelocateFolderRules.filesNote)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pathRow(_ label: String, _ path: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.px1) {
            Text(label).font(.caption).foregroundStyle(Theme.textSecondary)
            Text(path).font(.system(.callout, design: .monospaced)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
        }
    }
}

/// Performs a sidebar request (`catalog.relocateFolderRequested`), hosts the preview sheet and relays the result. Bundled inside
/// `LibraryToolSheetsModifier`. A request made while another sheet or dialog is up is dropped (`blocked`).
struct RelocateFolderDialogModifier: ViewModifier {
    @ObservedObject var catalog: CatalogModel
    @ObservedObject var model: RelocateFolderModel
    let providers: RenameProviders
    let blocked: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: catalog.relocateFolderRequested) { _, id in
                guard let id else { return }
                catalog.relocateFolderRequested = nil
                guard !blocked else { return }
                Task { await model.request(collectionID: id, providers: providers, catalog: catalog) }
            }
            .sheet(isPresented: Binding(get: { model.pending != nil }, set: { if !$0 { model.cancel() } })) {
                if let preview = model.pending {
                    RelocateFolderSheetView(
                        preview: preview, onCancel: { model.cancel() },
                        onRelocate: { model.confirm(preview, providers: providers, catalog: catalog) })
                }
            }
            .relayFeedback($model.feedback, to: catalog.post)
    }
}

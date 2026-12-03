import SwiftUI

/// The strip above the Editor's rating bar while a photo is shown from its Smart Preview: says so, notes that fine detail may
/// differ on the original, and offers "Original available - Switch" once the drive answers again. Nothing here swaps pixels by
/// itself; the button is the only way (`ImageDocumentModel.switchToOriginal`). Renders nothing for an ordinary photo.
struct SmartPreviewBanner: View {
    @ObservedObject var document: ImageDocumentModel

    var body: some View {
        if document.sourceKind == .smartPreview {
            HStack(spacing: Theme.Space.s) {
                Image(systemName: "externaldrive.badge.xmark").foregroundStyle(Theme.warning)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text("Editing a Smart Preview. The original is offline.")
                        .font(Theme.Font.body(.medium)).foregroundStyle(Theme.textPrimary)
                    if !document.previewOpenedFromBaseline {
                        Text(SmartPreviewFeatureGate.baselineNote)
                            .font(Theme.Font.caption()).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(SmartPreviewFeatureGate.resolutionNote)
                        .font(Theme.Font.caption()).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Space.s)
                if document.isSwitchingToOriginal {
                    ProgressView().controlSize(.small)
                } else if document.originalAvailableToSwitch {
                    Button("Original available - Switch") { Task { await document.switchToOriginal() } }
                        .buttonStyle(FlatButtonStyle(prominent: true, compact: true))
                        .lineLimit(1).fixedSize()
                        .help("Saves your offline edits next to the photo, then opens the original. Your undo history is kept.")
                }
            }
            .padding(.horizontal, Theme.Space.m)
            .padding(.vertical, Theme.Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.panel)
            .overlay(alignment: .top) { Divider() }
            .accessibilityElement(children: .contain)
        }
    }
}

/// The keep-offline / keep-disk choice a switch opens when the edit file on disk changed while the photo was offline. Neither answer
/// is the default: the user picks one, then confirms.
struct SmartPreviewConflictSheet: View {
    @ObservedObject var document: ImageDocumentModel
    let conflict: OfflineEditConflict
    @State private var choice: OfflineConflictChoice?

    var body: some View {
        SheetScaffold(
            title: "Two versions of the edits for \(conflict.photoName)",
            size: .medium,
            status: SheetStatus(text: conflict.reason, tone: .caution),
            actions: .commit(verb: "Apply", enabled: choice != nil, primaryIsDefault: false),
            onDismiss: { document.dismissOfflineConflict() },
            onPrimary: {
                guard let choice else { return }
                Task { await document.resolveOfflineConflict(choice) }
            },
            content: {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    Text(OfflineConflictText.explanation(for: conflict.reasonCase))
                        .font(Theme.Font.caption()).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("", selection: $choice) {
                        Text("Keep the edits made offline").tag(OfflineConflictChoice?.some(.keepOffline))
                        Text("Keep the edits saved with the photo").tag(OfflineConflictChoice?.some(.keepDisk))
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    Text(OfflineConflictText.backupNote(for: conflict.reasonCase))
                        .font(Theme.Font.caption()).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if conflict.discardsOpenEdits {
                        Text(OfflineConflictText.discardsOpenEditsNote)
                            .font(Theme.Font.caption()).foregroundStyle(Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        )
    }
}

/// Hosts the conflict sheet in its own modifier (`ContentView` is near the type-checker limit).
struct SmartPreviewConflictModifier: ViewModifier {
    @ObservedObject var document: ImageDocumentModel

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { document.offlineConflict }, set: { if $0 == nil { document.dismissOfflineConflict() } })) { conflict in
            SmartPreviewConflictSheet(document: document, conflict: conflict)
        }
    }
}

/// Gives the Editor model its Smart Preview environment once the catalog is open (only when nothing set one already, so another
/// owner of the offline-edit flusher can install its own first).
struct SmartPreviewWiringModifier: ViewModifier {
    let document: ImageDocumentModel
    @ObservedObject var catalog: CatalogModel

    func body(content: Content) -> some View {
        content.task(id: catalog.isLoaded) {
            // The catalog's one store and one flusher; the background pass skips the key the Editor has open on a preview.
            catalog.smartPreviews.openSessionEditKeys = { [document] in
                var keys = document.awayQueuedEditKeys
                if document.sourceKind == .smartPreview, let key = document.currentEditKey { keys.insert(key) }
                return keys
            }
            catalog.smartPreviews.afterVolumeChange = { [document] in Task { await document.retryAwayEditsIfReachable() } }
            guard document.smartPreviews == nil, let database = catalog.database,
                  let spool = catalog.offlineEditsStore(), let flusher = catalog.offlineEditsFlusher() else { return }
            document.smartPreviews = .standard(
                database: database, store: catalog.smartPreviews.store, spool: spool, flusher: flusher,
                probe: catalog.smartPreviews.probe, snapshots: catalog.sidecarSnapshotStore(), didChange: { [weak catalog] in catalog?.noteOfflineEditsChanged() },
                requestFlushPass: { [weak catalog] in Task { await catalog?.runOfflineEditsPass(manual: false) } })
        }
    }
}

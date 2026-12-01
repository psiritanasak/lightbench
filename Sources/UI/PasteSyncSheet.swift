import SwiftUI

/// Sync Settings: the Paste Settings confirmation as a sheet with one checkbox per group of adjustments (`SyncGroup`). The ticked groups
/// are what the paste carries; everything else stays with each photo. Commit = "Paste" (Return), Cancel = Esc.
struct PasteSyncSheet: View {
    @ObservedObject var model: PasteSettingsModel
    let targets: [Photo]
    let openPhotoIsTarget: Bool
    let onPaste: () -> Void

    private var summary: String {
        let count = targets.count
        return "Paste onto \(count) photo\(count == 1 ? "" : "s")"
    }

    var body: some View {
        SheetScaffold(
            title: summary,
            size: .medium,
            status: SheetStatus(text: openPhotoIsTarget ? "Undo Paste in the Photo menu can reverse this until you edit those photos (photos with no edit file before go back to the untouched look); the open photo has its own undo in History." : "Undo Paste in the Photo menu can reverse this until you edit those photos (photos with no edit file before go back to the untouched look).", tone: .info),
            actions: .commit(verb: "Paste", enabled: !model.syncGroups.isEmpty),
            onDismiss: { model.pendingTargets = nil },
            onPrimary: onPaste,
            leading: {
                HStack(spacing: Theme.Space.s) {
                    Button("All") { model.syncGroups = Set(SyncGroup.allCases) }
                    Button("Defaults") { model.syncGroups = SyncGroup.defaultOn }
                    Button("None") { model.syncGroups = [] }
                }
                .buttonStyle(FlatButtonStyle())
                .lineLimit(1)
                .fixedSize() // never wrap a button label when the status text beside them is long
            },
            content: { groupList }
        )
    }

    private var groupList: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text("Copied from \(model.copied?.sourceFileName ?? "the copied photo"). Tick what to paste; the rest stays as it is on each photo. Masks, red-eye points, retouch spots and RAW-specific adjustments are never pasted.")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(SyncGroup.allCases) { group in
                Toggle(group.title, isOn: Binding(
                    get: { model.syncGroups.contains(group) },
                    set: { isOn in
                        if isOn { model.syncGroups.insert(group) } else { model.syncGroups.remove(group) }
                    }
                ))
            }
        }
    }
}

/// Hosts the sheet in its own modifier (`ContentView` is near the type-checker limit).
struct PasteSyncSheetModifier: ViewModifier {
    @ObservedObject var model: PasteSettingsModel
    let openPhotoIsTarget: ([Photo]) -> Bool
    let onPaste: ([Photo]) -> Void

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { model.pendingTargets != nil },
            set: { if !$0 { model.pendingTargets = nil } }
        )) {
            let targets = model.pendingTargets ?? []
            PasteSyncSheet(model: model, targets: targets, openPhotoIsTarget: openPhotoIsTarget(targets), onPaste: { onPaste(targets) })
        }
    }
}

extension View {
    func pasteSyncSheet(model: PasteSettingsModel, openPhotoIsTarget: @escaping ([Photo]) -> Bool, onPaste: @escaping ([Photo]) -> Void) -> some View {
        modifier(PasteSyncSheetModifier(model: model, openPhotoIsTarget: openPhotoIsTarget, onPaste: onPaste))
    }
}

/// Forgets "Undo Paste" when files are about to move or change under it (a rename, a Trash / copy-in / XMP run, a merge). Undo also
/// re-checks every file's content, so this is a second guard, not the only one.
struct PasteUndoInvalidationModifier: ViewModifier {
    let model: PasteSettingsModel
    let renameWorking: Bool
    let fileToolBusy: Bool
    let mergeBusy: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: renameWorking) { _, now in if now { model.invalidateUndo() } }
            .onChange(of: fileToolBusy) { _, now in if now { model.invalidateUndo() } }
            .onChange(of: mergeBusy) { _, now in if now { model.invalidateUndo() } }
    }
}

extension View {
    func pasteUndoInvalidation(model: PasteSettingsModel, renameWorking: Bool, fileToolBusy: Bool, mergeBusy: Bool) -> some View {
        modifier(PasteUndoInvalidationModifier(model: model, renameWorking: renameWorking, fileToolBusy: fileToolBusy, mergeBusy: mergeBusy))
    }
}

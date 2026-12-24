import AppKit
import Foundation

/// "Relocate Folder…" (sidebar folder row): the folder was moved or renamed in Finder, so its photos' catalog paths are repointed to the new
/// location. Owned by `CatalogModel` like `xmp`/`trash`; `RelocateFolderDialogModifier` presents the preview sheet and the result.
///
/// Flow: the sidebar REQUESTS (`catalog.relocateFolderRequested`) -> a folder panel for the NEW location (this is also the sandbox grant) ->
/// the plan is built (off the main actor) -> the preview sheet (`pending`) shows what was found / is still missing / collides -> Relocate applies
/// it in one transaction. The app never moves, copies or deletes a file; there is no in-app Undo (relocating back reverses it).
///
/// Refused while the photo open in the Editor lives under the folder (its debounced sidecar save would write to the OLD path) and while any
/// other tool, sheet or dialog is up; both are checked again after the panel and again when Relocate is pressed.
@MainActor
final class RelocateFolderModel: ObservableObject {
    @Published private(set) var pending: RelocateFolderRules.Preview? { didSet { publishBusy() } }
    @Published private(set) var isWorking = false { didSet { publishBusy() } }
    /// The finished action's result, relayed to the window's one feedback inbox by `RelocateFolderDialogModifier`.
    @Published var feedback: Feedback?
    /// A message written as a plain string is a refusal or an error (an alert); a finished run is `RelocateFolderRules.notice`.
    var statusMessage: String? {
        get { feedback?.message }
        set { feedback = newValue.map { Feedback.error(RelocateFolderRules.feedbackTitle, $0) } }
    }

    var isBusy: Bool { isWorking || pending != nil }

    private weak var catalog: CatalogModel?
    private func publishBusy() {
        catalog?.relocateFolderBusy = isBusy
        catalog?.relocateFolderSheetPresented = pending != nil
    }

    /// Asks where the folder is now. Injected in tests; the default is an `NSOpenPanel` (also the sandbox grant for the new location).
    var chooseNewFolder: (_ oldFolder: URL) -> URL? = { old in
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = old.deletingLastPathComponent()
        panel.message = "Choose the new location of \u{201C}\(old.lastPathComponent)\u{201D} (it was at \(old.path)). Your files are not moved."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// Set by `ContentView`: closes the Editor's photo when it is under the old root (Library only) and returns the refusal text, or nil.
    var closeEditorPhoto: @MainActor (EditorCloseForAction.Scope) -> String? = { _ in nil }

    nonisolated static let editorPhotoMessage =
        "The photo open in the Editor is in this folder. Close it (go back to the Library, then open another photo) and try again."

    // MARK: - Request

    func request(collectionID: Int64, providers: RenameProviders, catalog: CatalogModel) async {
        self.catalog = catalog
        guard !isBusy else { return }
        guard let collection = catalog.collections.first(where: { $0.id == collectionID && $0.isFolder }),
              let oldRoot = collection.folderPath else {
            statusMessage = "This folder is no longer in the Library."
            return
        }
        // The photo open in the Editor is under this folder: close it first, but ONLY when everything else would let the relocation start
        // (checked with the open photo treated as closed). A refused close reports one error and goes no further; a photo that is NOT
        // closed (Cull, a refused close) still hits the open-photo refusal below. Accepted: cancelling the folder panel leaves the Editor empty.
        if let open = providers.openPhotoPath(), RelocateFolderRules.openPhotoIsUnder(open, root: oldRoot),
           refusal(oldRoot: oldRoot, providers: providers, catalog: catalog, ignoringOpenPhoto: true) == nil,
           let reason = closeEditorPhoto(.folder(oldRoot: oldRoot)) {
            statusMessage = reason
            return
        }
        if let reason = refusal(oldRoot: oldRoot, providers: providers, catalog: catalog) { statusMessage = reason; return }
        isWorking = true // single flight: the panel and the plan below suspend
        defer { isWorking = false }
        guard let picked = chooseNewFolder(URL(fileURLWithPath: oldRoot)) else { return }
        // A modal panel pumps the run loop: anything may have started meanwhile.
        if let reason = refusal(oldRoot: oldRoot, providers: providers, catalog: catalog) { statusMessage = reason; return }
        // Note: the new folder's saved access (`activateFolderAccess`) persists even if the user cancels the sheet. That is harmless: it is the
        // user's own pick, and the folder is only read.
        // A warning does not stop the plan: the panel's own grant lets this session read the folder.
        if let warning = catalog.activateFolderAccess(for: picked) {
            catalog.post(Feedback(kind: .warning, title: RelocateFolderRules.feedbackTitle, message: warning))
        }
        do {
            let preview = try await catalog.buildRelocationPreview(collectionID: collectionID, oldRoot: oldRoot, newRoot: picked.path)
            if let reason = refusal(oldRoot: oldRoot, providers: providers, catalog: catalog) { statusMessage = reason; return }
            pending = preview
        } catch let refused as FolderRelocationRefusal {
            statusMessage = RelocateFolderRules.message(for: refused)
        } catch {
            statusMessage = "Couldn't read the Library to build the preview: \(error.localizedDescription). Nothing was changed."
        }
    }

    func cancel() { pending = nil }

    // MARK: - Apply

    /// Applies `preview` (the value the sheet handed its button, not `pending`, which is cleared here).
    func confirm(_ preview: RelocateFolderRules.Preview, providers: RenameProviders, catalog: CatalogModel) {
        self.catalog = catalog
        guard !isWorking else { return }
        isWorking = true
        pending = nil
        Task {
            defer { isWorking = false }
            if let reason = refusal(oldRoot: preview.plan.oldRoot, providers: providers, catalog: catalog) { statusMessage = reason; return }
            switch await catalog.applyFolderRelocation(preview) {
            case .success(let result):
                var notice = RelocateFolderRules.notice(newRoot: preview.plan.newRoot, plan: preview.plan, result: result)
                // The Editor is not gated on this tool's busy flag, so a photo under the old folder may have been opened during the write:
                // its paths are stale until it is reopened.
                if let open = providers.openPhotoPath(), RelocateFolderRules.openPhotoIsUnder(open, root: preview.plan.oldRoot) {
                    notice.message += " A photo from this folder was opened in the Editor while this ran: go back to the Library and reopen it before editing."
                }
                feedback = notice
            case .failure(let error):
                statusMessage = Self.message(for: error)
            }
        }
    }

    /// Every failure means nothing changed (the write is one transaction).
    nonisolated static func message(for error: Error) -> String {
        if let write = error as? FolderRelocationWriteError { return RelocateFolderRules.message(for: write) }
        if let refused = error as? FolderRelocationRefusal { return RelocateFolderRules.message(for: refused) }
        if let catalogError = error as? CatalogDatabaseError { return catalogError.message }
        return "Couldn't update the Library: \(error.localizedDescription). Nothing was changed."
    }

    /// Why the relocation must not run right now, or nil. The tool's OWN busy flag is not counted (it would refuse itself).
    private func refusal(oldRoot: String, providers: RenameProviders, catalog: CatalogModel, ignoringOpenPhoto: Bool = false) -> String? {
        if catalog.isRenameInProgress { return CatalogModel.renameInProgressMessage }
        if let reason = providers.busyReason() { return reason }
        if catalog.toolSheetIsBusyExceptRelocate || catalog.fileToolBusyExceptRelocate {
            return "Another task is running or a sheet is open — finish it first."
        }
        if !ignoringOpenPhoto, let open = providers.openPhotoPath(), RelocateFolderRules.openPhotoIsUnder(open, root: oldRoot) { return Self.editorPhotoMessage }
        return nil
    }
}

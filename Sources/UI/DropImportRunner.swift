import AppKit

/// Imports several photos dropped from Finder (two or more) into the Library. A dropped file's sandbox access covers that file only, so the
/// folder each photo sits in is granted ONCE through the folder panel (skipped when the catalog already covers it); a declined prompt
/// adds nothing, and if EVERY prompt is declined the first photo opens in the Editor instead (the old behaviour). The result is ONE
/// `Feedback` posted through the catalog's queue. Shaped like `XMPModel`: one prompt per distinct folder, the state checked again
/// after every panel (it runs a nested run loop).
@MainActor
final class DropImportRunner {
    struct Outcome: Equatable {
        var added = 0
        var alreadyIn = 0
        var notAdded = 0
        /// Every folder was declined or refused and nothing was added: the caller opens the first photo in the Editor.
        var fellBack = false
    }

    private let catalog: CatalogModel
    /// Why a drop is refused right now (the same rules as the menus); checked before the first prompt and after every panel.
    private let refusal: () -> String?
    /// Asks for access to a folder holding `photoCount` dropped photos; nil = declined. Injectable: tests never open a real panel.
    var chooseFolder: (_ folder: URL, _ photoCount: Int) -> URL? = DropImportRunner.runPanel

    /// The refusal rules for a drop import, the same as the menus' but WITHOUT this import's own busy flag (`toolSheetIsBusyExceptDropImport`):
    /// a running import must not refuse itself. A NEW drop while one runs is refused by the modifier through `toolSheetIsBusy`.
    static func refusal(catalog: CatalogModel, renameWorking: Bool, culling: Bool, loadInFlight: Bool) -> String? {
        DroppedItems.refusal(
            renameWorking: renameWorking, renameInProgress: catalog.isRenameInProgress, culling: culling,
            loadInFlight: loadInFlight, toolSheetBusy: catalog.toolSheetIsBusyExceptDropImport)
    }

    /// Writes one folder's photos (injectable so a test can make it fail; the default is `CatalogModel.registerDroppedPhotos`).
    var register: (_ photos: [URL], _ parent: URL, _ granted: URL?) async throws -> (result: ImportResult, accessWarning: String?)

    init(catalog: CatalogModel, refusal: @escaping () -> String?) {
        self.catalog = catalog
        self.refusal = refusal
        self.register = { [unowned catalog] photos, parent, granted in
            try await catalog.registerDroppedPhotos(photos, under: parent, access: granted)
        }
    }

    func run(photos: [URL]) async -> Outcome {
        let plan = DropImportPlan(photos: photos)
        var outcome = Outcome()
        guard !plan.folders.isEmpty else { return outcome }
        catalog.dropImportBusy = true
        defer { catalog.dropImportBusy = false }

        var problems: [String] = []
        var warnings: [String] = []
        var importedFolders: [URL] = []
        var importedPaths = Set<String>()
        var declined: [URL] = []
        var stoppedBy: String?

        for folder in plan.folders {
            if let message = refusal() { stoppedBy = message; outcome.notAdded += folder.photos.count; continue }
            if stoppedBy != nil { outcome.notAdded += folder.photos.count; continue }

            var granted: URL?
            if !catalog.isFolderCovered(folder.url) {
                guard let chosen = chooseFolder(folder.url, folder.photos.count), chosen.coversAccess(to: folder.url) else {
                    declined.append(folder.url)
                    outcome.notAdded += folder.photos.count
                    continue
                }
                granted = chosen
                // The panel pumps the run loop: a rename, load or sheet may have started meanwhile.
                if let message = refusal() { stoppedBy = message; outcome.notAdded += folder.photos.count; continue }
            }
            do {
                let registered = try await register(folder.photos, folder.url, granted)
                outcome.added += registered.result.inserted
                outcome.alreadyIn += registered.result.skipped
                importedFolders.append(folder.url)
                folder.photos.forEach { importedPaths.insert($0.path) }
                if let warning = registered.accessWarning { warnings.append(warning) }
            } catch {
                outcome.notAdded += folder.photos.count
                problems.append("\"\(folder.url.lastPathComponent)\": \(error.localizedDescription)")
            }
        }

        if outcome.added + outcome.alreadyIn == 0, !declined.isEmpty, stoppedBy == nil, problems.isEmpty, warnings.isEmpty {
            outcome.fellBack = true
            catalog.post(DropImportSummary.fallbackFeedback(otherPhotos: max(plan.total - 1, 0)))
            return outcome
        }

        if !declined.isEmpty {
            let names = declined.prefix(3).map { "\u{201C}\($0.lastPathComponent)\u{201D}" }.joined(separator: ", ")
            problems.append("Lightbench was not given access to \(names)\(declined.count > 3 ? " and more" : "")")
        }
        if let stoppedBy { problems.append(stoppedBy) }
        if outcome.added + outcome.alreadyIn > 0 { await showImported(folders: importedFolders, paths: importedPaths) }
        catalog.post(DropImportSummary.feedback(
            added: outcome.added, alreadyIn: outcome.alreadyIn, notAdded: outcome.notAdded,
            folderNames: importedFolders.map(\.lastPathComponent), problems: problems, warnings: warnings))
        return outcome
    }

    /// Shows the photos that were just added, selected: their folder's collection when they all came from one folder, All Photos
    /// otherwise. Changing the filter clears the selection, so the selection is set AFTER the grid has been re-read.
    private func showImported(folders: [URL], paths: Set<String>) async {
        if folders.count == 1, let folder = folders.first,
           let collection = catalog.collections.first(where: { $0.isFolder && $0.folderPath == folder.path }), let id = collection.id {
            catalog.selectedFilter = .collection(id)
        } else {
            catalog.selectedFilter = .allPhotos
        }
        await catalog.refresh()
        // Only photos the grid shows (an active rating / flag / search filter can hide some of them).
        catalog.setSelection(Set(catalog.displayedPhotos.filter { paths.contains($0.path) }.compactMap(\.id)))
    }

    /// The real folder panel (the default `chooseFolder`).
    nonisolated private static func runPanel(folder: URL, photoCount: Int) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.message = "\(AppInfo.name) needs access to the folder \u{201C}\(folder.lastPathComponent)\u{201D} to add "
            + "\(photoCount == 1 ? "this photo" : "these \(photoCount) photos") to your Library. Choose it to continue."
        panel.prompt = "Grant Access"
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

import AppKit
import Foundation

/// "Move Rejected to Trash…" and "Move to Trash…" (right-click menu, selection bar) in the Library. Owned by `CatalogModel` like `xmp`/`merge`, so the Scene-level Photo
/// menu, the right-click menu and the selection bar reach it; `TrashDialogModifier` presents the confirmation, progress and result. The decisions are
/// `TrashPlan` (what moves) and `TrashEngine` (the moves); this class is the flow around them.
///
/// Safety rules (tested): nothing happens without a destructive-role confirmation that states the scope; files go to the Trash only
/// (never deleted); the photo open in the Editor is never moved; the targets come from what the Library SHOWS (never the hidden part of the
/// library); everything that can change during a folder-access prompt — a rename, a photo load, a flag change, the open photo — is checked
/// AGAIN afterwards on fresh rows; a photo whose file did not reach the Trash keeps its Library row.
@MainActor
final class TrashModel: ObservableObject {
    enum Kind: Equatable {
        /// The photos flagged Rejected among those the Library is showing.
        case rejected
        /// The selected photos among those the Library is showing.
        case selected
    }

    struct Request: Equatable {
        let kind: Kind
        let photos: [Photo]
        /// What the Library was showing when asked (named in the confirmation).
        let scope: String
        /// Virtual copies that go WITH a targeted master (known when the request was made): named in the confirmation.
        var copiesWithMasters = 0
        /// The photo open in the Editor is one of the targets (known when the request was made): it is closed first, when the Library shows.
        var includesOpenPhoto = false
        /// Targeted virtual copies: only their edits and rows go; the shared image file stays.
        var copiesOnly: Int { photos.filter(\.isVirtualCopy).count }
    }

    /// What a run did, relayed to the window's feedback (a toast or an alert).
    struct Result: Equatable {
        var trashed = 0
        var companions = 0
        var companionsFailed = 0
        var failed: [TrashEngine.Failure] = []
        /// Photos that became the open one after the plan was made and were left alone.
        var lateSkippedOpen: [String] = []
        /// The run was stopped by something starting mid-way (the reason), and how many photos were left untouched.
        var stoppedBecause: String?
        var notAttempted = 0
        var skipped: [TrashPlan.Skipped] = []
        var noAccess = 0
        /// Names of drives that were not connected (their photos are part of `noAccess`).
        var awayDrives: [String] = []
        /// Photos that were no longer rejected when the run started (a flag changed while a prompt was up).
        var noLongerRejected = 0
        /// The files are in the Trash but the Library rows could not be removed.
        var catalogError: String?
    }

    @Published var pending: Request? { didSet { publishBusy() } }
    @Published private(set) var isWorking = false { didSet { publishBusy() } }
    /// The finished action's result, relayed to the window's one feedback inbox by `TrashDialogModifier`.
    @Published var feedback: Feedback?
    nonisolated static let feedbackTitle = "Move to Trash"
    /// A message written as a plain string is a refusal or an error (an alert); a finished run goes through `feedback(for:)`.
    var statusMessage: String? {
        get { feedback?.message }
        set { feedback = newValue.map { Feedback.error(Self.feedbackTitle, $0) } }
    }

    var isBusy: Bool { isWorking || pending != nil }
    /// The row this tool puts in the activity strip: today's progress text while it is working, else none (`ActivityItem`).
    var activityItem: ActivityItem? { isWorking ? .movingToTrash : nil }

    private weak var catalog: CatalogModel?
    private func publishBusy() { catalog?.trashBusy = isBusy }

    /// Set by `ContentView`: closes the Editor's photo when it is in `scope` (Library only) and returns the refusal text, or nil to go on.
    /// Called ONLY from `confirm`, after the confirmation and after every precondition passed.
    var closeEditorPhoto: @MainActor (EditorCloseForAction.Scope) -> String? = { _ in nil }

    private let folderAccess: SidecarFolderAccessing
    private let mover: TrashEngine.Mover

    init(folderAccess: SidecarFolderAccessing = SidecarFolderAccess(), mover: @escaping TrashEngine.Mover = TrashEngine.systemTrash) {
        self.folderAccess = folderAccess
        self.mover = mover
    }

    // MARK: - Request

    /// `shown`: the photos the Library is showing, in grid order (`displayedPhotos`) for `.rejected`, the selected visible ones for `.selected`.
    func request(_ kind: Kind, shown: [Photo], scope: String, providers: RenameProviders, catalog: CatalogModel) async {
        self.catalog = catalog
        guard !isBusy else { return }
        guard !catalog.isRenameInProgress else { statusMessage = CatalogModel.renameInProgressMessage; return }
        if let reason = providers.busyReason() { statusMessage = reason; return }
        let targets = Self.targets(kind, from: shown)
        guard !targets.isEmpty else {
            statusMessage = kind == .rejected ? "There are no rejected photos in what the Library is showing." : "Select at least one photo first."
            return
        }
        // Counted from the DATABASE (the plan's own source), not from the viewed list: a master seen from an album or Smart Collection has
        // copies the view does not show, and they leave with it.
        let copies: [Int64: [Photo]]
        do { copies = try await catalog.copiesByMaster() } catch {
            statusMessage = "Couldn't count the virtual copies that would go with these photos (\(error.localizedDescription)), so nothing was moved."
            return
        }
        guard !isBusy else { return } // something started while the copies were read
        var made = Request(kind: kind, photos: targets, scope: scope, copiesWithMasters: Self.copiesWithMasters(targets: targets, copiesByMaster: copies))
        made.includesOpenPhoto = EditorCloseForAction.isAffected(openPath: providers.openPhotoPath(), scope: .trash(paths: targets.map(\.path)))
        pending = made
    }

    func cancel() { pending = nil }

    // MARK: - Run

    /// Runs `request` (the value the dialog handed its button, not `pending`, which may already be cleared).
    func confirm(_ request: Request, providers: RenameProviders, catalog: CatalogModel) {
        self.catalog = catalog
        guard !isWorking else { return }
        // The photo open in the Editor is in the batch: close it first (its edits are flushed or the close is refused), so it moves with the
        // rest. Only when the run could really start (`refusal`); a refused close reports one error and moves NOTHING.
        if refusal(providers, catalog) == nil,
           let reason = closeEditorPhoto(.trash(paths: request.photos.map(\.path))) {
            pending = nil
            statusMessage = reason
            return
        }
        pending = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            await run(request, providers: providers, catalog: catalog)
        }
    }

    /// Whether anything that makes moving files unsafe is going on right now.
    private func refusal(_ providers: RenameProviders, _ catalog: CatalogModel) -> String? {
        if catalog.isRenameInProgress { return CatalogModel.renameInProgressMessage }
        return providers.busyReason()
    }

    private func run(_ request: Request, providers: RenameProviders, catalog: CatalogModel) async {
        if let reason = refusal(providers, catalog) { statusMessage = reason; return }

        // 1. Folder access: one prompt per distinct folder not yet granted (moving a file needs write access to its folder).
        var scopes: [String: URL] = [:]
        var awayDrives = Set<String>()
        let folders = XMPModel.distinctFolders(of: request.photos)
        for folder in folders {
            switch folderAccess.resolveOrRequest(
                for: folder, message: "Allow access to “\(folder.lastPathComponent)” so its photos can be moved to the Trash."
            ) {
            case .declined: continue
            case .failed(let error):
                // A drive that is not connected only skips ITS photos; anything else stops the run.
                guard let away = error as? SidecarFolderAccess.VolumeAwayError else { statusMessage = error.localizedDescription; return }
                awayDrives.insert(away.volumeName)
            case .granted(let granted):
                if granted.coversAccess(to: folder) { scopes[folder.standardizedFileURL.path] = granted }
            }
        }
        // 2. A modal prompt above pumps the run loop: re-check everything before touching a file.
        if let reason = refusal(providers, catalog) { statusMessage = reason; return }

        var result = Result()
        result.awayDrives = awayDrives.sorted()
        let fresh = await catalog.freshPhotos(ids: request.photos.compactMap(\.id))
        let stillTargets = Self.targets(request.kind, from: fresh)
        result.noLongerRejected = request.kind == .rejected ? fresh.count - stillTargets.count : 0
        let reachable = stillTargets.filter { scopes[XMPModel.folderPath(of: $0)] != nil }
        result.noAccess = stillTargets.count - reachable.count
        guard !reachable.isEmpty else { feedback = Self.feedback(for: result); return }

        let started = scopes.values.filter { $0.startAccessingSecurityScopedResource() }
        defer { started.forEach { $0.stopAccessingSecurityScopedResource() } }

        // 3. Plan. The photo open in the Editor is skipped here, and checked AGAIN right before each photo moves (`gate`).
        let allPaths = Array(await catalog.cataloguedPathOwners().keys)
        guard let copiesOfMasters = try? await catalog.copiesByMaster() else {
            statusMessage = "Couldn't read the virtual copies of these photos, so nothing was moved."
            return
        }
        let plan = await Task.detached { [openPath = providers.openPhotoPath()] in
            TrashPlan.make(photos: reachable, openPhotoPath: openPath, cataloguedPaths: allPaths, copiesOfMasters: copiesOfMasters)
        }.value
        if let reason = refusal(providers, catalog) { statusMessage = reason; return }
        result.skipped = plan.skipped
        guard !plan.isEmpty else { feedback = Self.feedback(for: result); return }

        // 4. Move, then drop the rows of exactly the photos whose file reached the Trash.
        let mover = self.mover
        let gate: @MainActor (TrashPlan.Item) -> TrashEngine.Gate = { item in
            if let reason = self.refusal(providers, catalog) { return .stop(reason) }
            if let open = providers.openPhotoPath(), TrashPlan.samePhoto(open, item.photoURL.path) { return .skipOpen }
            return .proceed
        }
        // Off the main actor: the moves block on the file system; only the gate hops back for its checks.
        let outcome = await Task.detached { await TrashEngine.apply(plan, mover: mover, gate: gate) }.value
        // Photos, not catalog rows (a duplicate row of the same file would otherwise count twice).
        result.trashed = plan.items.filter { outcome.trashedIDs.contains($0.photoID) }.count
        result.companions = outcome.companionsTrashed
        result.companionsFailed = outcome.companionsFailed
        result.failed = outcome.failures
        result.lateSkippedOpen = outcome.lateSkippedOpen
        result.stoppedBecause = outcome.stoppedBecause
        result.notAttempted = outcome.notAttempted
        if !outcome.trashedIDs.isEmpty {
            // A virtual copy trashed on its own leaves the shared file in place: its path must not drop the master's focus/thumbnail.
            let paths = plan.items.filter { !$0.isVersionOnly && outcome.trashedIDs.contains($0.photoID) }.map { $0.photoURL.path }
            do { try await catalog.removeTrashedPhotos(ids: outcome.trashedIDs, paths: paths, trashedURLs: outcome.trashedURLs, editFiles: outcome.editFilesTrashed) } catch { result.catalogError = error.localizedDescription }
        }
        feedback = Self.feedback(for: result)
    }

    // MARK: - Pure helpers (testable)

    /// Copies of a targeted master that are not themselves targeted: they leave with the master's file.
    nonisolated static func copiesWithMasters(targets: [Photo], copiesByMaster: [Int64: [Photo]]) -> Int {
        let targetIDs = Set(targets.compactMap(\.id))
        return Set(targets.filter { !$0.isVirtualCopy }.compactMap(\.id)).reduce(0) { total, masterID in
            total + (copiesByMaster[masterID] ?? []).filter { $0.id.map { !targetIDs.contains($0) } ?? false }.count
        }
    }

    nonisolated static func targets(_ kind: Kind, from photos: [Photo]) -> [Photo] {
        switch kind {
        case .rejected: return photos.filter { $0.flagStatus == .rejected }
        case .selected: return photos
        }
    }

    nonisolated static func confirmationTitle(_ request: Request) -> String {
        let n = request.photos.count
        return "Move \(n) \(n == 1 ? "photo" : "photos") to the Trash?"
    }

    nonisolated static func confirmationMessage(_ request: Request) -> String {
        let n = request.photos.count
        let what: String
        switch request.kind {
        case .rejected: what = "the \(n) rejected \(n == 1 ? "photo" : "photos") in \(request.scope) that the Library is showing (its filters and search apply)"
        case .selected: what = "the \(n) selected \(n == 1 ? "photo" : "photos") in \(request.scope)"
        }
        var copies = ""
        if request.copiesWithMasters > 0 {
            let c = request.copiesWithMasters
            copies += "\(c) virtual cop\(c == 1 ? "y" : "ies") of these photos \(c == 1 ? "goes" : "go") with them (the file they share is moved). "
        }
        if request.copiesOnly > 0 {
            let c = request.copiesOnly
            copies += "\(c) selected virtual cop\(c == 1 ? "y is" : "ies are") removed on their own: only their edits go, the image file stays. "
        }
        return "Moves \(what) to the Trash, with each photo's edit file and XMP sidecar. " + copies
            + "A shared .xmp (same name as a RAW or JPEG that stays) is kept. "
            + (request.includesOpenPhoto
                ? "The photo open in the Editor is one of them: it is closed first (its edits are saved), then moved with the rest.\n\n"
                : "The photo open in the Editor is skipped.\n\n")
            + "Nothing is permanently deleted. The photos are removed from the Library, and their ratings, labels, keywords, collections and face data go with them. "
            + "To bring one back: in the Finder's Trash, select it together with its edit file and XMP sidecar and choose Put Back, then press Restore in Photo ▸ Recently Deleted to get its ratings, keywords, collections and info back. "
            + "Lightbench never takes a file out of the Trash itself."
    }

    /// A finished run. Everything the user chose that did not reach the Trash (skipped, failed, left untouched by a stop, folder without access,
    /// no longer rejected) or a follow-up that failed (companions, the Library update) makes it an alert; only a fully moved run is a toast.
    nonisolated static func feedback(for r: Result) -> Feedback {
        let notWritten = r.skipped.count + r.lateSkippedOpen.count + r.notAttempted + (r.stoppedBecause == nil ? 0 : 1)
            + r.noLongerRejected + r.noAccess + r.failed.count + r.companionsFailed + (r.catalogError == nil ? 0 : 1)
        return Feedback(kind: FeedbackClassifier.batch(written: r.trashed, notWritten: notWritten), title: feedbackTitle, message: summary(r))
    }

    nonisolated static func summary(_ r: Result) -> String {
        func photos(_ n: Int) -> String { "\(n) photo" + (n == 1 ? "" : "s") }
        var parts: [String] = []
        if r.trashed > 0 {
            var text = "Moved \(photos(r.trashed)) to the Trash"
            if r.companions > 0 { text += " with \(r.companions) edit / XMP file" + (r.companions == 1 ? "" : "s") }
            parts.append(text)
        } else {
            parts.append("Nothing was moved to the Trash")
        }
        let open = r.skipped.filter { $0.reason == .openInEditor }.map(\.name) + r.lateSkippedOpen
        if !open.isEmpty { parts.append("skipped \(open.joined(separator: ", ")) because it is open in the Editor") }
        let missing = r.skipped.filter { $0.reason == .missingOnDisk }
        if !missing.isEmpty { parts.append("\(photos(missing.count)) skipped because the file is not on disk (use Remove from Library instead)") }
        let notFiles = r.skipped.filter { $0.reason == .notAFile }
        if !notFiles.isEmpty { parts.append("\(photos(notFiles.count)) skipped because they are folders or other non-files (use Remove from Library instead)") }
        if let stopped = r.stoppedBecause { parts.append("stopped early (\(stopped)) with \(photos(r.notAttempted)) left untouched") }
        if r.noLongerRejected > 0 { parts.append("\(photos(r.noLongerRejected)) skipped because they are no longer rejected") }
        if r.noAccess > 0 { parts.append("\(photos(r.noAccess)) skipped (folder access not granted)") }
        if !r.awayDrives.isEmpty { parts.append("drive not connected: " + r.awayDrives.joined(separator: ", ")) }
        if !r.failed.isEmpty { parts.append("\(photos(r.failed.count)) could not be moved and stay in the Library (\(r.failed.first?.message ?? "unknown error"))") }
        if r.companionsFailed > 0 { parts.append("\(r.companionsFailed) edit / XMP file\(r.companionsFailed == 1 ? "" : "s") could not be moved") }
        if let error = r.catalogError { parts.append("the files are in the Trash but the Library could not be updated (\(error)), so the photos stay in the Library and show as missing; choose Put Back in the Finder to return them") }
        return parts.joined(separator: "; ") + "."
    }
}

import Foundation

/// The pure rules around "Relocate Folder…" that are not the plan itself: the owner check the plan is given, the "missing" mark rule, the
/// watched-folder rewrite, the sheet's text and the result notice. No disk, UI or database access (the model supplies those).
enum RelocateFolderRules {
    static let feedbackTitle = "Relocate Folder"

    /// The folder panel's one-line message: the folder's NAME only. The old full path used to be in it, and a deep path stretched the panel past
    /// the screen edge (Choose half off-screen: the on-screen check recorded as a finding in IMPROVEMENTS.md D115); the panel already opens at the old folder's parent.
    static func panelMessage(oldFolder: URL) -> String {
        "Choose the new location of \u{201C}\(oldFolder.lastPathComponent)\u{201D}. Your files are not moved."
    }

    // MARK: - Owner check

    /// The closure `FolderRelocationPlan.make` takes as `isOwnedByOtherMaster`: true when a MASTER row outside the old root already holds the
    /// path, compared ASCII-case-insensitively (SQLite NOCASE), exactly like `CatalogDatabase.relocateFolder`'s transaction. Only rows actually
    /// UNDER the old root are excluded (they are the rows being moved); every other master, whatever its spelling, counts. Pass MASTER paths only.
    /// Note: this treats EVERY row under the old root as a non-owner, while `CatalogDatabase.relocateFolder` excludes only the rows that actually move.
    /// They can disagree only for ASCII-case-fold-equal or nested roots, and then the transaction refuses the write (`destinationTaken`), never
    /// writes a wrong one.
    static func ownerCheck(masterPaths: [String], oldRoot rawOldRoot: String) -> (String) -> Bool {
        let prefix = FolderRelocationPlan.trimmedRoot(rawOldRoot) + "/"
        let owned = Set(masterPaths.filter { !$0.hasPrefix(prefix) }.map(FolderRelocationPlan.asciiFolded))
        return { owned.contains(FolderRelocationPlan.asciiFolded($0)) }
    }

    /// True when `path` is `root` or lies below it (trailing slashes of `root` ignored; stored spelling, no case folding).
    static func isUnder(_ path: String, root rawRoot: String) -> Bool {
        let root = FolderRelocationPlan.trimmedRoot(rawRoot)
        return path == root || path.hasPrefix(root + "/")
    }

    /// The Editor-photo refusal test: like `isUnder` but ASCII-case-insensitive and canonical-equivalence tolerant, because a refusal that misses on a
    /// spelling difference would let the open photo's save write to the old path (the safe direction is to refuse more).
    static func openPhotoIsUnder(_ path: String, root: String) -> Bool {
        isUnder(FolderRelocationPlan.asciiFolded(path), root: FolderRelocationPlan.asciiFolded(root))
    }

    // MARK: - Missing mark

    /// A folder is "missing" only when its path does not exist while its drive IS connected. An unplugged drive is offline, not missing: its
    /// folders must not invite a relocation.
    static func isMissing(folderExists: Bool, volumeMounted: Bool) -> Bool { !folderExists && volumeMounted }

    /// The folder paths among `candidates` that are missing. `volumeMounted` is asked first, so a folder on an away drive is never statted.
    static func missingFolderPaths(
        _ candidates: [String], volumeMounted: (String) -> Bool, folderExists: (String) -> Bool
    ) -> Set<String> {
        Set(candidates.filter { path in
            guard volumeMounted(path) else { return false }
            return isMissing(folderExists: folderExists(path), volumeMounted: true)
        })
    }

    static let missingMarkLabel = "Folder not found"
    static let missingMarkHelp = "This folder is not at its saved location. Right-click > Relocate Folder… to point it at the new location."
    static let menuTitle = "Relocate Folder…"

    // MARK: - Watched folders

    /// `paths` with every entry at or under `oldRoot` moved to the same place under `newRoot`; others untouched, order kept.
    static func rewrittenWatchedPaths(_ paths: [String], oldRoot rawOld: String, newRoot rawNew: String) -> [String] {
        let oldRoot = FolderRelocationPlan.trimmedRoot(rawOld)
        let newRoot = FolderRelocationPlan.trimmedRoot(rawNew)
        return paths.map { path in
            if path == oldRoot { return newRoot }
            if path.hasPrefix(oldRoot + "/") { return newRoot + "/" + path.dropFirst(oldRoot.count + 1) }
            return path
        }
    }

    // MARK: - Messages

    /// Every one of these means NOTHING was changed and the plan should be rebuilt (open "Relocate Folder…" again).
    static func message(for error: FolderRelocationWriteError) -> String {
        let retry = " Nothing was changed; choose Relocate Folder… again to rebuild the preview."
        switch error {
        case .nothingToApply:
            return "No photo can be repointed, or a folder collision blocks the change. Nothing was changed."
        case .photoChanged:
            return "A photo changed in the Library while the preview was open." + retry
        case .destinationTaken(let path):
            return "Another photo in the Library already uses \u{201C}\(path)\u{201D}." + retry
        case .collectionChanged:
            return "A folder in the sidebar changed while the preview was open." + retry
        case .collectionPathTaken(let path):
            return "The Library already has a folder at \u{201C}\(path)\u{201D}." + retry
        case .unplannedFolderCollection:
            return "A folder was added under the old location while the preview was open." + retry
        case .pendingEditKeyTaken, .snapshotKeyTaken:
            return "Saved offline-edit data already exists for one of the new locations." + retry
        }
    }

    static func message(for refusal: FolderRelocationRefusal) -> String {
        switch refusal {
        case .invalidOldRoot: return "This folder has no valid saved location, so it cannot be relocated."
        case .invalidNewRoot: return "Choose a folder other than the disk's top level."
        case .sameFolder: return "That is the folder's current saved location. Choose where it is now."
        case .newInsideOld: return "The chosen folder is inside the old location. Choose where the whole folder is now."
        case .oldInsideNew: return "The old location is inside the chosen folder. Choose the folder itself, not a parent of it."
        }
    }

    // MARK: - Preview (the sheet's numbers)

    /// What the preview sheet shows. Built once from the plan; `stillMissingNoSize` is the part of `plan.stillMissing` with no recorded size.
    struct Preview: Equatable, Sendable {
        var collectionID: Int64
        var plan: FolderRelocationPlan
        var stillMissingNoSize: Int

        var stillMissingElsewhere: Int { plan.stillMissing.count - stillMissingNoSize }
        var canApply: Bool { plan.canApply }
    }

    static let filesNote = "Your files are not moved or changed; only the catalog is updated. To undo, relocate the folder back after moving the files back (a folder taken out of its parent stays top-level)."
    static let identityNote = "A photo counts as found when a file of the same size is at the same place under the new folder. The files themselves are not compared, so a different file of the same size would be accepted."

    /// The count lines of the sheet, in order, omitting zero lines except "found".
    static func countLines(_ preview: Preview) -> [String] {
        let plan = preview.plan
        func photos(_ n: Int) -> String { "\(n) photo\(n == 1 ? "" : "s")" }
        var lines = ["\(photos(plan.moves.count)) found at the new location and will be repointed"]
        if plan.copiesFollowing > 0 {
            lines.append("\(plan.copiesFollowing) virtual cop\(plan.copiesFollowing == 1 ? "y" : "ies") will follow")
        }
        if preview.stillMissingElsewhere > 0 {
            lines.append("\(photos(preview.stillMissingElsewhere)) still missing (no file of the same size at the new location); they stay as they are")
        }
        if preview.stillMissingNoSize > 0 {
            lines.append("\(photos(preview.stillMissingNoSize)) can't be matched (no recorded size); they stay as they are")
        }
        if !plan.collides.isEmpty {
            lines.append("\(photos(plan.collides.count)) collide with a photo already in the Library at the new path; they stay as they are")
        }
        if plan.ignoredOutsideRoot > 0 {
            lines.append("\(photos(plan.ignoredOutsideRoot)) outside the old folder are ignored")
        }
        return lines
    }

    /// Why Relocate is disabled, or nil.
    static func blockedReason(_ preview: Preview) -> String? {
        if !preview.plan.collectionCollisions.isEmpty {
            return "The Library already has a folder at \(preview.plan.collectionCollisions.joined(separator: ", ")). Merging folders isn't supported."
        }
        if preview.plan.moves.isEmpty { return "No photo was found at the new location, so there is nothing to relocate." }
        return nil
    }

    // MARK: - Result notice

    /// A finished relocation. Always a `.notice` (an alert): the user must read what was and was not repointed.
    static func notice(newRoot: String, plan: FolderRelocationPlan, result: FolderRelocationResult) -> Feedback {
        func photos(_ n: Int) -> String { "\(n) photo\(n == 1 ? "" : "s")" }
        var parts = ["Repointed \(photos(result.movedMasters)) to \u{201C}\(newRoot)\u{201D}"]
        if result.copiesFollowed > 0 { parts.append("\(result.copiesFollowed) virtual cop\(result.copiesFollowed == 1 ? "y" : "ies") followed") }
        if !plan.stillMissing.isEmpty { parts.append("\(photos(plan.stillMissing.count)) still missing, left as they were") }
        if !plan.collides.isEmpty { parts.append("\(photos(plan.collides.count)) collided with photos already in the Library, left as they were") }
        return Feedback.notice(feedbackTitle, parts.joined(separator: "; ") + ". Your files were not moved or changed.")
    }
}

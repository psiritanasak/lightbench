import Foundation

/// When Move to Trash and Relocate Folder may close the photo the Editor still holds (the sibling of `EditorCloseForRename`, same idea: the
/// action refuses while the Editor holds an affected photo, so `closePhoto()` lets go of it first). Pure; `ContentView` supplies the facts.
/// The caller (the model) calls the close hook ONLY after its own precondition checks passed, so the action could really start: closing and
/// then being refused for another reason would leave the Editor empty for nothing. Every rule of the action itself (the open-photo skip in
/// `TrashPlan` / `TrashEngine`, the open-photo refusal in `RelocateFolderModel`) stays in force for a photo that is NOT closed.
enum EditorCloseForAction {
    /// What the action is about to touch.
    enum Scope: Equatable {
        /// Move to Trash: the photos the run will move.
        case trash(paths: [String])
        /// Relocate Folder: every photo under the old root.
        case folder(oldRoot: String)
    }

    /// Library only (Cull never; the Editor view neither), and only when the open photo is part of the scope.
    static func shouldClose(showLibrary: Bool, cullActive: Bool, openPath: String?, scope: Scope) -> Bool {
        guard showLibrary, !cullActive, let openPath else { return false }
        switch scope {
        case .trash(let paths):
            return paths.contains { TrashPlan.samePhoto($0, openPath) }
        case .folder(let oldRoot):
            return RelocateFolderRules.openPhotoIsUnder(openPath, root: oldRoot)
        }
    }

    /// Whether the open photo is in the scope at all (what the Trash confirmation announces), whatever view is showing.
    static func isAffected(openPath: String?, scope: Scope) -> Bool {
        shouldClose(showLibrary: true, cullActive: false, openPath: openPath, scope: scope)
    }
}

import Foundation

/// D41: when Rename / Undo Rename may close the photo the Editor still holds. Pure, so the rule is testable; `ContentView` supplies the facts.
enum EditorCloseForRename {
    /// - `batchPaths`: the files the batch will move (selected photos; for an undo the log's old and new paths).
    /// - `canStart`: the rename would really start (not already working, no sheet up, not empty, no busy reason): closing the photo and THEN
    ///   being refused for another reason would leave the Editor empty for nothing.
    static func shouldClose(showLibrary: Bool, cullActive: Bool, openPath: String?, batchPaths: [String], canStart: Bool) -> Bool {
        guard showLibrary, !cullActive, canStart, let openPath else { return false }
        return batchPaths.contains { RenamePlan.isSamePath($0, openPath) }
    }
}

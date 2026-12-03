import Foundation

/// Whether the open photo's edits are reaching their sidecar file. Published by `ImageDocumentModel.sidecarSaveStatus`; anything
/// other than `.ok` means the edits on screen live only in memory. Unlike the once-per-load alert, this stays until the problem is
/// gone.
enum SidecarSaveStatus: Equatable {
    case ok
    /// D81: the photo already has an edit file this Editor session did not load (written behind its back).
    case refusedNotLoaded
    /// D81: the photo's edit file exists but cannot be read, so it is never overwritten.
    case refusedUnreadable
    /// The photo was opened while edits made offline were still waiting in the spool and could not be applied automatically (the edit file
    /// changed meanwhile, or the folder needs reconnecting). New edits stay in memory so neither set is lost.
    case refusedQueuedEdits
    /// The user cancelled the folder-access panel this session.
    case folderDeclined
    /// The write itself failed (the message is the system's reason).
    case writeFailed(String)
    /// Smart Preview session: the original is offline, so the edits wait in the spool (`PendingEditStore`) and reach the edit file
    /// when the original is back. Not a failure, but not saved beside the photo yet either. `edits` = undo steps made since opening.
    case waitingForOriginal(edits: Int)
}

/// What the Editor bar shows for a `SidecarSaveStatus`: the chip's title, its tooltip and the one action it offers. Pure.
struct SidecarSaveStatusPresentation: Equatable {
    enum Action: Equatable {
        case reload, showInFinder, grantAccess, tryAgain
        /// Smart Preview: ask again whether the original is back.
        case checkOriginal

        /// Reload throws away the edits made since the photo was opened, so it is confirmed first.
        var discardsEdits: Bool { self == .reload }
    }

    let title: String
    let help: String
    let action: Action
    let actionTitle: String

    /// nil when there is nothing to show (`.ok`).
    static func make(for status: SidecarSaveStatus, sidecarFileName: String) -> SidecarSaveStatusPresentation? {
        let title = "Edits not saved"
        switch status {
        case .waitingForOriginal(let edits):
            let count = max(1, edits)
            return SidecarSaveStatusPresentation(
                title: "\(count) edit\(count == 1 ? "" : "s") waiting for the original",
                help: "The original is offline, so your edits are kept in a safe place and will be saved to \(sidecarFileName) when it is reconnected. "
                    + "They are written to that safe place a moment after each change.",
                action: .checkOriginal, actionTitle: "Check Again")
        case .ok:
            return nil
        case .refusedNotLoaded:
            return SidecarSaveStatusPresentation(
                title: title,
                help: "\(sidecarFileName) changed on disk after this photo was opened, so it was left untouched. "
                    + "Reload to bring in the saved edits (edits made since opening are discarded).",
                action: .reload, actionTitle: "Reload")
        case .refusedQueuedEdits:
            return SidecarSaveStatusPresentation(
                title: title,
                help: "Edits made while this photo's original was offline are still waiting to be saved, and could not be applied automatically "
                    + "(\(sidecarFileName) changed meanwhile, or its folder needs reconnecting). Your new edits are not being saved so that neither "
                    + "set is lost. Resolve the waiting edits, then reload.",
                action: .reload, actionTitle: "Reload")
        case .refusedUnreadable:
            return SidecarSaveStatusPresentation(
                title: title,
                help: "\(sidecarFileName) can't be read, so it was left untouched and your edits are not being saved. "
                    + "Fix or remove it, then reopen the photo.",
                action: .showInFinder, actionTitle: "Show in Finder")
        case .folderDeclined:
            return SidecarSaveStatusPresentation(
                title: title,
                help: "You declined access to this photo's folder, so edits to this photo aren't being saved (any you make stay in memory only). "
                    + "Grant access to the folder to save them.",
                action: .grantAccess, actionTitle: "Grant Access…")
        case .writeFailed(let reason):
            return SidecarSaveStatusPresentation(
                title: title,
                help: "Saving \(sidecarFileName) failed (\(reason)). Your edits are only kept in memory until it succeeds.",
                action: .tryAgain, actionTitle: "Try Again")
        }
    }
}

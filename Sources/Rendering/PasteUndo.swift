import Foundation

/// What a batch Paste Settings run changed, kept IN MEMORY so "Undo Paste" can put the targets' edit files back. One level only; never
/// persisted (a relaunch forgets it). The open photo is NOT part of it: it has its own History step.
struct PasteUndoSnapshot: Equatable {
    /// One batch target whose edit file the paste actually wrote.
    struct Entry: Equatable {
        let editKey: String
        let path: String
        let versionKey: String?
        /// The edit file as it was just BEFORE the paste (`.missing` or `.decoded`; an `.undecodable` file is never overwritten, so never recorded).
        let prior: SidecarStore.ReadResult
        /// The raw bytes of that prior file (set when `prior` is `.decoded`), written back verbatim by Undo so nothing is lost to a re-encode.
        var priorData: Data? = nil
        /// The exact state the paste wrote.
        let written: EditState
    }

    var entries: [Entry]
    let date: Date
}

/// The per-target decision of "Undo Paste". Pure, so every case is testable without a disk.
enum PasteUndoPlan {
    enum Decision: Equatable {
        /// The file still holds what the paste wrote: write the prior state back.
        case restore(EditState)
        /// The file differs from what the paste wrote (edited since, replaced, or gone): never clobbered.
        case skipChangedSince
        /// The file cannot be read now (or the prior state was not restorable): never written.
        case skipUnreadable
    }

    static func decide(_ entry: PasteUndoSnapshot.Entry, currentRead: SidecarStore.ReadResult) -> Decision {
        switch currentRead {
        case .undecodable:
            return .skipUnreadable
        case .missing:
            return .skipChangedSince
        case .decoded(let current):
            guard current == entry.written else { return .skipChangedSince }
            switch entry.prior {
            case .decoded(let prior): return .restore(prior)
            case .missing:
                // No edit file before: no file is deleted (a sidecar is user data); the photo goes back to the untouched look, the way
                // `ImageDocumentModel.revertToOriginal` does (identity, `rawDecoderVersionPin` carried over).
                var identity = EditState()
                identity.rawDecoderVersionPin = entry.written.rawDecoderVersionPin
                return .restore(identity)
            case .undecodable: return .skipUnreadable
            }
        }
    }
}

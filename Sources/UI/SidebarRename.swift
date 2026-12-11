import Foundation

/// What the sidebar is editing in place: a new (draft) row under a section header, or the name of an existing row.
enum SidebarEdit: Hashable {
    case newCollection, newSmart
    case renameCollection(Int64), renameSmart(Int64)

    var isNew: Bool { self == .newCollection || self == .newSmart }
}

/// What to do with the text typed into a sidebar row. Pure: no SwiftUI, no database.
enum SidebarRenameVerdict: Equatable {
    case commit(String)
    /// Leave things as they were: a rename goes back to the old name, a draft row disappears. No write.
    case cancel
    /// Keep the field open and show this message.
    case invalid(String)
}

enum SidebarRename {
    /// False for a rename of a row that no longer exists (deleted while a queued request waited); a new draft always can start.
    static func targetExists(_ edit: SidebarEdit, collectionIDs: Set<Int64>, smartIDs: Set<Int64>) -> Bool {
        switch edit {
        case .newCollection, .newSmart: return true
        case .renameCollection(let id): return collectionIDs.contains(id)
        case .renameSmart(let id): return smartIDs.contains(id)
        }
    }

    /// Decides the fate of `text`. The name is cleaned with `KeywordName.normalize` (both kinds). Empty after cleaning, or equal to
    /// `original`: `.cancel`. A change of letter case only is a real rename. A name whose `KeywordName.key` matches one of
    /// `otherNames` (names of the SAME kind, the row being renamed excluded; folders are a separate namespace and never passed in) is
    /// `.invalid`. Only the UI enforces this for plain collections: the database stays permissive and existing duplicates keep working.
    static func verdict(_ edit: SidebarEdit, text: String, original: String, otherNames: [String]) -> SidebarRenameVerdict {
        guard let name = KeywordName.normalize(text) else { return .cancel }
        if !edit.isNew, name == original { return .cancel }
        let key = KeywordName.key(for: name)
        if otherNames.contains(where: { KeywordName.key(for: $0) == key }) {
            return .invalid("A \(edit.kindName) named \u{201C}\(name)\u{201D} already exists.")
        }
        return .commit(name)
    }
}

private extension SidebarEdit {
    var kindName: String {
        switch self {
        case .newCollection, .renameCollection: return "collection"
        case .newSmart, .renameSmart: return "smart collection"
        }
    }
}

/// A request to start a sidebar edit that arrives while another edit's commit is still writing (the draft's focus loss commits it the moment
/// the user right-clicks a row, so the context menu's "Rename" lands inside that write). The request is remembered, not dropped, and runs when the
/// commit ends; only the latest request is kept. Pure.
struct SidebarEditQueue: Equatable {
    private(set) var queued: SidebarEdit?

    /// The edit to start now, or nil when it was queued behind a commit in flight.
    mutating func request(_ edit: SidebarEdit, commitInFlight: Bool) -> SidebarEdit? {
        if commitInFlight { queued = edit; return nil }
        queued = nil
        return edit
    }

    /// Called when a commit ends: the queued edit, once.
    mutating func release() -> SidebarEdit? {
        defer { queued = nil }
        return queued
    }
}

import Foundation

// MARK: - Inline Title / Caption editing (pure rules)

/// When the info panel's Title and Caption fields may be used, and what a draft in one of them does. Pure, so the rules that keep a
/// typed draft on the photo it was typed for are tested without a view. Writes go through `CatalogModel.setInfo`, the same call the Info
/// sheet uses (one field at a time; a virtual copy edits its master's info).
/// The gate is the enum's own `isEnabled(context:isShown:)` (the rating / flag / label gate): the text fields use it too.
extension LibraryInfoPanelEditing {
    /// The fields the panel edits.
    static let fields: [InfoText.Field] = [.title, .caption]

    static func infoFields(_ field: InfoText.Field) -> InfoFields {
        switch field {
        case .title: return .title
        case .caption: return .caption
        case .creator: return .creator
        case .copyright: return .copyright
        }
    }

    /// The `PhotoInfo` + field set to hand to `CatalogModel.setInfo`: ONLY `field` is set, so a title edit never rewrites a caption.
    static func change(field: InfoText.Field, value: String) -> (info: PhotoInfo, fields: InfoFields) {
        var info = PhotoInfo()
        switch field {
        case .title: info.title = value
        case .caption: info.caption = value
        case .creator: info.creator = value
        case .copyright: info.copyright = value
        }
        return (info, infoFields(field))
    }

    /// A draft in progress. It belongs to ONE photo (`photoKey` = its `editKey`) and ONE field, for its whole life: the view that owns it
    /// is rebuilt per photo, and the write goes to the photo the draft was created for, never to whatever is focused later.
    struct Draft: Equatable {
        let photoKey: String
        let field: InfoText.Field
        /// The stored value when typing began; a draft equal to it is not an edit (so it never rewrites a value that changed elsewhere).
        let baseline: String
        private(set) var text: String

        init(photoKey: String, field: InfoText.Field, baseline: String) {
            self.photoKey = photoKey; self.field = field; self.baseline = baseline; text = baseline
        }

        mutating func edit(_ newText: String) { text = newText }
        mutating func revert() { text = baseline }
        var isEdited: Bool { text != baseline }

        /// The normalized text to write (`InfoText.normalize`, the sheet's rule), or nil when there is nothing to write: not edited, or
        /// the normalized text already equals the stored value (`stored` = the value NOW, which may differ from `baseline`).
        func valueToWrite(stored: String) -> String? {
            guard isEdited else { return nil }
            let value = InfoText.normalize(text, field: field)
            return value == stored ? nil : value
        }
    }

    /// What happens to a draft when its photo stops being the panel's focused photo, the panel goes away, or the fields are turned off
    /// (a sheet or tool took over): an edited draft is COMMITTED to ITS OWN photo (typed text is never dropped just because a sheet
    /// opened); it is discarded only when it was not edited or its photo is no longer in the catalog (the write is not possible).
    /// Never retargeted.
    enum LeaveOutcome: Equatable { case commit, discard }

    static func leaveOutcome(draft: Draft?, photoExists: Bool) -> LeaveOutcome {
        guard let draft, draft.isEdited, photoExists else { return .discard }
        return .commit
    }

    /// Whether `draft` still belongs to the photo the panel shows. A draft for any other photo is never displayed or written from there.
    static func draftApplies(_ draft: Draft?, toPhotoKey key: String?) -> Bool {
        guard let draft, let key else { return false }
        return draft.photoKey == key
    }
}

extension CatalogModel {
    /// The selected photos the grid shows: what the panel's multi-selection summary (read-only) and its sheet buttons use.
    @MainActor
    var visibleSelectionForInfoPanel: [Photo] { selectedPhotosInDisplayedGrid }
}

// MARK: - Multi-selection summary

/// What the info panel shows when 2+ photos are selected and no single cell is focused: a value only where every photo agrees.
struct LibraryInfoSelectionSummary: Equatable {
    enum Agreement<Value: Equatable>: Equatable {
        case same(Value)
        case mixed
    }

    var count: Int
    var rating: Agreement<Int>
    var flag: Agreement<FlagStatus>
    var label: Agreement<ColorLabel>
    /// The keywords EVERY selected photo carries (sorted), and whether any photo carries others ("and others").
    struct Keywords: Equatable {
        var shared: [String]
        var hasOthers: Bool
    }
    var keywords: Keywords

    /// Nil under 2 photos. `keywordNames` returns one photo's keyword names (a virtual copy's own).
    static func make(photos: [Photo], keywordNames: (Photo) -> [String]) -> LibraryInfoSelectionSummary? {
        guard photos.count >= 2 else { return nil }
        func agree<V: Equatable>(_ values: [V]) -> Agreement<V> {
            guard let first = values.first else { return .mixed }
            return values.allSatisfy { $0 == first } ? .same(first) : .mixed
        }
        let keywordSets = photos.map { Set(keywordNames($0)) }
        let common = keywordSets.dropFirst().reduce(keywordSets.first ?? []) { $0.intersection($1) }
        let keywords = Keywords(shared: common.sorted(), hasOthers: keywordSets.contains { $0 != common })
        return LibraryInfoSelectionSummary(
            count: photos.count,
            rating: agree(photos.map { min(max($0.rating, 0), 5) }),
            flag: agree(photos.map(\.flagStatus)),
            label: agree(photos.map(\.colorLabel)),
            keywords: keywords)
    }

    /// "a, b" / "a, b and others" / "None" / "Mixed" (nothing in common but some photo has keywords).
    static func keywordsText(_ k: Keywords) -> String {
        switch (k.shared.isEmpty, k.hasOthers) {
        case (true, false): return "None"
        case (true, true): return "Mixed"
        case (false, false): return k.shared.joined(separator: ", ")
        case (false, true): return k.shared.joined(separator: ", ") + " and others"
        }
    }

    /// Which body the panel draws: a summary whenever 2+ visible photos are selected (whatever has focus); otherwise the focused photo;
    /// otherwise the hint.
    enum Mode: Equatable { case photo, summary, empty }

    static func mode(hasFocusedPhoto: Bool, visibleSelectedCount: Int) -> Mode {
        if visibleSelectedCount >= 2 { return .summary }
        return hasFocusedPhoto ? .photo : .empty
    }
}

/// Bookkeeping for the info panel's text-field views, which are rebuilt per photo (so an old instance can disappear AFTER a new one
/// appeared and took focus). Every instance has its own token: focus is a set of tokens, and a registration is removed only by the token
/// that made it, so a disappearing old instance can never clear what a newer one set.
struct InfoPanelFieldRegistry {
    private(set) var focusedTokens: Set<UUID> = []
    private var flushes: [String: (token: UUID, flush: () -> Void)] = [:]

    var anyFocused: Bool { !focusedTokens.isEmpty }

    mutating func setFocused(_ focused: Bool, token: UUID) {
        if focused { focusedTokens.insert(token) } else { focusedTokens.remove(token) }
    }

    mutating func register(editKey: String, token: UUID, flush: @escaping () -> Void) {
        flushes[editKey] = (token, flush)
    }

    /// Removes the registration only when `token` still owns it.
    mutating func unregister(editKey: String, token: UUID) {
        if flushes[editKey]?.token == token { flushes[editKey] = nil }
    }

    func isRegistered(editKey: String) -> Bool { flushes[editKey] != nil }

    func flushAll() { for entry in flushes.values { entry.flush() } }
}

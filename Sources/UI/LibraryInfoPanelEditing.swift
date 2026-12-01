import Foundation

// MARK: - Inline Title / Caption editing (pure rules)

/// When the info panel's Title and Caption fields may be used, and what a draft in one of them does. Pure, so the rules that keep a
/// typed draft on the photo it was typed for are tested without a view. Writes go through `CatalogModel.setInfo`, the same call the Info
/// sheet uses (one field at a time; a virtual copy edits its master's info).
enum LibraryInfoPanelEditing {
    /// The fields the panel edits.
    static let fields: [InfoText.Field] = [.title, .caption]

    /// The rating controls' gate (`PhotoActionMenu.isEnabled(.ratingMenu…)`: Library mode, no Library sheet, no running tool, no Trash)
    /// plus the Editor popover rule, and the photo must be one the grid shows.
    static func isEnabled(context: PhotoActionContext, isShown: Bool) -> Bool {
        isShown && context.mode == .library && !context.editorPopoverOpen && !context.sheetUp
            && !context.otherSheetIsPresented && !context.trashBusy
    }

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

    /// What happens to a draft when its photo stops being the panel's focused photo (or the panel goes away): committed to ITS OWN photo
    /// when the fields are still usable, discarded when they are not (a sheet or tool took over). Never retargeted.
    enum LeaveOutcome: Equatable { case commit, discard }

    static func leaveOutcome(draft: Draft?, enabled: Bool) -> LeaveOutcome {
        guard let draft, draft.isEdited, enabled else { return .discard }
        return .commit
    }

    /// Whether `draft` still belongs to the photo the panel shows. A draft for any other photo is never displayed or written from there.
    static func draftApplies(_ draft: Draft?, toPhotoKey key: String?) -> Bool {
        guard let draft, let key else { return false }
        return draft.photoKey == key
    }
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
    /// The shared keyword names, sorted, when every photo carries exactly the same set.
    var keywords: Agreement<[String]>

    /// Nil under 2 photos. `keywordNames` returns one photo's keyword names (a virtual copy's own).
    static func make(photos: [Photo], keywordNames: (Photo) -> [String]) -> LibraryInfoSelectionSummary? {
        guard photos.count >= 2 else { return nil }
        func agree<V: Equatable>(_ values: [V]) -> Agreement<V> {
            guard let first = values.first else { return .mixed }
            return values.allSatisfy { $0 == first } ? .same(first) : .mixed
        }
        let keywordSets = photos.map { Set(keywordNames($0)) }
        let keywords: Agreement<[String]>
        if let first = keywordSets.first, keywordSets.allSatisfy({ $0 == first }) {
            keywords = .same(first.sorted())
        } else {
            keywords = .mixed
        }
        return LibraryInfoSelectionSummary(
            count: photos.count,
            rating: agree(photos.map { min(max($0.rating, 0), 5) }),
            flag: agree(photos.map(\.flagStatus)),
            label: agree(photos.map(\.colorLabel)),
            keywords: keywords)
    }

    /// Which body the panel draws: the focused photo wins; otherwise a summary for 2+ visible selected photos; otherwise the hint.
    enum Mode: Equatable { case photo, summary, empty }

    static func mode(hasFocusedPhoto: Bool, visibleSelectedCount: Int) -> Mode {
        if hasFocusedPhoto { return .photo }
        return visibleSelectedCount >= 2 ? .summary : .empty
    }
}

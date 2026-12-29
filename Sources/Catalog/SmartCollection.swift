import Foundation
import GRDB

/// Library filters that are NOT part of a smart collection, so saving one clears them along with the saved ones: the grid then shows exactly
/// what was saved. The user is told, instead of the chip just vanishing.
enum UnsavedFilters {
    /// The names of the active filters a smart collection cannot keep, in a fixed order ("date", then "availability").
    static func names(dateFilter: DateBucket?, availabilityFilter: LibraryAvailabilityFilter) -> [String] {
        var names: [String] = []
        if dateFilter != nil { names.append("date") }
        if availabilityFilter != .all { names.append("availability") }
        return names
    }

    /// The sentence for the warning; nil when nothing was dropped.
    static func message(for names: [String]) -> String? {
        switch names.count {
        case 0: return nil
        case 1: return "The \(names[0]) filter isn't part of a smart collection, so it was cleared."
        default: return "The \(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1]) filters aren't part of a smart collection, so they were cleared."
        }
    }
}

/// What a Smart Collection keeps: the Library filter-bar criteria that can be saved. `.empty` restricts nothing.
/// Scope: minimum rating, flag, colour label, ONE keyword (referenced by `Keyword.nameKey`) and a search query in the
/// Library search box's field syntax (`iso:>1600 camera:d610`, see `SearchQuery`).
struct SmartCollectionCriteria: Equatable, Sendable {
    var minimumRating: Int = 0
    var flag: LibraryFlagFilter = .all
    var label: LibraryLabelFilter = .all
    /// `Keyword.nameKey` of the required keyword, or nil. Stored as the key (not the row id) so the criterion
    /// survives the keyword row being recreated and never dangles into a foreign key.
    var keywordKey: String?
    /// The saved Library search (`SearchQuery` syntax), trimmed, or "" for none. Stored as TEXT and re-parsed on every use, so
    /// a newer parser can change what an old query means (an unknown `field:` is plain text today). Always pass user text
    /// through `normalizedQuery(_:)` first: a query that parses to no terms (`iso:`, whitespace) restricts nothing and must
    /// not make the collection look non-empty. An unreadable term (`iso:abc`) makes the collection match nothing.
    var searchQuery: String = ""
    /// The required person (`Person.id`), or nil. DESIGN: stored by ROW ID, matched by id (the Library's Person filter is id-based
    /// too), so a RENAME follows the person and a MERGE is handled by `CatalogDatabase.mergePeople` re-pointing the criterion in the
    /// merge's own transaction. A DELETED person (or a regrouped unnamed one) leaves a criterion no photo satisfies: the collection
    /// matches NOTHING and its summary says "Person (removed)", never "no restriction". Ids are never reused (AUTOINCREMENT).
    var personID: Int64?
    /// The person's name when saved (display fallback only, never matched on); nil for an unnamed person.
    var personName: String?
    /// True when a stored criterion was PRESENT but not understood by this build (an unknown flag/label raw value, a
    /// wrongly typed field — e.g. written by a newer build). Such a collection matches NOTHING rather than silently
    /// broadening to "no restriction" (a saved "Rejected only" must never show every photo). Never persisted: a
    /// criterion this build rewrites is, by construction, one it understands.
    var hasUnrecognizedCriterion = false

    static let empty = SmartCollectionCriteria()

    /// `text` trimmed, or "" when it has no terms to filter on.
    static func normalizedQuery(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SearchQuery(parsing: trimmed).isEmpty ? "" : trimmed
    }

    /// One line describing the criteria (the sidebar tooltip), using the saved person name.
    var summary: String { summary(people: nil) }

    /// `summary`, resolving the person against the live list: the current name, or "Person (removed)" when `people` is given
    /// and no longer holds the id. With `people == nil` the saved name is used (no judgement about removal).
    func summary(people: [PersonSummary]?) -> String {
        if hasUnrecognizedCriterion { return "Uses a criterion this version of the app does not understand" }
        var parts: [String] = []
        if minimumRating > 0 { parts.append("\(minimumRating)+ stars") }
        if flag != .all { parts.append(flag.label) }
        if label != .all { parts.append(label.label) }
        if let keywordKey { parts.append("Keyword: \(keywordKey)") }
        if let personID { parts.append(Self.personText(id: personID, savedName: personName, people: people)) }
        if !searchQuery.isEmpty { parts.append("Search: \(searchQuery)") }
        return parts.isEmpty ? "No restrictions" : parts.joined(separator: " · ")
    }

    private static func personText(id: Int64, savedName: String?, people: [PersonSummary]?) -> String {
        if let people {
            guard let person = people.first(where: { $0.id == id }) else { return "Person (removed)" }
            return "Person: \(person.displayName)"
        }
        return "Person: \(savedName ?? "Person \(id)")"
    }

    /// True when the criteria restrict nothing (a saved set like that would just be "All Photos").
    var isEmpty: Bool { self == .empty }

    /// The keyword-id set `LibraryFilterSort.apply(keywordFilter:)` expects: nil when there is no keyword
    /// criterion, and an EMPTY set (matches nothing) when the criterion names a keyword that no longer exists — a
    /// criterion on a deleted keyword must never silently turn into "match everything".
    func keywordFilter(resolving keywords: [Keyword]) -> Set<Int64>? {
        guard let keywordKey else { return nil }
        let ids = keywords.filter { $0.nameKey == keywordKey }.compactMap(\.id)
        return Set(ids)
    }

    /// `photos` reduced to those matching, via the same pure filter the filter bar uses (no re-sort). `keywordNamesByPhotoID`
    /// and `metadataByPhotoID` feed the saved search query (keyword text and camera-data fields); photos without cached camera
    /// data never match a camera-data term, so such a collection fills in as the background scan reads files.
    func apply(
        to photos: [Photo], keywords: [Keyword], keywordIDsByPhotoID: [Int64: Set<Int64>],
        keywordNamesByPhotoID: [Int64: [String]] = [:], metadataByPhotoID: [Int64: PhotoMetadata] = [:],
        infoByPhotoID: [Int64: PhotoInfo] = [:], personIDsByPhotoID: [Int64: Set<Int64>] = [:]
    ) -> [Photo] {
        if hasUnrecognizedCriterion { return [] }
        guard !isEmpty else { return photos }
        let kept = Set(LibraryFilterSort.apply(
            to: photos, sort: .dateOldest, minimumRating: minimumRating, flagFilter: flag, searchText: searchQuery,
            labelFilter: label, keywordFilter: keywordFilter(resolving: keywords), keywordIDsByPhotoID: keywordIDsByPhotoID,
            keywordNamesByPhotoID: keywordNamesByPhotoID, personFilter: personID, personIDsByPhotoID: personIDsByPhotoID,
            metadataByPhotoID: metadataByPhotoID, infoByPhotoID: infoByPhotoID
        ).compactMap(\.id))
        // `apply` re-sorts; filtering the ORIGINAL array keeps the caller's order, so this stays a pure FILTER.
        return photos.filter { $0.id.map(kept.contains) ?? false }
    }
}

/// Schema-tolerant persistence, per field (the `ExportSettings` pattern): a missing or unknown value decodes to
/// "no restriction" for that field only.
extension SmartCollectionCriteria: Codable {
    private enum CodingKeys: String, CodingKey { case minimumRating, flag, label, keywordKey, searchQuery, personID, personName }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A MISSING (or null) key means "no restriction" for that field; a PRESENT but undecodable one means a
        // criterion this build does not understand, which must match nothing (see `hasUnrecognizedCriterion`).
        func decoded<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? {
            guard container.contains(key), (try? container.decodeNil(forKey: key)) == false else { return nil }
            do { return try container.decode(type, forKey: key) } catch { hasUnrecognizedCriterion = true; return nil }
        }
        minimumRating = min(max(decoded(Int.self, .minimumRating) ?? 0, 0), 5)
        flag = decoded(LibraryFlagFilter.self, .flag) ?? .all
        label = decoded(LibraryLabelFilter.self, .label) ?? .all
        keywordKey = decoded(String.self, .keywordKey)
        searchQuery = Self.normalizedQuery(decoded(String.self, .searchQuery) ?? "")
        personID = decoded(Int64.self, .personID)
        // The name is only meaningful beside an id; a wrongly typed one is still an unrecognised criterion.
        let name = decoded(String.self, .personName)
        personName = personID == nil ? nil : name
    }

    /// Same keys as the synthesized encoder would write, EXCEPT an empty `searchQuery` is left out, so every collection saved
    /// before queries existed keeps byte-identical JSON (and a pre-query build never sees the new key unless a query is set).
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(minimumRating, forKey: .minimumRating)
        try container.encode(flag, forKey: .flag)
        try container.encode(label, forKey: .label)
        try container.encodeIfPresent(keywordKey, forKey: .keywordKey)
        if !searchQuery.isEmpty { try container.encode(searchQuery, forKey: .searchQuery) }
        if let personID {
            try container.encode(personID, forKey: .personID)
            try container.encodeIfPresent(personName, forKey: .personName)
        }
    }
}

/// A named, saved set of filter criteria shown in the sidebar; its contents are computed, never stored.
struct SmartCollection: Codable, Equatable, Identifiable, Sendable {
    var id: Int64?
    var name: String
    var criteria: SmartCollectionCriteria
    var createdAt: Date
}

extension SmartCollection: Hashable {
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension SmartCollection: FetchableRecord, MutablePersistableRecord, TableRecord {
    static let databaseTableName = "smart_collection"

    enum Columns {
        static let id = Column(CodingKeys.id)
        static let name = Column(CodingKeys.name)
        static let criteria = Column(CodingKeys.criteria)
        static let createdAt = Column(CodingKeys.createdAt)
    }

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

enum SmartCollectionError: LocalizedError, Equatable {
    case emptyName
    case duplicateName(String)
    case notFound

    var errorDescription: String? {
        switch self {
        case .emptyName: return "Give the smart collection a name."
        case .duplicateName(let name): return "A smart collection named \"\(name)\" already exists."
        case .notFound: return "That smart collection no longer exists."
        }
    }
}

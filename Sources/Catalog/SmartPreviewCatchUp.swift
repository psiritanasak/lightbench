import Foundation

/// Launch catch-up for Smart Previews. It covers ONLY what an AUTOMATIC build was asked to do and did not finish: the owners in the
/// persisted WANTED set (`SmartPreviewWantedSet`). An owner enters the set when an automatic build is queued, held or deferred, and leaves
/// it when its preview is built, found current, permanently fails, is discarded, or its photo is gone (a photo removed from the catalog
/// leaves at once; one that vanished some other way, e.g. moved to the Trash, leaves at the next launch's 'photo gone' rule). A library that merely lacks previews
/// is never backfilled, and Discard / Delete All are never undone by a relaunch.
/// Pure: the model gathers the facts. The build queue stays the last judge (it re-stats the original and skips a current preview).

// MARK: - The persisted set

/// The owner ids still wanted, in the order they were wanted (oldest first), plus the permanent failures. Stored in `AppPreferences`.
struct SmartPreviewWantedSet: Equatable, Sendable {
    /// A by-eye bound on the set (ids are 8 bytes of preferences each): beyond it the OLDEST wanted ids are forgotten.
    static let maxWanted = 5000
    /// A by-eye bound on the remembered failures; the oldest are forgotten first.
    static let maxFailures = 2000

    private(set) var wanted: [Int64] = []
    /// `failureKey(owner:size:mtime:)` values: a decode failure on THIS version of the original.
    private(set) var failures: [String] = []

    init(wanted: [Int64] = [], failures: [String] = []) {
        var seen = Set<Int64>()
        self.wanted = Array(wanted.filter { seen.insert($0).inserted }.suffix(Self.maxWanted))
        self.failures = Array(failures.suffix(Self.maxFailures))
    }

    /// Adds ids not already wanted (at the end). Returns true when something changed.
    @discardableResult
    mutating func add(_ ids: [Int64]) -> Bool {
        let known = Set(wanted)
        let fresh = ids.filter { !known.contains($0) }
        guard !fresh.isEmpty else { return false }
        var seen = Set<Int64>()
        wanted.append(contentsOf: fresh.filter { seen.insert($0).inserted })
        if wanted.count > Self.maxWanted { wanted.removeFirst(wanted.count - Self.maxWanted) }
        return true
    }

    @discardableResult
    mutating func remove(_ ids: some Sequence<Int64>) -> Bool {
        let doomed = Set(ids)
        let before = wanted.count
        wanted.removeAll { doomed.contains($0) }
        return wanted.count != before
    }

    mutating func removeAll() { wanted = [] }

    /// Moves these ids to the end, keeping their order: the ones a launch handled go behind the ones it did not reach, so a long run of
    /// unreachable ids cannot starve the rest.
    mutating func rotate(_ ids: [Int64]) {
        let moved = Set(ids)
        let tail = wanted.filter { moved.contains($0) }
        wanted = wanted.filter { !moved.contains($0) } + tail
    }

    static func failureKey(owner: Int64, size: Int64, mtime: Double) -> String { "\(owner)|\(size)|\(Int64((mtime * 1000).rounded()))" }

    mutating func recordFailure(_ key: String) {
        guard !failures.contains(key) else { return }
        failures.append(key)
        if failures.count > Self.maxFailures { failures.removeFirst(failures.count - Self.maxFailures) }
    }

    func hasFailure(owner: Int64) -> Bool { failures.contains { $0.hasPrefix("\(owner)|") } }
    func failureKeys(owner: Int64) -> [String] { failures.filter { $0.hasPrefix("\(owner)|") } }
    /// Every remembered failure key by owner, built in ONE pass (a per-owner lookup over a long list is quadratic).
    func failureKeysByOwner() -> [Int64: [String]] {
        var result: [Int64: [String]] = [:]
        for key in failures {
            guard let bar = key.firstIndex(of: "|"), let owner = Int64(key[key.startIndex..<bar]) else { continue }
            result[owner, default: []].append(key)
        }
        return result
    }
    mutating func dropFailures(owner: Int64) { failures.removeAll { $0.hasPrefix("\(owner)|") } }

    /// Forgets wanted ids and failure keys whose photo is no longer in the catalog (`existingIDs`). Ids that still exist are untouched, a
    /// failure key whose owner cannot be parsed is kept (never guess), and order is preserved. Returns true when something was dropped.
    @discardableResult
    mutating func prune(existingIDs: Set<Int64>) -> Bool {
        let wantedBefore = wanted.count, failuresBefore = failures.count
        wanted.removeAll { !existingIDs.contains($0) }
        failures.removeAll { key in
            guard let bar = key.firstIndex(of: "|"), let owner = Int64(key[key.startIndex..<bar]) else { return false }
            return !existingIDs.contains(owner)
        }
        return wanted.count != wantedBefore || failures.count != failuresBefore
    }
}

// MARK: - The rule

enum SmartPreviewCatchUp {
    /// Photos handed to the queue by one launch. A by-eye bound, not measured; the rest stays wanted for the next launch.
    static let maxPhotosPerLaunch = 1000
    /// With a cache cap set, previews are only built while the cache stays under this fraction of it (a by-eye number): the cap's eviction
    /// would otherwise throw the new previews away again.
    static let capHeadroomFraction = 0.9
    /// Used for the budget when no preview exists yet to average (a by-eye guess, not measured).
    static let defaultPreviewBytes: Int64 = 1_500_000

    struct Plan: Equatable {
        /// Photos (masters) to enqueue, in wanted order.
        var build: [Photo] = []
        /// Wanted ids to forget now: the photo is gone, or already has a valid preview.
        var resolved: [Int64] = []
    }

    /// How many more previews fit under the cap's headroom. `Int.max` without a cap; never negative.
    static func budget(capBytes: Int64, bytesUsed: Int64, records: [SmartPreviewRecord]) -> Int {
        guard capBytes > 0 else { return Int.max }
        let average = records.isEmpty ? defaultPreviewBytes : max(1, records.reduce(Int64(0)) { $0 + $1.bytes } / Int64(records.count))
        let room = Int64(Double(capBytes) * capHeadroomFraction) - bytesUsed
        guard room > 0 else { return 0 }
        return Int(room / average)
    }

    /// - Parameters:
    ///   - wanted: the persisted wanted owner ids, oldest first.
    ///   - photos: every catalog row; an owner's photo is the row with that id.
    ///   - offlinePhotoIDs: rows whose original's drive is away: kept wanted, not enqueued this launch.
    ///   - validPreviewOwnerIDs: owners with a current-format preview whose file is intact.
    ///   - failureSkipOwnerIDs: owners whose original is unchanged since a decode failure (the model compared size and mtime): dropped.
    ///   - budget: from `budget(...)`.
    static func plan(
        wanted: [Int64], photos: [Photo], offlinePhotoIDs: Set<Int64>, validPreviewOwnerIDs: Set<Int64>, failureSkipOwnerIDs: Set<Int64> = [],
        buildOnImportPreference: Bool, budget: Int = Int.max, limit: Int = maxPhotosPerLaunch
    ) -> Plan {
        guard buildOnImportPreference, limit > 0 else { return Plan() }
        var byID: [Int64: Photo] = [:]
        for photo in photos { if let id = photo.id { byID[id] = photo } }
        var plan = Plan()
        let allowed = min(limit, max(0, budget))
        for owner in wanted {
            guard let photo = byID[owner] else { plan.resolved.append(owner); continue }
            if validPreviewOwnerIDs.contains(owner) || failureSkipOwnerIDs.contains(owner) { plan.resolved.append(owner); continue }
            if offlinePhotoIDs.contains(owner) { continue }
            if plan.build.count < allowed { plan.build.append(photo) }
        }
        return plan
    }
}

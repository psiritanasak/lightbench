import Darwin
import Foundation
import GRDB
import os

/// What `PendingRenameReconciler` did with the batches it found in the `pending_rename` journal (IMPROVEMENTS.md D40).
struct PendingRenameReport: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        /// No file had moved yet (a crash right after the journal was written). The row was dropped.
        case neverMoved(photos: Int)
        /// Every file is already at its final name AND the catalog already lists it. The row was dropped.
        case alreadyConsistent(photos: Int)
        /// Files parked under hidden names were moved back to their original names.
        case rolledBack(photos: Int)
        /// The rename was finished: files at their new names and the catalog updated to match.
        case rolledForward(photos: Int)
        /// A rename's in-session rollback was cut short and has now been finished: the files are back under their original names.
        case rollbackFinished(photos: Int)
        /// The folder cannot be read right now (an unplugged drive, no access yet, a mount that does not answer). The row is KEPT for the
        /// next launch; `launches` counts the launches that could not read it, and the third one is told to the user.
        case deferred(photos: Int, folder: String, launches: Int)
        /// The catalog could not be read at launch, so nothing was decided. The row is KEPT so the next launch can decide.
        case catalogUnreadable(photos: Int)
        /// Something could not be resolved safely. Nothing further was touched; the row was dropped after being reported.
        case unresolved(photos: Int, details: [String])
    }

    struct Batch: Equatable, Sendable {
        var token: String
        var outcome: Outcome
    }

    var batches: [Batch] = []

    var isEmpty: Bool { batches.isEmpty }

    /// The launch (counting from the first that could not read the folder) on which a still-deferred batch is told to the user.
    static let deferralNoticeLaunch = 3
    /// Items named one by one in a message; the rest are counted, and the full list goes to the log.
    static let listedItemCap = 10

    /// ONE summary for everything that needed the user's knowledge, or nil when nothing moved or needs attention.
    var feedback: Feedback? {
        var finished: [String] = []
        var problems: [String] = []
        for batch in batches {
            switch batch.outcome {
            case .neverMoved, .alreadyConsistent, .catalogUnreadable:
                break
            case .deferred(let photos, let folder, let launches):
                if launches == Self.deferralNoticeLaunch {
                    problems.append("An unfinished rename of \(Self.photos(photos)) was found in this catalog, but the folder \"\(folder)\" could not be read on the last "
                        + "\(launches) launches (a disconnected drive or network share?). Some of its files may carry hidden names starting with \".photoapp-rename-\". "
                        + "Reconnect it and reopen the app so the rename can be finished or undone. If the folder was moved or renamed, use Relocate Folder… on it; you may need to relocate it again after the next launch, once this rename has been sorted out.")
                }
            case .rolledBack(let photos):
                finished.append("An unfinished rename of \(Self.photos(photos)) was found in this catalog. Their files were put back under their original names.")
            case .rolledForward(let photos):
                finished.append("An unfinished rename of \(Self.photos(photos)) was found in this catalog and has now been finished: the files and the catalog use the new names.")
            case .rollbackFinished(let photos):
                finished.append("A rename of \(Self.photos(photos)) had failed and its undo was cut short. The undo has now been finished: the files are back under their original names.")
            case .unresolved(let photos, let details):
                problems.append("An unfinished rename of \(Self.photos(photos)) was found in this catalog and could not be sorted out completely. Nothing was deleted or overwritten. "
                    + details.joined(separator: " "))
            }
        }
        if !problems.isEmpty {
            return Feedback(kind: .incomplete, title: "An interrupted rename needs attention",
                            message: (problems + finished).joined(separator: "\n\n"))
        }
        if !finished.isEmpty {
            return Feedback(kind: .notice, title: "Finished an interrupted rename", message: finished.joined(separator: "\n\n"))
        }
        return nil
    }

    private static func photos(_ count: Int) -> String { count == 1 ? "1 photo" : "\(count) photos" }
}

/// Resolves batch renames that were cut short by a crash or force-quit, using the write-ahead `pending_rename` journal.
///
/// GUIDING RULE: when in doubt, move nothing and report. Every decision reads ONE mutable model of the folders (`FolderModel`, listed once
/// per folder and updated after every move this run makes), never a listing taken before a move, so what is reported is where the files
/// really are.
///
/// Files are handled in GROUPS (the photo and its companions, rows sharing a `moveIndex`), and a group is moved wholly or not at all:
/// only if every member is where the journal expects and every member's destination name is free. A photo can therefore never be
/// separated from its edit file, and an edit file is never put back beside a foreign file that has taken its photo's name.
///
/// Where is a file? A temp name present (it carries the row's own token) is proof on its own. Otherwise exactly one of the old/final
/// names present is accepted whatever its inode; when BOTH are present (a swap or chain) the journalled INODE tells them apart (never
/// the device number, which changes with a replug or reboot). Accepting a single name without an inode check is only risky when files
/// would be moved onto a name the catalog no longer agrees with, which is why no visible-named file moves before the catalog rows of its
/// group are checked.
///
/// Per batch:
/// - every file at `old`: nothing moved; the row is dropped.
/// - parked files only (phase 1 cut short): each group goes back (`temp` -> `old`) if its old names are free.
/// - parked + final files (phase 2 cut short): FORWARD only if everything checks out first: all groups where expected, every
///   destination free, no foreign edit file / `.xmp` / version edit file at the new name of a photo not yet reached (the engine's
///   phase-2 refusals; a shared `.xmp` the journal marks `destShared` is allowed), and every photo's catalog row lists the old path
///   (or all list the final path). Then the parked files move on and the catalog is updated in one transaction that also writes the
///   rename log (or reverts it, for an undo batch).
/// - anything else: SALVAGE per group. A group's parked files go back to their old names and a group at its FINAL names goes back too
///   (only when the catalog still lists the old names and they are free); a group that cannot move is left exactly as it is. The alert
///   then names every file still under a hidden name and every photo that is now named differently from the catalog.
/// - a journalled in-session ROLLBACK that was cut short is COMPLETED instead (files to their `final` names, which are the originals),
///   only while the catalog still lists those originals; when salvage must put such files back, the files carry the failed rename's
///   names while the catalog lists the originals, and the alert says so.
///
/// Safety: files only move through `RenameEngine.exclusiveMove` (`RENAME_EXCL`), only between the exact paths a journal row names, never
/// onto a taken name (checked case-insensitively on case-insensitive volumes), and nothing is ever deleted (a source pin forbids the
/// delete APIs in this file). A folder that cannot be listed before the shared deadline DEFERS the batch (row kept). A stale row from a
/// restored backup is safe for the same reason: it only acts on exact matches.
enum PendingRenameReconciler {
    typealias Lister = @Sendable (String) -> [String]?

    static let defaultFolderBudget: TimeInterval = 5 // by eye: one shared deadline for ALL folders at launch
    static let defaultLister: Lister = { try? FileManager.default.contentsOfDirectory(atPath: $0) }
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PhotoApp", category: "PendingRename")

    static func reconcile(
        database: CatalogDatabase,
        move: RenameEngine.MoveFunction = RenameEngine.exclusiveMove,
        lister: @escaping Lister = defaultLister,
        folderBudget: TimeInterval = defaultFolderBudget
    ) async -> PendingRenameReport {
        guard let rows = try? await database.pendingRenameRows(), !rows.isEmpty else { return PendingRenameReport() }
        var order: [String] = []
        var byToken: [String: [PendingRenameRow]] = [:]
        for row in rows {
            if byToken[row.token] == nil { order.append(row.token) }
            byToken[row.token, default: []].append(row)
        }
        // Each distinct folder is listed ONCE for every batch, all in parallel, under ONE deadline.
        let folders = Set(rows.map { URL(fileURLWithPath: $0.oldPath).deletingLastPathComponent().path })
        let model = FolderModel(listings: await listAll(folders, lister: lister, budget: folderBudget))
        var report = PendingRenameReport()
        for token in order {
            guard let batchRows = byToken[token] else { continue }
            let outcome = await reconcileBatch(batchRows, token: token, database: database, move: move, model: model)
            report.batches.append(.init(token: token, outcome: outcome))
        }
        return report
    }

    /// Lists every folder in parallel on global queues and returns what finished within `budget` seconds (one shared deadline). A listing
    /// still running at the deadline is abandoned, never waited for; its folder is absent from the result.
    /// NOTE: only the LISTING is bounded by the deadline. Everything after it (resourceValues, lstat, itemExists, the moves) is not: a
    /// volume that answers the listing and then hangs would hold the launch, and a hung listing keeps its GCD thread until the system
    /// call returns (the thread is abandoned, never cancelled). Accepted: this is a launch-time recovery path on local folders.
    static func listAll(_ folders: Set<String>, lister: @escaping Lister, budget: TimeInterval) async -> [String: [String]] {
        guard !folders.isEmpty else { return [:] }
        return await withCheckedContinuation { continuation in
            let collector = Collector(total: folders.count, continuation: continuation)
            for folder in folders {
                DispatchQueue.global(qos: .utility).async { collector.add(folder, lister(folder)) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + budget) { collector.finish() }
        }
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [String: [String]] = [:]
        private var seen = 0
        private let total: Int
        private var continuation: CheckedContinuation<[String: [String]], Never>?
        init(total: Int, continuation: CheckedContinuation<[String: [String]], Never>) { self.total = total; self.continuation = continuation }
        func add(_ folder: String, _ names: [String]?) {
            lock.lock()
            if let names, continuation != nil { results[folder] = names }
            seen += 1
            let done = seen == total
            lock.unlock()
            if done { finish() }
        }
        func finish() {
            lock.lock()
            let pending = continuation
            continuation = nil
            let snapshot = results
            lock.unlock()
            pending?.resume(returning: snapshot)
        }
    }

    // MARK: - Model

    /// What each folder holds, as of the listing plus every move this run made. The ONLY source of "where is this file".
    final class FolderModel {
        private var exact: [String: Set<String>] = [:]
        private var folded: [String: Set<String>] = [:]
        private var caseSensitive: [String: Bool] = [:]

        init(listings: [String: [String]]) {
            for (folder, names) in listings {
                let composed = names.map(\.precomposedStringWithCanonicalMapping)
                exact[folder] = Set(composed)
                folded[folder] = Set(composed.map { $0.lowercased() })
                caseSensitive[folder] = (try? URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                    .volumeSupportsCaseSensitiveNames ?? false
            }
        }

        func isListed(_ folder: String) -> Bool { exact[folder] != nil }

        private func parts(_ url: URL) -> (String, String) {
            (url.deletingLastPathComponent().path, url.lastPathComponent.precomposedStringWithCanonicalMapping)
        }

        /// Is exactly this name there?
        func present(_ url: URL) -> Bool { let (f, n) = parts(url); return exact[f]?.contains(n) == true }

        /// Is this NAME taken, case-insensitively on a case-insensitive volume (where a case-variant file would refuse the move)?
        func taken(_ url: URL) -> Bool {
            let (f, n) = parts(url)
            if caseSensitive[f] == true { return exact[f]?.contains(n) == true }
            return folded[f]?.contains(n.lowercased()) == true
        }

        func recordMove(from: URL, to: URL) { remove(from); add(to) }

        /// After a FAILED move: believe the disk, not the plan.
        func resync(_ urls: [URL]) { for url in urls { RenameEngine.itemExists(url) ? add(url) : remove(url) } }

        private func add(_ url: URL) {
            let (f, n) = parts(url)
            exact[f, default: []].insert(n)
            folded[f, default: []].insert(n.lowercased())
        }
        private func remove(_ url: URL) {
            let (f, n) = parts(url)
            exact[f]?.remove(n)
            folded[f]?.remove(n.lowercased())
        }
    }

    // MARK: - One batch

    private enum Pos: Equatable { case old, temp, final, bad(String) }

    private struct Item {
        var row: PendingRenameRow
        var old: URL, temp: URL, final: URL
    }

    private struct Group {
        var index: Int
        var items: [Item]
        var photo: Item? { items.first { $0.row.role == "photo" } }
    }

    private static func reconcileBatch(
        _ rows: [PendingRenameRow], token: String, database: CatalogDatabase, move: RenameEngine.MoveFunction, model: FolderModel
    ) async -> PendingRenameReport.Outcome {
        let photoCount = Set(rows.map(\.moveIndex)).count
        let direction = rows.first?.direction ?? "apply"
        let isRollback = direction == PendingRenameDirection.rollback.rawValue
        let isUndo = direction == PendingRenameDirection.undo.rawValue
        func finish(_ outcome: PendingRenameReport.Outcome) async -> PendingRenameReport.Outcome {
            try? await database.discardPendingRename(token: token)
            return outcome
        }

        let items = rows.map { Item(row: $0, old: URL(fileURLWithPath: $0.oldPath), temp: URL(fileURLWithPath: $0.tempPath),
                                    final: URL(fileURLWithPath: $0.finalPath)) }
        // The journal only ever names a file, its hidden parking name beside it (carrying THIS batch's token) and a final name in the
        // same folder. Anything else is not ours to act on.
        for item in items {
            let folder = item.old.deletingLastPathComponent().path
            guard folder == item.temp.deletingLastPathComponent().path, folder == item.final.deletingLastPathComponent().path,
                  item.temp.lastPathComponent.hasPrefix(".photoapp-rename-\(token)-"),
                  item.old.path != item.final.path, item.temp.path != item.old.path, item.temp.path != item.final.path else {
                return await finish(.unresolved(photos: photoCount, details: ["A journal entry for \"\(item.old.lastPathComponent)\" is not one this app writes, so no file was touched."]))
            }
        }
        // A folder that was not listed in time defers the whole batch.
        if let missing = items.map({ $0.old.deletingLastPathComponent().path }).first(where: { !model.isListed($0) }) {
            let launches = (try? await database.notePendingRenameDeferred(token: token)) ?? 0
            return .deferred(photos: photoCount, folder: missing, launches: launches) // row kept
        }

        let groups = Dictionary(grouping: items, by: { $0.row.moveIndex }).map { Group(index: $0.key, items: $0.value) }.sorted { $0.index < $1.index }

        func isFolder(_ url: URL) -> Bool {
            var info = stat()
            let ok = url.withUnsafeFileSystemRepresentation { path -> Bool in path.map { lstat($0, &info) == 0 } ?? false }
            return ok && (info.st_mode & S_IFMT) == S_IFDIR
        }
        /// Where this file is NOW, read from the model.
        func position(_ item: Item) -> Pos {
            let name = item.old.lastPathComponent
            if model.present(item.temp) { return isFolder(item.temp) ? .bad("\"\(item.temp.lastPathComponent)\" is a folder, not a file.") : .temp }
            let candidates = [(Pos.old, item.old), (.final, item.final)].filter { model.present($0.1) }
            var chosen: (Pos, URL)?
            if candidates.count == 1 {
                chosen = candidates[0]
            } else if candidates.count == 2, let wanted = item.row.fileId {
                let matching = candidates.filter { RenameEngine.fileID(of: $0.1) == wanted }
                if matching.count == 1 { chosen = matching[0] }
            }
            guard let chosen else {
                return .bad(candidates.isEmpty ? "\"\(name)\" was not found under its old, hidden or new name."
                                               : "\"\(name)\" cannot be told apart from another file under its old and new names.")
            }
            return isFolder(chosen.1) ? .bad("\"\(chosen.1.lastPathComponent)\" is a folder, not a file.") : chosen.0
        }
        func positions() -> [Pos] { items.map(position) }

        func step(_ from: URL, _ to: URL) -> Bool {
            do { try move(from, to); model.recordMove(from: from, to: to); return true } catch { model.resync([from, to]); return false }
        }

        /// Moves ONE group's members in order. If a member fails, the members of this group that already moved are moved back in reverse
        /// (exclusive moves again), so a group ends whole or, when even that fails, is fully reported by `conclude` from the model.
        func moveGroup(_ plan: [(URL, URL)]) -> Bool {
            var done: [(URL, URL)] = []
            for (from, to) in plan {
                if step(from, to) { done.append((from, to)); continue }
                for (f, t) in done.reversed() { _ = step(t, f) }
                return false
            }
            return true
        }

        let initial = positions()
        let problems = initial.compactMap { if case .bad(let text) = $0 { return text } else { return nil } }
        let hasOld = initial.contains(.old), hasTemp = initial.contains(.temp), hasFinal = initial.contains(.final)
        if problems.isEmpty && !isRollback && !hasTemp && !hasFinal { return await finish(.neverMoved(photos: photoCount)) }

        let moves = groups.compactMap { $0.photo }.map { RenameMove(photoID: $0.row.photoId, oldPath: $0.row.oldPath, newPath: $0.row.finalPath) }
        let clean = problems.isEmpty && !(hasOld && hasFinal) && moves.count == photoCount

        // --- the catalog, checked BEFORE any visible-named file moves
        enum CatalogState { case allOld, allFinal, mixed, unreadable }
        func catalogState() async -> CatalogState {
            guard let listed = try? await database.dbQueue.read({ db in
                Dictionary(uniqueKeysWithValues: try Photo.fetchAll(db, keys: moves.map(\.photoID)).compactMap { photo in photo.id.map { ($0, photo.path) } })
            }) else { return .unreadable }
            if moves.allSatisfy({ listed[$0.photoID] == $0.newPath }) { return .allFinal }
            if moves.allSatisfy({ listed[$0.photoID] == $0.oldPath }) { return .allOld }
            return .mixed
        }

        /// SALVAGE: group by group, wholly or not at all. Hidden files go back to their old names; a group at its FINAL names goes back too
        /// when the catalog still lists the old names (apply/undo batches only) and every old name is free.
        func salvage() async {
            let anyFinal = positions().contains(.final)
            let state: CatalogState = (isRollback || !anyFinal) ? .unreadable : await catalogState()
            let finalsMayGoBack = !isRollback && state == .allOld
            // A group blocked by another group's file (a swap cut short with the parked group first) becomes free once that group has
            // gone back, so repeat until a pass moves nothing. A group moves at most ONCE (`moved`), and a later pass only considers a
            // group whose files still sit where the FIRST pass saw them (`firstSpots`): a group never moved can only read differently
            // because another group's file landed on its name, which is a misreading, not progress. So every pass that moves anything
            // adds a group to `moved`, and `groups.count + 1` passes always suffice. A group whose own move failed (`failed`) was put
            // back whole and is not retried.
            var failed = Set<Int>(), moved = Set<Int>()
            // Every baseline is taken BEFORE the first move, so a group read after an earlier group already moved cannot adopt a misreading.
            let firstSpots: [Int: [Pos]] = Dictionary(uniqueKeysWithValues: groups.map { ($0.index, $0.items.map(position)) })
            for _ in 0...groups.count {
                var movedAny = false
                for group in groups where !failed.contains(group.index) && !moved.contains(group.index) {
                    let spots = group.items.map(position)
                    if firstSpots[group.index] != spots { continue }
                    if spots.contains(where: { if case .bad = $0 { return true } else { return false } }) { continue }
                    if spots.contains(.final) && !finalsMayGoBack { continue }
                    var plan: [(URL, URL)] = []
                    for (item, spot) in zip(group.items, spots) {
                        if spot == .temp { plan.append((item.temp, item.old)) } else if spot == .final { plan.append((item.final, item.old)) }
                    }
                    guard !plan.isEmpty, plan.allSatisfy({ !model.taken($0.1) }) else { continue }
                    if moveGroup(plan) { movedAny = true; moved.insert(group.index) } else { failed.insert(group.index) }
                }
                if !movedAny { break }
            }
        }

        /// The alert text, from where every file really is now.
        func conclude(_ extra: [String], backOutcome: PendingRenameReport.Outcome? = nil) async -> PendingRenameReport.Outcome {
            var hidden: [Item] = []
            var renamed: [String] = []
            var stuck: [String] = []
            for group in groups {
                let spots = group.items.map(position)
                let photoSpot = group.photo.map(position)
                for (item, spot) in zip(group.items, spots) {
                    func url(_ pos: Pos) -> URL? {
                        switch pos { case .old: return item.old; case .temp: return item.temp; case .final: return item.final; case .bad: return nil }
                    }
                    switch spot {
                    case .bad(let text): stuck.append(text)
                    case .temp: hidden.append(item)
                    case .final where item.row.role == "photo" && !isRollback:
                        renamed.append("\"\(item.old.lastPathComponent)\" is now named \"\(item.final.lastPathComponent)\" (the catalog may still list the old name)")
                    case .old where item.row.role == "photo" && isRollback:
                        renamed.append("\"\(item.old.lastPathComponent)\" still carries the name of the rename that failed; its original name was \"\(item.final.lastPathComponent)\" (the catalog may list either)")
                    default:
                        // A companion that is not where its photo is (hidden ones are listed above, odd ones in `stuck`).
                        if item.row.role != "photo", let photoSpot, photoSpot != spot, let here = url(spot), let there = url(photoSpot) {
                            stuck.append("\(here.path) belongs with \"\(group.photo?.old.lastPathComponent ?? "?")\" and should be at \(there.path).")
                        }
                    }
                }
            }
            if let backOutcome, extra.isEmpty, hidden.isEmpty, renamed.isEmpty, stuck.isEmpty { return await finish(backOutcome) }
            var lines = extra
            for text in stuck where !lines.contains(text) { lines.append(text) }
            return await finish(.unresolved(photos: photoCount, details: details(problems: lines, renamed: renamed, hidden: hidden)))
        }

        // The catalog could not be read: decide nothing, keep the row for the next launch.
        if (hasFinal || isRollback) && !moves.isEmpty, await catalogState() == .unreadable { return .catalogUnreadable(photos: photoCount) }

        // --- unclean: report and salvage
        if !clean {
            await salvage()
            let mixed = problems.isEmpty && moves.count == photoCount && hasOld && hasFinal
            let lines = !problems.isEmpty ? problems
                : mixed ? ["Some files are under their old names and some under their new names."]
                : ["The journal for this rename does not match the files found, so it was not finished."]
            return await conclude(lines)
        }
        // --- phase 1 cut short: abandon the rename, group by group
        if !hasFinal && !isRollback {
            await salvage()
            return await conclude([], backOutcome: .rolledBack(photos: photoCount))
        }

        // --- going forward (phase 2 cut short, or finishing a journalled rollback)
        var refusals: [String] = []
        let state = await catalogState()
        if isRollback {
            if state != .allFinal { refusals.append("The catalog no longer lists the original names, so the undo was not finished.") }
        } else if state != .allOld && state != .allFinal {
            refusals.append("The catalog does not match this rename any more.")
        }
        for group in groups {
            let spots = group.items.map(position)
            if isRollback, spots.contains(.old) {
                if spots.contains(.final) { refusals.append("\"\(group.photo?.old.lastPathComponent ?? "?")\" is only partly put back."); continue }
                for item in group.items where position(item) == .old && model.taken(item.temp) {
                    refusals.append("\"\(item.temp.lastPathComponent)\" is already taken.")
                }
            }
            for item in group.items where spots.contains(.temp) || spots.contains(.old) {
                let spot = position(item)
                if (spot == .temp || (isRollback && spot == .old)) && model.taken(item.final) {
                    refusals.append("\"\(item.final.lastPathComponent)\" is already taken by another file.")
                }
            }
        }
        let reached = Set(groups.filter { $0.photo.map(position) == .final }.map(\.index))
        refusals += foreignEditFiles(rows: rows, notReached: Set(groups.map(\.index)).subtracting(reached))
        if !refusals.isEmpty {
            await salvage()
            return await conclude(refusals)
        }
        var failed: [String] = []
        for group in groups where failed.isEmpty { // one group at a time; each moves wholly or goes back
            if isRollback { // finish phase 1: park what has not been parked yet
                let park = group.items.filter { position($0) == .old }.map { ($0.old, $0.temp) }
                if !park.isEmpty, !moveGroup(park) { failed.append("\"\(group.photo?.old.lastPathComponent ?? "?")\" could not be moved aside."); break }
            }
            let finish = group.items.filter { position($0) == .temp }.map { ($0.temp, $0.final) }
            if !finish.isEmpty, !moveGroup(finish) {
                failed.append("\"\(group.photo?.old.lastPathComponent ?? "?")\" could not be moved to \"\(group.photo?.final.lastPathComponent ?? "?")\".")
            }
        }
        if !failed.isEmpty {
            await salvage()
            return await conclude(failed)
        }
        return await catalogCatchUp(moves: moves, rollback: isRollback, undoOf: isUndo ? rows.first?.undoOfBatchId : nil, isUndo: isUndo,
                                    token: token, photoCount: photoCount, database: database)
    }

    /// For every photo NOT yet at its final name (`notReached`), a foreign edit file, `.xmp` or version edit file already at the new name
    /// that the photo has no journalled file for. Conservative: any present counts, except an `.xmp` the journal marks as legitimately
    /// shared (`destShared`) or that another journalled file of the batch is about to land on.
    private static func foreignEditFiles(rows: [PendingRenameRow], notReached: Set<Int>) -> [String] {
        var conflicts: [String] = []
        let finals = Set(rows.map(\.finalPath))
        for photoRow in rows where photoRow.role == "photo" && notReached.contains(photoRow.moveIndex) {
            let own = Set(rows.filter { $0.moveIndex == photoRow.moveIndex }.map(\.role))
            let final = URL(fileURLWithPath: photoRow.finalPath)
            func check(_ url: URL, role: String, label: String, shared: Bool = false) {
                guard !own.contains(role), RenameEngine.itemExists(url) else { return }
                if shared, photoRow.destShared || finals.contains(url.path) { return }
                conflicts.append("\"\(final.lastPathComponent)\" would take over an existing \(label) (\(url.lastPathComponent)).")
            }
            check(SidecarStore.sidecarURL(for: final), role: "own:sidecar", label: "edit file")
            check(XMPSidecarStore.alternateSidecarURL(for: final), role: "own:altxmp", label: "XMP file")
            check(XMPSidecarStore.sidecarURL(for: final), role: "xmp", label: "XMP file", shared: true)
            for key in SidecarStore.versionSidecarKeys(forPhotoAt: final) {
                guard let url = SidecarStore.versionedSidecarURL(for: final, versionKey: key) else { continue }
                check(url, role: "own:v" + key, label: "version edit file")
            }
        }
        return conflicts
    }

    /// The message lines for an unresolved batch: the problems, every photo now named differently from the catalog, then EVERY file
    /// still under a hidden name (full path and the name it should have), capped (the full list goes to the log).
    private static func details(problems: [String], renamed: [String], hidden: [Item]) -> [String] {
        let hiddenLines = hidden.map { "\($0.temp.path) should be named \"\($0.old.lastPathComponent)\"." }
        log.error("Unresolved rename: \(problems.joined(separator: " | "), privacy: .public); renamed: \(renamed.joined(separator: " | "), privacy: .private); hidden: \(hiddenLines.joined(separator: " | "), privacy: .private)")
        let cap = PendingRenameReport.listedItemCap
        var out = Array(problems.prefix(cap))
        if problems.count > cap { out.append("(and \(problems.count - cap) more problems.)") }
        out += renamed.prefix(cap).map { $0 + "." }
        if renamed.count > cap { out.append("(and \(renamed.count - cap) more renamed photos.)") }
        if !hidden.isEmpty {
            let folders = Array(Set(hidden.map { $0.temp.deletingLastPathComponent().lastPathComponent })).sorted()
            out.append("\(hidden.count) file(s) are still under hidden names starting with \".photoapp-rename-\" in \(folders.prefix(3).joined(separator: ", "))"
                + (folders.count > 3 ? " and \(folders.count - 3) more folders" : "") + " (not shown in Finder; press Shift-Command-. there).")
            out += hiddenLines.prefix(cap)
            if hiddenLines.count > cap { out.append("(and \(hiddenLines.count - cap) more.)") }
        }
        return out
    }

    /// The catalog half after the files are at their final names. The catalog was already checked; this re-reads it inside the decision.
    private static func catalogCatchUp(
        moves: [RenameMove], rollback: Bool, undoOf: Int64?, isUndo: Bool, token: String, photoCount: Int, database: CatalogDatabase
    ) async -> PendingRenameReport.Outcome {
        func done(_ outcome: PendingRenameReport.Outcome) async -> PendingRenameReport.Outcome {
            try? await database.discardPendingRename(token: token)
            return outcome
        }
        let listed: [Int64: String]
        do {
            listed = try await database.dbQueue.read { db in
                Dictionary(uniqueKeysWithValues: try Photo.fetchAll(db, keys: moves.map(\.photoID)).compactMap { photo in photo.id.map { ($0, photo.path) } })
            }
        } catch {
            return await done(.unresolved(photos: photoCount, details: ["The catalog could not be read, so it was left as it is. Use Locate… for photos shown as missing."]))
        }
        if moves.allSatisfy({ listed[$0.photoID] == $0.newPath }) { return await done(rollback ? .rollbackFinished(photos: photoCount) : .alreadyConsistent(photos: photoCount)) }
        guard !rollback, moves.allSatisfy({ listed[$0.photoID] == $0.oldPath }) else {
            return await done(.unresolved(photos: photoCount, details: ["The catalog was changed in the meantime, so it was left as it is. Use Locate… for photos shown as missing."]))
        }
        do {
            if isUndo {
                guard let batchID = undoOf else {
                    return await done(.unresolved(photos: photoCount, details: ["The journal does not say which rename was being undone, so the catalog was left as it is."]))
                }
                try await database.revertRenameBatch(
                    LoggedRename(batchID: batchID, createdAt: Date(), moves: moves.map(\.inverse)), pendingToken: token)
            } else {
                try await database.renamePhotos(moves, pendingToken: token)
            }
            return .rolledForward(photos: photoCount)
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            return await done(.unresolved(photos: photoCount, details: ["The files use their new names but the catalog could not be updated (\(reason)). Use Locate… for photos shown as missing."]))
        }
    }
}

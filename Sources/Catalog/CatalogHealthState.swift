import Foundation

// MARK: - Health state

/// What the app currently believes about the open catalog's file. PURE value: `CatalogModel` keeps one and moves it with
/// `CatalogHealthReducer.reduce`.
enum CatalogHealthState: Equatable, Sendable {
    /// Nothing is known to be wrong (also the state before any check has run).
    case healthy
    /// A background or on-demand check is running (entered only from `.healthy` / `.couldNotCheck`).
    case checking
    /// A runtime database call failed with a CORRUPT / NOTADB result code. Nothing is confirmed yet.
    case suspected
    /// A check found damage.
    case damaged(messages: [String], kind: CatalogDamageKind)
    /// The last check could not run (busy, I/O error, ...). Says nothing about the file.
    case couldNotCheck(reason: String)

    /// While the catalog is anything but `.healthy`, backups must not be pruned: an older valid backup may be the only way back.
    var skipsPruning: Bool { self != .healthy }

    /// True for the two states that mean "the catalog may be damaged" (what the alert and the Repair sheet are about).
    var isTroubled: Bool {
        switch self {
        case .suspected, .damaged: return true
        default: return false
        }
    }
}

enum CatalogHealthEvent: Equatable, Sendable {
    case checkStarted
    /// A check ended. `thorough` = `PRAGMA integrity_check` (a quick check cannot clear a suspicion; a thorough one can).
    case checkFinished(CatalogHealthResult, thorough: Bool)
    /// A database call failed; `isCorruption` is `CatalogErrorClassifier.isCorruption(error)`.
    case databaseError(isCorruption: Bool)
}

enum CatalogHealthReducer {
    /// The state after `event`. Rules:
    /// - only a CORRUPT / NOTADB error moves to `.suspected` (any other database error changes nothing), and never out of `.damaged`;
    /// - `.hotJournal` is expected only before the catalog is open, so while the app runs it is `.couldNotCheck`, never damage;
    /// - `.couldNotCheck` never replaces a troubled state and is never damage;
    /// - a quick `.healthy` result ends `.checking`, but leaves `.suspected` / `.damaged` standing (a quick check does not cross-check
    ///   indexes); a thorough `.healthy` clears them.
    static func reduce(_ state: CatalogHealthState, _ event: CatalogHealthEvent) -> CatalogHealthState {
        switch event {
        case .checkStarted:
            switch state {
            case .healthy, .couldNotCheck: return .checking
            default: return state
            }
        case .databaseError(let isCorruption):
            guard isCorruption else { return state }
            switch state {
            case .damaged, .suspected: return state
            default: return .suspected
            }
        case .checkFinished(let result, let thorough):
            switch result {
            case .healthy:
                if thorough || !state.isTroubled { return .healthy }
                return state
            case .couldNotCheck(let reason):
                return state.isTroubled ? state : .couldNotCheck(reason: reason)
            case .damaged(let messages, let kind):
                if kind == .hotJournal {
                    return state.isTroubled ? state : .couldNotCheck(reason: messages.first ?? "A rollback journal is waiting.")
                }
                return .damaged(messages: messages, kind: kind)
            }
        }
    }

    /// True when the user must be told now: the state is troubled and no alert has been shown this session. ONE alert per session, whichever
    /// of the runtime error or the check found it first.
    static func shouldAlert(state: CatalogHealthState, alertedThisSession: Bool) -> Bool {
        state.isTroubled && !alertedThisSession
    }
}

// MARK: - Schedule

/// When the background check runs: at most once a day (a stamp in `AppPreferences`).
enum CatalogHealthSchedule {
    static let interval: TimeInterval = 20 * 3600

    /// Due when never checked, or the last check is at least `interval` ago. A stamp in the future (clock change) counts as due, so a wrong
    /// clock can never switch checking off.
    static func isDue(lastCheck: Date?, now: Date, interval: TimeInterval = CatalogHealthSchedule.interval) -> Bool {
        guard let lastCheck else { return true }
        if lastCheck > now { return true }
        return now.timeIntervalSince(lastCheck) >= interval
    }

    /// The stamp is written only for a check that actually RAN (healthy or damaged): `.couldNotCheck` is retried next launch.
    static func shouldStamp(_ result: CatalogHealthResult) -> Bool {
        switch result {
        case .healthy: return true
        case .damaged(_, let kind): return kind != .hotJournal
        case .couldNotCheck: return false
        }
    }
}

// MARK: - Text

/// Plain-words copy for the health alert, the on-demand check and the Repair sheet. No numbers here are measurements.
enum CatalogHealthMessages {
    static let title = "Catalog Health"

    static let alertMessage = "The catalog may be damaged. Your photos and the edits stored next to them are not affected, but ratings, flags, "
        + "keywords and collections may not be saved correctly. Open Repair\u{2026} to see your options, or choose File \u{25B8} Check Catalog Health\u{2026}."

    /// The alert with no button that opens the sheet (the menu path in words).
    static let alertMessageNoAction = "The catalog may be damaged. Your photos and the edits stored next to them are not affected, but ratings, "
        + "flags, keywords and collections may not be saved correctly. Choose File \u{25B8} Check Catalog Health\u{2026} to see your options."

    static let healthyMessage = "No problems found. The check read the whole catalog file (SQLite\u{2019}s full integrity check) and "
        + "checked that every row points to a row that exists (foreign keys)."

    static func couldNotCheck(reason: String) -> String {
        let text = reason.hasSuffix(".") ? reason : reason + "."
        return "Could not check right now: \(text) This says nothing about the catalog. Try again in a moment."
    }

    /// One plain sentence per damage kind (the check's own message lines are shown below it, verbatim).
    static func finding(kind: CatalogDamageKind) -> String {
        switch kind {
        case .indexOnly:
            return "Some of the catalog\u{2019}s lookup tables (indexes) disagree with its data. The data itself looks intact."
        case .data:
            return "Part of the catalog\u{2019}s data is damaged. Some rows may not be readable."
        case .unreadable:
            return "The catalog file can\u{2019}t be opened as a database."
        case .orphanedRows:
            return "Some rows refer to rows that no longer exist (for example a keyword link whose photo is gone). The file itself is not damaged."
        case .hotJournal:
            return "An unfinished write is waiting in the catalog\u{2019}s journal. Relaunching the app lets SQLite finish or undo it."
        }
    }

    static let healthyFinding = "The file passes SQLite\u{2019}s checks. If the catalog still won\u{2019}t open, the cause is something else "
        + "(for example it was made by a newer version of the app)."

    static func stagedMessage(photoCount: Int, what: String) -> String {
        "Staged: \(what) with \(photoCount) photo\(photoCount == 1 ? "" : "s"). Quit and reopen \(AppInfo.name) to finish. "
            + "Until then nothing has changed, and your current catalog file is kept: after the swap it is saved in the Backups folder as a "
            + "\u{201C}-damaged\u{201D} copy (or \u{201C}-before-restore\u{201D} if it can still be copied)."
    }
}

// MARK: - Repair rules

/// One way out of a damaged catalog, in order of safety.
enum CatalogRepairOption: String, Equatable, Sendable, CaseIterable {
    case restoreBackup
    case quickRepair
    case salvage
    /// Text only: start a fresh catalog by hand.
    case freshStart

    var title: String {
        switch self {
        case .restoreBackup: return "Restore from a backup"
        case .quickRepair: return "Quick repair"
        case .salvage: return "Recover what is readable"
        case .freshStart: return "Last resort: start a new catalog"
        }
    }
}

/// PURE rules for the Repair sheet (what is offered, and what each choice costs, in words).
enum CatalogRepairRules {
    /// The options to show, in order of safety. `hasBackups`: at least one backup passed validation.
    /// - Restore: offered whenever a valid backup exists.
    /// - Quick repair: only for index-only damage (anything else is `.notApplicable` in the engine, which would only waste a run).
    /// - Salvage: whenever there is something to read: not for a hot journal (relaunch first), and for a file that passes every check it is
    ///   hidden (nothing to recover from).
    /// - Fresh start: always (text).
    static func options(for result: CatalogHealthResult?, hasBackups: Bool) -> [CatalogRepairOption] {
        var out: [CatalogRepairOption] = []
        if hasBackups { out.append(.restoreBackup) }
        if case .damaged(_, let kind)? = result {
            if kind == .indexOnly { out.append(.quickRepair) }
            if kind != .hotJournal { out.append(.salvage) }
        }
        out.append(.freshStart)
        return out
    }

    /// What the user loses by choosing each option, in plain words.
    static func consequence(of option: CatalogRepairOption, backupDate: Date? = nil) -> String {
        switch option {
        case .restoreBackup:
            let when = backupDate.map { " from \(DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short))" } ?? ""
            return "Ratings, flags, labels, keywords, collections and people go back to how they were in the backup\(when). Everything you "
                + "changed in the catalog after it is lost, including edits that were queued while a photo\u{2019}s drive was offline. Edits "
                + "stored in the sidecar files next to your photos are not affected."
        case .quickRepair:
            return "Rebuilds the catalog\u{2019}s indexes in a copy and checks the result. No rows are removed. Your current catalog is not "
                + "changed until you quit and reopen the app."
        case .salvage:
            return "Reads every row it can from the damaged file into a new catalog. Rows on damaged pages are lost, and you see what was "
                + "recovered before anything is used. Compare the photo count with what you expect: SQLite cannot tell whether a whole page "
                + "of rows is missing."
        case .freshStart:
            return "Quit the app, move the catalog file out of the way (Show Damaged Catalog in Finder), and reopen: a new empty catalog is "
                + "made. Import your folders again, then use Photo \u{25B8} Library \u{25B8} Metadata \u{25B8} Read Metadata from XMP\u{2026} "
                + "to bring back ratings, labels, keywords, titles and captions where XMP files exist. Pick flags, collections, people and "
                + "stacks cannot be recovered this way."
        }
    }

    /// The line under a salvage result: what the numbers can and cannot say.
    static let salvageCompareNote = "Compare the photo count with what you expect before using this catalog. SQLite can report rows it could "
        + "not read, but it cannot see a whole page that is gone."

    static let restoreNoteNothingElse = "Your photos and their sidecar edits are never changed by a restore or repair."

    /// A backup file's date from its name stamp (`yyyyMMdd-HHmmss`), or nil.
    static func backupDate(fromStamp stamp: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.date(from: stamp)
    }

    /// Display name of a backup kind.
    static func kindName(_ kind: CatalogBackupKind) -> String {
        switch kind {
        case .automatic: return "Daily"
        case .manual: return "Manual"
        case .preMigration: return "Before update"
        case .beforeRestore: return "Before a restore"
        case .damaged: return "Damaged"
        }
    }

    /// Kinds that may be offered as a restore source (a `-damaged` file never is).
    static func isRestorable(_ kind: CatalogBackupKind) -> Bool { kind != .damaged }
}

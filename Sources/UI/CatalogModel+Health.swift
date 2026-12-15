import Foundation
import GRDB

/// The seams of the catalog health check (tests inject; the defaults are the real catalog file and the real checker).
struct CatalogHealthSeams {
    /// The live catalog FILE (never opened by the check itself beyond a separate read-only connection).
    var catalogFilePath: () -> String? = {
        (try? CatalogDatabase.catalogDirectoryURL())?.appendingPathComponent("catalog.sqlite").path
    }
    /// Used only when NO database is open (the file is checked through a second read-only connection).
    var check: @Sendable (_ path: String, _ thorough: Bool) -> CatalogHealthResult = { CatalogHealth.check(atPath: $0, thorough: $1) }
    /// Used whenever the catalog is open: the check runs THROUGH the app's own queue, so app writes wait instead of failing with SQLITE_BUSY
    /// (a second connection would hold a shared lock for the whole check; the app's queue has no busy timeout).
    var checkOpen: @Sendable (_ queue: DatabaseQueue, _ thorough: Bool) -> CatalogHealthResult = { CatalogHealth.check(using: $0, thorough: $1) }
    var now: () -> Date = { Date() }
}

/// Catalog health: the state, the runtime error hook, the daily background check and File ▸ Check Catalog Health… (the engine is
/// `CatalogHealth.swift`; the rules are the pure `CatalogHealthReducer`). Nothing here changes how a database error is otherwise handled.
extension CatalogModel {
    // MARK: Runtime errors

    /// Handles `repairRequested` (the File menu, the alert's Repair… button, the open-failed view). When `blocked` (another sheet is up) the
    /// request is refused with a message and NOTHING is presented or marked busy, so state stays consistent and a later request works.
    func handleRepairRequest(blocked: Bool) {
        guard repairRequested else { return }
        repairRequested = false
        if blocked {
            post(.error(CatalogRepairModel.feedbackTitle, "Close the open sheet first, then try again."))
        } else {
            catalogRepair.begin(initial: knownDamagedResult, thorough: catalogHealth == .suspected, catalog: self)
        }
    }

    /// Called from `refresh()`'s catches and the queued-write catches with the error they already handle. ONLY a CORRUPT / NOTADB error
    /// (`CatalogErrorClassifier.isCorruption`) counts; the first one in a session moves the state to `.suspected` and posts the one alert.
    func noteDatabaseError(_ error: Error) {
        applyHealth(.databaseError(isCorruption: CatalogErrorClassifier.isCorruption(error)))
    }

    /// Moves the state and posts the ONE health alert per session. `alert: false` is for a check the user asked for (the sheet or the
    /// result tells them): it still counts as "told" so nothing repeats later.
    func applyHealth(_ event: CatalogHealthEvent, alert: Bool = true) {
        let new = CatalogHealthReducer.reduce(catalogHealth, event)
        if new != catalogHealth { catalogHealth = new }
        guard CatalogHealthReducer.shouldAlert(state: new, alertedThisSession: healthAlertedThisSession) else { return }
        healthAlertedThisSession = true
        if alert {
            post(Feedback(kind: .error, title: CatalogHealthMessages.title, message: CatalogHealthMessages.alertMessage, action: .openCatalogRepair))
        }
    }

    /// The damaged result the Repair sheet starts from when the state already holds one.
    var knownDamagedResult: CatalogHealthResult? {
        if case .damaged(let messages, let kind) = catalogHealth { return .damaged(messages: messages, kind: kind) }
        return nil
    }

    // MARK: Checks

    /// Runs a check off the main actor on the live file. nil when the catalog's path is unknown. Stamps the daily stamp for a check that ran.
    @discardableResult
    func performHealthCheck(thorough: Bool, alert: Bool = true) async -> CatalogHealthResult? {
        let queue = database?.dbQueue
        let path = healthSeams.catalogFilePath()
        guard queue != nil || path != nil else { return nil }
        applyHealth(.checkStarted, alert: alert)
        let check = healthSeams.check
        let checkOpen = healthSeams.checkOpen
        let result = await Task.detached { () -> CatalogHealthResult in
            if let queue { return checkOpen(queue, thorough) }
            return check(path ?? "", thorough)
        }.value
        applyHealth(.checkFinished(result, thorough: thorough), alert: alert)
        if CatalogHealthSchedule.shouldStamp(result) { preferences.lastCatalogHealthCheck = healthSeams.now() }
        return result
    }

    /// After the catalog has opened: at most once a day, quick check, silent unless damaged. Returns the task (tests await it); nil when not due.
    @discardableResult
    func startBackgroundHealthCheck() -> Task<Void, Never>? {
        guard CatalogHealthSchedule.isDue(lastCheck: preferences.lastCatalogHealthCheck, now: healthSeams.now()) else { return nil }
        return Task { [weak self] in
            // `.healthy` and `.couldNotCheck` are silent (`applyHealth` only alerts for a troubled state); a couldNotCheck is not stamped,
            // so the next launch retries.
            await self?.performHealthCheck(thorough: false)
        }
    }

    /// File ▸ Check Catalog Health…: a thorough check on demand. Healthy is a `.notice`, a check that could not run is a quiet info toast, damage
    /// opens the Repair sheet.
    func checkCatalogHealthOnDemand() async {
        guard !catalogRepairBusy else { return }
        healthCheckInFlight = true
        refreshRepairBusy()
        let ran = await performHealthCheck(thorough: true, alert: false)
        // Released BEFORE a request is made below: the sheet's own request must not find its own check still marked busy.
        healthCheckInFlight = false
        refreshRepairBusy()
        guard let result = ran else {
            post(.error(CatalogHealthMessages.title, "The catalog's location isn't known yet \u{2014} try again in a moment."))
            return
        }
        switch result {
        case .healthy:
            post(.notice(CatalogHealthMessages.title, CatalogHealthMessages.healthyMessage))
        case .couldNotCheck(let reason):
            post(Feedback(kind: .nothingToDo, title: CatalogHealthMessages.title, message: CatalogHealthMessages.couldNotCheck(reason: reason)))
        case .damaged(_, let kind):
            if kind == .hotJournal {
                post(Feedback(kind: .nothingToDo, title: CatalogHealthMessages.title,
                              message: CatalogHealthMessages.couldNotCheck(reason: CatalogHealthMessages.finding(kind: .hotJournal))))
            } else {
                healthAlertedThisSession = true
                repairRequested = true
            }
        }
    }

    /// At launch (never under XCTest): deletes `Repair/run-*` folders an earlier crashed repair left behind, off the main actor.
    func cleanStaleRepairScratch() {
        guard let directory = try? CatalogDatabase.catalogDirectoryURL() else { return }
        Task.detached { CatalogRepairModel.removeStaleScratch(catalogDirectory: directory) }
    }

    /// `catalogRepairBusy` has two writers (the sheet's model and an on-demand check); this ORs them so neither clears the other's claim.
    func refreshRepairBusy() {
        let new = catalogRepair.isBusy || healthCheckInFlight
        if catalogRepairBusy != new { catalogRepairBusy = new }
    }
}

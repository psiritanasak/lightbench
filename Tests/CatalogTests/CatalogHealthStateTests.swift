import GRDB
import XCTest
@testable import PhotoApp

/// The pure parts of the catalog health / repair UI: the state reducer, the daily schedule, the option rules and the copy.
final class CatalogHealthStateTests: XCTestCase {
    private let damagedData = CatalogHealthResult.damaged(messages: ["Page 4: btreeInitPage() returns error code 11"], kind: .data)
    private func reduce(_ state: CatalogHealthState, _ event: CatalogHealthEvent) -> CatalogHealthState { CatalogHealthReducer.reduce(state, event) }

    // MARK: Reducer

    func testOnlyACorruptionErrorSuspects() {
        XCTAssertEqual(reduce(.healthy, .databaseError(isCorruption: false)), .healthy)
        XCTAssertEqual(reduce(.healthy, .databaseError(isCorruption: true)), .suspected)
        XCTAssertEqual(reduce(.couldNotCheck(reason: "busy"), .databaseError(isCorruption: true)), .suspected)
        XCTAssertEqual(reduce(.damaged(messages: ["x"], kind: .data), .databaseError(isCorruption: true)), .damaged(messages: ["x"], kind: .data),
                       "a confirmed state is never softened to a suspicion")
    }

    func testCheckLifecycle() {
        XCTAssertEqual(reduce(.healthy, .checkStarted), .checking)
        XCTAssertEqual(reduce(.suspected, .checkStarted), .suspected, "a troubled state is not hidden behind 'checking'")
        XCTAssertEqual(reduce(.checking, .checkFinished(.healthy, thorough: false)), .healthy)
        XCTAssertEqual(reduce(.checking, .checkFinished(damagedData, thorough: false)), .damaged(messages: ["Page 4: btreeInitPage() returns error code 11"], kind: .data))
    }

    func testQuickHealthyDoesNotClearASuspicionButThoroughDoes() {
        XCTAssertEqual(reduce(.suspected, .checkFinished(.healthy, thorough: false)), .suspected)
        XCTAssertEqual(reduce(.suspected, .checkFinished(.healthy, thorough: true)), .healthy)
        let damaged = CatalogHealthState.damaged(messages: ["x"], kind: .indexOnly)
        XCTAssertEqual(reduce(damaged, .checkFinished(.healthy, thorough: false)), damaged)
        XCTAssertEqual(reduce(damaged, .checkFinished(.healthy, thorough: true)), .healthy)
    }

    func testCouldNotCheckIsNeverDamageAndNeverReplacesTrouble() {
        XCTAssertEqual(reduce(.checking, .checkFinished(.couldNotCheck(reason: "busy"), thorough: false)), .couldNotCheck(reason: "busy"))
        XCTAssertFalse(reduce(.checking, .checkFinished(.couldNotCheck(reason: "busy"), thorough: false)).isTroubled)
        XCTAssertEqual(reduce(.suspected, .checkFinished(.couldNotCheck(reason: "busy"), thorough: true)), .suspected)
    }

    func testHotJournalWhileRunningIsCouldNotCheckNotDamage() {
        let hot = CatalogHealthResult.damaged(messages: ["A hot rollback journal is waiting to be rolled back."], kind: .hotJournal)
        let state = reduce(.checking, .checkFinished(hot, thorough: false))
        XCTAssertFalse(state.isTroubled)
        guard case .couldNotCheck = state else { return XCTFail("expected couldNotCheck, got \(state)") }
    }

    func testPruningIsSkippedUnlessHealthy() {
        XCTAssertFalse(CatalogHealthState.healthy.skipsPruning)
        for state in [CatalogHealthState.checking, .suspected, .damaged(messages: [], kind: .data), .couldNotCheck(reason: "x")] {
            XCTAssertTrue(state.skipsPruning, "\(state)")
        }
    }

    func testAlertOncePerSession() {
        XCTAssertTrue(CatalogHealthReducer.shouldAlert(state: .suspected, alertedThisSession: false))
        XCTAssertFalse(CatalogHealthReducer.shouldAlert(state: .suspected, alertedThisSession: true))
        XCTAssertTrue(CatalogHealthReducer.shouldAlert(state: .damaged(messages: [], kind: .data), alertedThisSession: false))
        for state in [CatalogHealthState.healthy, .checking, .couldNotCheck(reason: "busy")] {
            XCTAssertFalse(CatalogHealthReducer.shouldAlert(state: state, alertedThisSession: false), "\(state) never alerts")
        }
    }

    // MARK: Schedule

    func testDailyScheduleAndTheStamp() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(CatalogHealthSchedule.isDue(lastCheck: nil, now: now))
        XCTAssertFalse(CatalogHealthSchedule.isDue(lastCheck: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(CatalogHealthSchedule.isDue(lastCheck: now.addingTimeInterval(-CatalogHealthSchedule.interval), now: now))
        XCTAssertTrue(CatalogHealthSchedule.isDue(lastCheck: now.addingTimeInterval(3600), now: now), "a stamp in the future must not switch checks off")
        XCTAssertTrue(CatalogHealthSchedule.shouldStamp(.healthy))
        XCTAssertTrue(CatalogHealthSchedule.shouldStamp(damagedData))
        XCTAssertFalse(CatalogHealthSchedule.shouldStamp(.couldNotCheck(reason: "busy")), "retried next launch")
        XCTAssertFalse(CatalogHealthSchedule.shouldStamp(.damaged(messages: [], kind: .hotJournal)))
    }

    func testStampPreferenceIsSchemaTolerant() throws {
        let name = "CatalogHealthStateTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertNil(prefs.lastCatalogHealthCheck)
        defaults.set("yesterday", forKey: AppPreferences.Key.lastCatalogHealthCheck)
        XCTAssertNil(prefs.lastCatalogHealthCheck, "a wrong type reads as never checked")
        defaults.set(Double.infinity, forKey: AppPreferences.Key.lastCatalogHealthCheck)
        XCTAssertNil(prefs.lastCatalogHealthCheck)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        prefs.lastCatalogHealthCheck = date
        XCTAssertEqual(prefs.lastCatalogHealthCheck, date)
        prefs.lastCatalogHealthCheck = nil
        XCTAssertNil(prefs.lastCatalogHealthCheck)
    }

    // MARK: Option rules

    func testOptionsAreInOrderOfSafety() {
        XCTAssertEqual(CatalogRepairRules.options(for: .damaged(messages: [], kind: .indexOnly), hasBackups: true),
                       [.restoreBackup, .quickRepair, .salvage, .freshStart])
        XCTAssertEqual(CatalogRepairRules.options(for: damagedData, hasBackups: true), [.restoreBackup, .salvage, .freshStart])
        XCTAssertEqual(CatalogRepairRules.options(for: damagedData, hasBackups: false), [.salvage, .freshStart])
        XCTAssertEqual(CatalogRepairRules.options(for: .damaged(messages: [], kind: .unreadable), hasBackups: true), [.restoreBackup, .salvage, .freshStart])
    }

    func testQuickRepairOnlyForIndexDamageAndSalvageNeverForAHotJournal() {
        for kind in [CatalogDamageKind.data, .unreadable, .orphanedRows, .hotJournal] {
            XCTAssertFalse(CatalogRepairRules.options(for: .damaged(messages: [], kind: kind), hasBackups: true).contains(.quickRepair), "\(kind)")
        }
        XCTAssertFalse(CatalogRepairRules.options(for: .damaged(messages: [], kind: .hotJournal), hasBackups: true).contains(.salvage))
    }

    func testHealthyOrUnknownFindingOffersNoRepairButStillRestoreAndFreshStart() {
        for result in [CatalogHealthResult.healthy, .couldNotCheck(reason: "busy"), nil] {
            XCTAssertEqual(CatalogRepairRules.options(for: result, hasBackups: true), [.restoreBackup, .freshStart])
            XCTAssertEqual(CatalogRepairRules.options(for: result, hasBackups: false), [.freshStart])
        }
    }

    // MARK: Copy

    func testConsequencesAreHonest() {
        let restore = CatalogRepairRules.consequence(of: .restoreBackup)
        XCTAssertTrue(restore.contains("lost"))
        XCTAssertTrue(restore.contains("sidecar"))
        XCTAssertTrue(restore.contains("offline"), "queued offline edits after the backup are lost")
        XCTAssertTrue(CatalogRepairRules.consequence(of: .salvage).contains("photo count"))
        XCTAssertTrue(CatalogRepairRules.salvageCompareNote.contains("cannot see"))
        XCTAssertTrue(CatalogRepairRules.consequence(of: .freshStart).contains("Read Metadata from XMP"))
        XCTAssertTrue(CatalogRepairRules.consequence(of: .quickRepair).contains("not changed until"))
    }

    func testStagedMessageSaysTheDamagedFileIsKeptUntilRelaunch() {
        let text = CatalogHealthMessages.stagedMessage(photoCount: 1, what: "a recovered catalog")
        XCTAssertTrue(text.contains("1 photo."))
        XCTAssertTrue(text.contains("Quit and reopen"))
        XCTAssertTrue(text.contains("-damaged"))
        XCTAssertTrue(text.contains("nothing has changed"))
        XCTAssertTrue(text.contains("between now and the relaunch"))
        XCTAssertTrue(text.contains("lost when the staged file is swapped in"), "changes made after staging are lost by the swap")
    }

    func testHealthyMessageSaysWhatWasChecked() {
        XCTAssertTrue(CatalogHealthMessages.healthyMessage.contains("integrity"))
        XCTAssertTrue(CatalogHealthMessages.healthyMessage.contains("foreign keys"))
        XCTAssertTrue(CatalogHealthMessages.couldNotCheck(reason: "database is locked").hasPrefix("Could not check right now: database is locked."))
    }

    func testBackupStampParsesAndKindsAreNamed() {
        XCTAssertNotNil(CatalogRepairRules.backupDate(fromStamp: "20261215-101500"))
        XCTAssertNil(CatalogRepairRules.backupDate(fromStamp: "nonsense"))
        XCTAssertFalse(CatalogRepairRules.isRestorable(.damaged))
        for kind in CatalogBackupKind.allCases { XCTAssertFalse(CatalogRepairRules.kindName(kind).isEmpty) }
    }

    func testFeedbackActionTitle() {
        XCTAssertEqual(FeedbackAction.openCatalogRepair.title, "Repair\u{2026}")
    }
}

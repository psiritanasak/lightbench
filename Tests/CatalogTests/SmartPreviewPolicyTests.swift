import XCTest
@testable import PhotoApp

/// Smart Previews batch 5, the pure pieces: settings, targets, the build decision, the queue state machine, eviction, the availability
/// snapshot, badges, the filter, the menu gates, the spool cleanup guard and the two feedback builders.
final class SmartPreviewPolicyTests: XCTestCase {
    // MARK: Fixtures

    private func photo(_ id: Int64, path: String? = nil, master: Int64? = nil, key: String? = nil) -> Photo {
        Photo(id: id, path: path ?? "/p/\(id).jpg", filename: "\(id).jpg", fileSize: nil, importedAt: Date(timeIntervalSince1970: 0),
              masterId: master, versionKey: key, versionName: key == nil ? nil : "Copy 1")
    }

    private func record(_ owner: Int64, bytes: Int64, built: TimeInterval, format: Int = SmartPreviewRecord.currentFormatVersion) -> SmartPreviewRecord {
        SmartPreviewRecord(
            photoId: owner, cacheKey: String(repeating: "a", count: 64), fileSize: 100, mtime: 50, pixelWidth: 10, pixelHeight: 10,
            longEdge: 10, formatVersion: format, decoderVersion: "imageio", colorSpace: "displayP3", bytes: bytes,
            orientationBaked: true, builtAt: Date(timeIntervalSince1970: built))
    }

    private func target(_ id: Int64) -> SmartPreviewTarget { SmartPreviewTarget(ownerID: id, path: "/p/\(id).jpg", filename: "\(id).jpg") }

    // MARK: Settings and preferences

    func testSettingsNormalizeToTheDefaults() {
        XCTAssertEqual(SmartPreviewSettings.normalizedLongEdge(3200), 3200)
        XCTAssertEqual(SmartPreviewSettings.normalizedLongEdge(1234), 2560)
        XCTAssertEqual(SmartPreviewSettings.normalizedCapMB(0), 0, "0 = no limit is a real choice")
        XCTAssertEqual(SmartPreviewSettings.normalizedCapMB(77), 5120)
        XCTAssertEqual(SmartPreviewSettings.capBytes(megabytes: 1024), 1_073_741_824)
        XCTAssertEqual(SmartPreviewSettings.capBytes(megabytes: -5), 0)
        XCTAssertEqual(SmartPreviewSettings.capTitle(megabytes: 0), "No limit")
        XCTAssertEqual(SmartPreviewSettings.capTitle(megabytes: 2048), "2 GB")
    }

    func testPreferencesAreSchemaTolerantAndOffByDefault() throws {
        let name = "SmartPreviewPrefs-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let prefs = AppPreferences(defaults: suite)
        XCTAssertFalse(prefs.smartPreviewsBuildOnImport, "build-on-import is opt-in")
        XCTAssertEqual(prefs.smartPreviewLongEdge, 2560)
        XCTAssertEqual(prefs.smartPreviewCapMegabytes, 5120)
        suite.set("wide", forKey: AppPreferences.Key.smartPreviewLongEdge)
        suite.set(7, forKey: AppPreferences.Key.smartPreviewCapMegabytes)
        suite.set("yes", forKey: AppPreferences.Key.smartPreviewsBuildOnImport)
        XCTAssertEqual(prefs.smartPreviewLongEdge, 2560)
        XCTAssertEqual(prefs.smartPreviewCapMegabytes, 5120)
        XCTAssertFalse(prefs.smartPreviewsBuildOnImport)
        prefs.smartPreviewLongEdge = 2048
        prefs.smartPreviewCapMegabytes = 0
        prefs.smartPreviewsBuildOnImport = true
        XCTAssertEqual(prefs.smartPreviewLongEdge, 2048)
        XCTAssertEqual(prefs.smartPreviewCapMegabytes, 0)
        XCTAssertTrue(prefs.smartPreviewsBuildOnImport)
        prefs.smartPreviewLongEdge = 999
        XCTAssertEqual(prefs.smartPreviewLongEdge, 2560, "a setter never stores a value that is not a choice")
    }

    // MARK: Targets and the build decision

    func testTargetsShareOnePreviewPerMasterAndSkipIdlessPhotos() {
        let master = photo(1)
        let copy = photo(5, path: master.path, master: 1, key: "v2")
        var idless = photo(9)
        idless.id = nil
        let targets = SmartPreviewTarget.targets(of: [master, copy, photo(2), idless])
        XCTAssertEqual(targets.map(\.ownerID), [1, 2])
    }

    func testBuildDecisionRules() {
        let fresh = record(1, bytes: 10, built: 0)
        let original = (size: Int64(100), mtime: 50.0)
        func decide(_ existing: SmartPreviewRecord?, intact: Bool = true, original: (size: Int64, mtime: Double)? = original,
                    availability: OriginalAvailability = .reachable) -> SmartPreviewBuildDecision {
            SmartPreviewBuildPlan.decide(existing: existing, previewFileIntact: intact, original: original, availability: availability)
        }
        XCTAssertEqual(decide(fresh), .alreadyCurrent)
        XCTAssertEqual(decide(nil), .build)
        XCTAssertEqual(decide(fresh, intact: false), .build, "a damaged preview file is rebuilt")
        XCTAssertEqual(decide(fresh, original: (size: 101, mtime: 50)), .build, "the original changed size")
        XCTAssertEqual(decide(fresh, original: (size: 100, mtime: 99)), .build, "the original changed mtime")
        XCTAssertEqual(decide(record(1, bytes: 10, built: 0, format: 0)), .build, "an older format is rebuilt")
        XCTAssertEqual(decide(fresh, availability: .unreachable(.volumeOffline)), .originalUnavailable)
        XCTAssertEqual(decide(fresh, availability: .unreachable(.fileMissing)), .originalUnavailable)
        XCTAssertEqual(decide(nil, original: nil), .unreadable)
        XCTAssertEqual(decide(nil, original: nil, availability: .unreachable(.timedOut)), .originalUnavailable, "unreachable wins over unreadable")
    }

    func testBuildOnImportNeedsThePreferenceAndNewPhotos() {
        XCTAssertTrue(SmartPreviewAutoBuild.shouldBuild(preferenceOn: true, addedPhotoCount: 3))
        XCTAssertFalse(SmartPreviewAutoBuild.shouldBuild(preferenceOn: false, addedPhotoCount: 3))
        XCTAssertFalse(SmartPreviewAutoBuild.shouldBuild(preferenceOn: true, addedPhotoCount: 0))
    }

    // MARK: Queue state machine

    func testQueueRunsOneJobAtATimeInOrderAndCountsOutcomes() {
        var state = SmartPreviewQueueState()
        XCTAssertEqual(state.enqueue([target(1), target(2), target(3)]), 3)
        XCTAssertEqual(state.phase, .running)
        XCTAssertEqual(state.next()?.ownerID, 1)
        XCTAssertNil(state.next(), "one in flight: no second job")
        state.finish(.built)
        XCTAssertEqual(state.next()?.ownerID, 2)
        state.finish(.alreadyCurrent)
        XCTAssertEqual(state.next()?.ownerID, 3)
        state.finish(.failed("x"))
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual([state.built, state.alreadyCurrent, state.failures.count, state.completed], [1, 1, 1, 3])
        XCTAssertTrue(state.hasFinishedRun)
    }

    func testQueueDeduplicatesWaitingAndInFlightJobs() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1), target(2)])
        _ = state.next()
        XCTAssertEqual(state.enqueue([target(1), target(2), target(3)]), 1, "1 is in flight, 2 is waiting")
        XCTAssertEqual(state.total, 3)
    }

    func testPauseHandsOutNoJobAndResumeContinues() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1), target(2)])
        _ = state.next()
        state.pause()
        state.finish(.built)
        XCTAssertNil(state.next(), "paused")
        XCTAssertEqual(state.phase, .paused)
        XCTAssertTrue(state.isBusy)
        state.resume()
        XCTAssertEqual(state.next()?.ownerID, 2)
        state.finish(.built)
        XCTAssertEqual(state.phase, .idle)
    }

    func testPausingDuringTheLastJobGoesIdleWhenItFinishes() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1)])
        _ = state.next()
        state.pause()
        state.finish(.built)
        XCTAssertEqual(state.phase, .idle, "nothing left: no stuck paused queue")
        XCTAssertFalse(state.isBusy)
        XCTAssertTrue(state.hasFinishedRun)
    }

    func testResumeOfAnEmptyPausedQueueGoesIdle() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1)])
        state.pause()
        state.cancel()
        XCTAssertEqual(state.phase, .idle)
        state.resume()
        XCTAssertEqual(state.phase, .idle)
    }

    func testEnqueueAfterCancelWhileAJobIsInFlightClearsTheStoppedFlag() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1), target(2)])
        _ = state.next()
        state.cancel()
        XCTAssertTrue(state.wasCancelled)
        XCTAssertEqual(state.enqueue([target(5)]), 1)
        XCTAssertFalse(state.wasCancelled, "new work: the run is no longer stopping")
        XCTAssertEqual(state.droppedByCancel, 0)
        state.finish(.built)
        XCTAssertEqual(state.next()?.ownerID, 5)
        state.finish(.built)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(SmartPreviewFeedback.summary(state, automatic: false)?.kind, .done)
        XCTAssertTrue(ActivityItem.buildingSmartPreviews(done: 0, total: 1, paused: false, stopping: state.wasCancelled).canCancel)
    }

    func testCancelRemovesTheDroppedJobsFromTheTotalSoDoneCanReachIt() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1), target(2), target(3)])
        _ = state.next()
        state.cancel()
        XCTAssertEqual(state.total, 1, "only the job in flight remains")
        state.enqueue([target(7)])
        XCTAssertEqual(state.total, 2)
        state.finish(.built)
        _ = state.next()
        state.finish(.built)
        XCTAssertEqual(state.completed, state.total)
        XCTAssertEqual(state.progress, .steps(done: 2, total: 2))
    }

    func testAnEnqueueThatAddsNothingKeepsTheStoppedFlag() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1), target(2)])
        _ = state.next()
        state.cancel()
        XCTAssertEqual(state.enqueue([target(1)]), 0)
        XCTAssertTrue(state.wasCancelled)
    }

    func testCancelDropsWaitingJobsButTheJobInFlightIsCounted() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1), target(2), target(3)])
        _ = state.next()
        state.cancel()
        XCTAssertEqual(state.droppedByCancel, 2)
        XCTAssertTrue(state.wasCancelled)
        XCTAssertTrue(state.isBusy, "the job in flight is not interrupted")
        XCTAssertNil(state.next())
        state.finish(.built)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(state.built, 1)
    }

    func testCancelWithNothingInFlightEndsTheRunAtOnce() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1)])
        state.pause()
        state.cancel()
        XCTAssertEqual(state.phase, .idle)
        XCTAssertTrue(state.hasFinishedRun)
    }

    func testANewRunStartsWithFreshCounters() {
        var state = SmartPreviewQueueState()
        state.enqueue([target(1)])
        _ = state.next()
        state.finish(.failed("boom"))
        state.enqueue([target(2)])
        XCTAssertEqual(state.total, 1)
        XCTAssertTrue(state.failures.isEmpty)
        XCTAssertFalse(state.wasCancelled)
    }

    // MARK: Eviction

    func testEvictionRemovesTheOldestFirstUntilItFits() {
        let records = [record(1, bytes: 40, built: 300), record(2, bytes: 40, built: 100), record(3, bytes: 40, built: 200)]
        XCTAssertEqual(SmartPreviewEviction.plan(records: records, capBytes: 90), [2])
        XCTAssertEqual(SmartPreviewEviction.plan(records: records, capBytes: 50), [2, 3])
        XCTAssertEqual(SmartPreviewEviction.plan(records: records, capBytes: 120), [], "exactly at the cap is fine")
        XCTAssertEqual(SmartPreviewEviction.plan(records: records, capBytes: 0), [], "0 = no limit")
    }

    func testEvictionSkipsProtectedOwnersEvenIfItStaysOverTheCap() {
        let records = [record(1, bytes: 40, built: 100), record(2, bytes: 40, built: 200)]
        XCTAssertEqual(SmartPreviewEviction.plan(records: records, capBytes: 30, protected: [1]), [2])
        XCTAssertEqual(SmartPreviewEviction.plan(records: records, capBytes: 30, protected: [1, 2]), [])
    }

    func testEvictionTieBreaksByOwnerID() {
        let records = [record(9, bytes: 10, built: 5), record(4, bytes: 10, built: 5)]
        XCTAssertEqual(SmartPreviewEviction.plan(records: records, capBytes: 10), [4])
    }

    // MARK: Snapshot, badges, volumes

    func testBadgesFollowOfflineAndPreview() {
        let a = photo(1), b = photo(2), c = photo(3), d = photo(4)
        let snapshot = SmartPreviewSnapshot(offlinePhotoIDs: [1, 2], previewOwnerIDs: [1, 3], pending: [:])
        XCTAssertEqual(snapshot.badge(for: a), .offlinePreview)
        XCTAssertEqual(snapshot.badge(for: b), .offline)
        XCTAssertEqual(snapshot.badge(for: c), .preview)
        XCTAssertNil(snapshot.badge(for: d))
        XCTAssertEqual(SmartPreviewBadge.offline.title, "Offline")
        XCTAssertEqual(SmartPreviewBadge.preview.title, "Preview")
    }

    func testAVirtualCopyUsesItsMastersPreviewButItsOwnOfflineState() {
        let copy = photo(7, path: "/p/1.jpg", master: 1, key: "v2")
        let snapshot = SmartPreviewSnapshot(offlinePhotoIDs: [7], previewOwnerIDs: [1], pending: [:])
        XCTAssertEqual(snapshot.badge(for: copy), .offlinePreview)
        XCTAssertEqual(snapshot.protectedOwners(photos: [copy]), [1])
    }

    func testPendingStatusIsLookedUpByEditKey() {
        let p = photo(1)
        let snapshot = SmartPreviewSnapshot(pending: [p.editKey: .conflict])
        XCTAssertEqual(snapshot.pendingStatus(for: p), .conflict)
        XCTAssertNil(snapshot.pendingStatus(for: photo(2)))
        XCTAssertTrue(PendingEditStatus.conflict.needsAttention)
        XCTAssertTrue(PendingEditStatus.needsReconnect.needsAttention)
        XCTAssertFalse(PendingEditStatus.queued.needsAttention)
        XCTAssertEqual(Set(PendingEditStatus.allCases.map(\.chipTitle)).count, PendingEditStatus.allCases.count)
    }

    func testVolumeProbePlanAsksOneQuestionPerMountedVolumeAndNeverAboutTheStartupVolume() {
        let paths = ["/Users/a/1.jpg", "/Volumes/Card/a.jpg", "/Volumes/Card/b.jpg", "/Volumes/Work/c.jpg", "/Volumes/Work/d.jpg"]
        let reps = OfflineVolumeProbePlan.representatives(paths: paths)
        XCTAssertEqual(reps.map(\.volume), ["/Volumes/Card", "/Volumes/Work"])
        XCTAssertEqual(reps.map(\.path), ["/Volumes/Card/a.jpg", "/Volumes/Work/c.jpg"])
        let offline = OfflineVolumeProbePlan.offlineVolumes(answers: [
            "/Volumes/Card": .unreachable(.volumeOffline), "/Volumes/Work": .unreachable(.fileMissing)])
        XCTAssertEqual(offline, ["/Volumes/Card"], "a missing file on a mounted volume is not an offline drive")
        XCTAssertEqual(OfflineVolumeProbePlan.offlineVolumes(answers: ["/Volumes/X": .unreachable(.timedOut)]), ["/Volumes/X"])
        let photos = [photo(1, path: paths[0]), photo(2, path: paths[1]), photo(3, path: paths[3])]
        XCTAssertEqual(OfflineVolumeProbePlan.offlinePhotoIDs(photos: photos, offlineVolumes: offline), [2])
        XCTAssertEqual(OfflineVolumeProbePlan.offlinePhotoIDs(photos: photos, offlineVolumes: []), [])
    }

    // MARK: Filter

    func testAvailabilityFilterMatchesAndComposesWithApply() {
        let photos = [photo(1), photo(2), photo(3)]
        let snapshot = SmartPreviewSnapshot(offlinePhotoIDs: [2], previewOwnerIDs: [1, 2], pending: [:])
        func ids(_ filter: LibraryAvailabilityFilter) -> [Int64] {
            LibraryFilterSort.apply(
                to: photos, sort: .dateOldest, minimumRating: 0, flagFilter: .all, searchText: "",
                availabilityFilter: filter, availability: snapshot).compactMap(\.id)
        }
        XCTAssertEqual(ids(.all), [1, 2, 3])
        XCTAssertEqual(ids(.hasSmartPreview), [1, 2])
        XCTAssertEqual(ids(.offline), [2])
    }

    func testFilterStateCountsTheAvailabilityFilterInsideTheFiltersMenu() {
        var state = LibraryFilterState()
        XCTAssertFalse(state.isActive)
        state.availabilityFilter = .offline
        XCTAssertTrue(state.isAvailabilityActive)
        XCTAssertEqual(state.activeCount, 1)
        XCTAssertEqual(state.menuFilterCount, 1)
        state.searchText = "x"
        XCTAssertEqual(state.activeCount, state.menuFilterCount + 1, "search is the only one outside the menu")
    }

    func testFilterBarLayoutReservesWidthForTheAvailabilityPopUpOnlyWhenShown() {
        typealias L = LibraryFilterBarLayout
        XCTAssertEqual(L.fullRowWidth(showsPeople: false, showsAvailability: true) - L.fullRowWidth(showsPeople: false),
                       L.availabilityWidth + L.spacing)
        let wide = L.fullRowWidth(showsPeople: false, showsAvailability: true)
        XCTAssertEqual(L.mode(forWidth: wide, showsPeople: false, showsAvailability: true), .full)
        XCTAssertEqual(L.mode(forWidth: wide - 0.5, showsPeople: false, showsAvailability: true), .collapsed)
        XCTAssertEqual(L.mode(forWidth: wide - 0.5, showsPeople: false), .full, "without the pop-up the same width still fits")
    }

    // MARK: Menu gates

    func testGateRulesForBuildExportAndMerge() {
        XCTAssertTrue(SmartPreviewGate.canBuild(visibleCount: 3, offlineCount: 2))
        XCTAssertFalse(SmartPreviewGate.canBuild(visibleCount: 3, offlineCount: 3), "nothing reachable to build from")
        XCTAssertFalse(SmartPreviewGate.canBuild(visibleCount: 0, offlineCount: 0))
        XCTAssertTrue(SmartPreviewGate.canExport(visibleCount: 3, offlineCount: 2), "the reachable ones export; the rest are reported")
        XCTAssertFalse(SmartPreviewGate.canExport(visibleCount: 3, offlineCount: 3))
        XCTAssertTrue(SmartPreviewGate.canExport(visibleCount: 0, offlineCount: 0))
        XCTAssertTrue(SmartPreviewGate.canMerge(offlineCount: 0))
        XCTAssertFalse(SmartPreviewGate.canMerge(offlineCount: 1))
    }

    private var library: PhotoActionContext { PhotoActionContext(mode: .library, hasCopiedSettings: true, hasOpenImage: true, hasCollections: true) }

    private func enabled(_ action: PhotoActionID, _ target: PhotoActionTarget, _ context: PhotoActionContext? = nil) -> Bool {
        PhotoActionMenu.isEnabled(action, target: target, context: context ?? library)
    }

    func testOfflineTargetsGateExportAndMergeThroughTheOneModelRule() {
        let none = PhotoActionTarget(count: 3, visibleCount: 3, virtualCopyCount: 3)
        var some = none
        some.offlineCount = 1
        var all = none
        all.offlineCount = 3
        for action in [PhotoActionID.export, .mergeHDR, .mergePanorama, .mergeFocusStack] { XCTAssertTrue(enabled(action, none), "\(action)") }
        XCTAssertTrue(enabled(.export, some))
        XCTAssertFalse(enabled(.mergeHDR, some))
        XCTAssertFalse(enabled(.mergePanorama, some))
        XCTAssertFalse(enabled(.mergeFocusStack, some))
        XCTAssertFalse(enabled(.export, all))
        XCTAssertFalse(enabled(.mergeHDR, all))
    }

    func testBuildAndDiscardRules() {
        let target = PhotoActionTarget(count: 2, visibleCount: 2, virtualCopyCount: 2)
        XCTAssertTrue(enabled(.buildSmartPreviews, target))
        XCTAssertTrue(enabled(.discardSmartPreviews, target))
        var allOffline = target
        allOffline.offlineCount = 2
        XCTAssertFalse(enabled(.buildSmartPreviews, allOffline))
        XCTAssertTrue(enabled(.discardSmartPreviews, allOffline))
        var openOffline = target
        openOffline.offlineCount = 1
        openOffline.isOpenPhoto = true
        XCTAssertFalse(enabled(.discardSmartPreviews, openOffline), "that preview is what the Editor shows")
        XCTAssertFalse(enabled(.discardSmartPreviews, target, { var c = library; c.smartPreviewQueueBusy = true; return c }()))
        XCTAssertTrue(enabled(.buildSmartPreviews, target, { var c = library; c.smartPreviewQueueBusy = true; return c }()),
                      "more work can join a running queue")
        for busy in [\PhotoActionContext.renameWorking, \.renameInProgress, \.trashBusy, \.mergeBusy, \.fileToolBusy, \.loadInFlight] {
            var context = library
            context[keyPath: busy] = true
            XCTAssertFalse(enabled(.buildSmartPreviews, target, context), "\(busy)")
        }
        var cull = library
        cull.mode = .cull
        XCTAssertFalse(enabled(.buildSmartPreviews, target, cull))
        XCTAssertFalse(enabled(.discardSmartPreviews, target, cull))
        var editor = library
        editor.mode = .editor
        XCTAssertFalse(enabled(.buildSmartPreviews, target, editor))
        XCTAssertFalse(enabled(.discardSmartPreviews, .empty))
    }

    func testTheNewItemsAreInTheLayoutAndTheTitlesAreStable() {
        XCTAssertEqual(PhotoActionMenu.title(.buildSmartPreviews), "Build Smart Previews")
        XCTAssertEqual(PhotoActionMenu.title(.discardSmartPreviews), "Discard Smart Previews")
        XCTAssertTrue(PhotoActionMenu.layout.contains([.buildSmartPreviews, .discardSmartPreviews]))
        let target = PhotoActionTarget(count: 1, visibleCount: 1, virtualCopyCount: 1)
        let rows = PhotoActionMenu.entries(target: target, context: library).flatMap { $0 }.map(\.action)
        XCTAssertTrue(rows.contains(.buildSmartPreviews) && rows.contains(.discardSmartPreviews))
    }

    // MARK: Spool cleanup guard

    func testOrphanCleanupNeverRunsAfterARestoreOrUnderTests() {
        XCTAssertTrue(SpoolCleanupPolicy.shouldCleanOrphans(restoreReport: nil, isRunningUnderXCTest: false))
        XCTAssertFalse(SpoolCleanupPolicy.shouldCleanOrphans(restoreReport: .restored(photoCount: 3), isRunningUnderXCTest: false))
        XCTAssertFalse(SpoolCleanupPolicy.shouldCleanOrphans(restoreReport: .failed("x"), isRunningUnderXCTest: false))
        XCTAssertFalse(SpoolCleanupPolicy.shouldCleanOrphans(restoreReport: nil, isRunningUnderXCTest: true))
    }

    // MARK: Feedback

    private let key1 = "/p/1.jpg"
    private let key2 = "/p/2.jpg"

    func testOfflineEditsConflictAndReconnectAreAlertsAndASavedSetIsAToast() {
        let report = OfflineEditsFeedback.make(outcomes: [
            key1: .conflict(.diskChanged), key2: .flushed, "/p/3.jpg": .needsReconnect, "/p/4.jpg": .waitingForOriginal
        ], alreadyAnnounced: [], manual: false)
        let kinds = report.feedback.map(\.kind)
        XCTAssertTrue(kinds.contains(.incomplete), "conflict / needs-reconnect: not written is an alert")
        XCTAssertTrue(kinds.contains(.done))
        XCTAssertEqual(report.feedback.first { $0.kind == .incomplete }?.presentation, .alert)
        XCTAssertEqual(report.feedback.first { $0.kind == .done }?.presentation, .toast)
        let alert = report.feedback.first { $0.kind == .incomplete }?.message ?? ""
        XCTAssertTrue(alert.contains("1.jpg") && alert.contains("3.jpg"))
    }

    func testAnAutomaticPassDoesNotRepeatAProblemItAlreadyAnnounced() {
        let first = OfflineEditsFeedback.make(outcomes: [key1: .conflict(.diskChanged)], alreadyAnnounced: [], manual: false)
        XCTAssertEqual(first.feedback.count, 1)
        let second = OfflineEditsFeedback.make(outcomes: [key1: .conflict(.diskChanged)], alreadyAnnounced: first.announced, manual: false)
        XCTAssertTrue(second.feedback.isEmpty)
        let manual = OfflineEditsFeedback.make(outcomes: [key1: .conflict(.diskChanged)], alreadyAnnounced: first.announced, manual: true)
        XCTAssertEqual(manual.feedback.count, 1, "a manual check always reports")
    }

    func testAPassThatOnlyWaitsIsSilentUnlessManual() {
        let outcomes: [String: PendingEditOutcome] = [key1: .waitingForOriginal]
        XCTAssertTrue(OfflineEditsFeedback.make(outcomes: outcomes, alreadyAnnounced: [], manual: false).feedback.isEmpty)
        let manual = OfflineEditsFeedback.make(outcomes: outcomes, alreadyAnnounced: [], manual: true).feedback
        XCTAssertEqual(manual.map(\.kind), [.nothingToDo])
        XCTAssertEqual(OfflineEditsFeedback.make(outcomes: [:], alreadyAnnounced: [], manual: true).feedback.map(\.kind), [.nothingToDo])
        XCTAssertTrue(OfflineEditsFeedback.make(outcomes: [:], alreadyAnnounced: [], manual: false).feedback.isEmpty)
    }

    func testAFailedWriteIsAnAlert() {
        let report = OfflineEditsFeedback.make(outcomes: [key1: .failed("disk full")], alreadyAnnounced: [], manual: false)
        XCTAssertEqual(report.feedback.map(\.kind), [.incomplete])
        XCTAssertTrue(report.feedback[0].message.contains("disk full"))
    }

    func testBuildSummaryKinds() {
        func run(built: Int = 0, current: Int = 0, offline: Int = 0, failed: [String] = [], cancel: Bool = false) -> SmartPreviewQueueState {
            var state = SmartPreviewQueueState()
            let total = built + current + offline + failed.count + (cancel ? 1 : 0)
            state.enqueue((0..<max(total, 1)).map { target(Int64($0 + 1)) })
            for _ in 0..<built { _ = state.next(); state.finish(.built) }
            for _ in 0..<current { _ = state.next(); state.finish(.alreadyCurrent) }
            for _ in 0..<offline { _ = state.next(); state.finish(.originalUnavailable) }
            for message in failed { _ = state.next(); state.finish(.failed(message)) }
            if cancel { state.cancel() }
            return state
        }
        XCTAssertEqual(SmartPreviewFeedback.summary(run(built: 3), automatic: false)?.kind, .done)
        XCTAssertEqual(SmartPreviewFeedback.summary(run(current: 2), automatic: false)?.kind, .nothingToDo)
        XCTAssertEqual(SmartPreviewFeedback.summary(run(built: 2, offline: 1), automatic: false)?.kind, .incomplete)
        XCTAssertEqual(SmartPreviewFeedback.summary(run(built: 2, failed: ["bad"]), automatic: false)?.kind, .incomplete)
        XCTAssertEqual(SmartPreviewFeedback.summary(run(built: 1, cancel: true), automatic: false)?.kind, .warning)
        XCTAssertEqual(SmartPreviewFeedback.summary(run(built: 1, failed: ["bad"]), automatic: false)?.presentation, .alert)
        XCTAssertTrue(SmartPreviewFeedback.summary(run(built: 1, failed: ["bad"]), automatic: false)?.message.contains("bad") ?? false)
    }

    func testAnAutomaticRunIsSilentOnSuccessButNeverHidesAProblem() {
        func state(_ outcome: SmartPreviewQueueState.Outcome) -> SmartPreviewQueueState {
            var state = SmartPreviewQueueState()
            state.enqueue([target(1)])
            _ = state.next()
            state.finish(outcome)
            return state
        }
        XCTAssertNil(SmartPreviewFeedback.summary(state(.built), automatic: true))
        XCTAssertNil(SmartPreviewFeedback.summary(state(.alreadyCurrent), automatic: true))
        XCTAssertEqual(SmartPreviewFeedback.summary(state(.failed("x")), automatic: true)?.kind, .incomplete)
        XCTAssertEqual(SmartPreviewFeedback.summary(state(.originalUnavailable), automatic: true)?.kind, .incomplete)
    }

    func testTheActivityRowShowsProgressAndOffersCancelUntilStopping() {
        let running = ActivityItem.buildingSmartPreviews(done: 2, total: 5, paused: false, stopping: false)
        XCTAssertEqual(running.kind, .smartPreviews)
        XCTAssertEqual(running.progress, .steps(done: 2, total: 5))
        XCTAssertTrue(running.canCancel)
        XCTAssertTrue(ActivityItem.buildingSmartPreviews(done: 2, total: 5, paused: true, stopping: false).text.contains("paused"))
        XCTAssertFalse(ActivityItem.buildingSmartPreviews(done: 2, total: 5, paused: false, stopping: true).canCancel)
    }
}

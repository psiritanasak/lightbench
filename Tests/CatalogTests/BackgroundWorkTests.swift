import Combine
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

/// The Background Tasks manager v1: the pure policy and rows, the power seam, the races between a hold and automatic work, and the source pins.
@MainActor
final class BackgroundWorkTests: XCTestCase {
    private var dir: URL!
    private var db: CatalogDatabase!
    private var catalog: CatalogModel!
    private var suite: String!
    private var defaults: UserDefaults!
    private var power: FakePowerProvider!
    private let ghostVolume = "/Volumes/PA_NoSuchVolume_\(UUID().uuidString.prefix(8))"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bgt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = try CatalogDatabase(inMemory: true)
        suite = "BackgroundWorkTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        catalog = CatalogModel(database: db, defaults: defaults)
        catalog.smartPreviews.store = SmartPreviewStore(directory: dir.appendingPathComponent("previews"))
        catalog.installSmartPreviewQueueIfNeeded()
        power = FakePowerProvider()
        catalog.backgroundWork.startMonitoring(provider: power)
    }

    override func tearDownWithError() throws {
        catalog.backgroundWork.stopMonitoring()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    @MainActor
    final class FakePowerProvider: PowerStateProvider {
        var current = PowerSnapshot()
        var handler: (@MainActor (PowerSnapshot) -> Void)?
        var stopped = false
        func start(onChange: @escaping @MainActor (PowerSnapshot) -> Void) { handler = onChange; stopped = false }
        func stop() { handler = nil; stopped = true }
        func emit(_ snapshot: PowerSnapshot) { current = snapshot; handler?(snapshot) }
    }

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var opened = false
        var waiting: Int { lock.lock(); defer { lock.unlock() }; return continuations.count }
        func wait() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if opened { lock.unlock(); c.resume() } else { continuations.append(c); lock.unlock() }
            }
        }
        func open() {
            lock.lock()
            opened = true
            let all = continuations
            continuations = []
            lock.unlock()
            all.forEach { $0.resume() }
        }
    }

    /// Answers "the drive is not there" (so a job ends fast as unavailable), after an optional gate; counts every call.
    private final class CountingProbe: OriginalAvailabilityProbe, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let gate: Gate?
        private var cancelledAfterGate: [Bool] = []
        init(gate: Gate? = nil) { self.gate = gate }
        /// `Task.isCancelled` as seen by each job right after the gate opened.
        var cancellationSeen: [Bool] { lock.lock(); defer { lock.unlock() }; return cancelledAfterGate }
        private func record(_ value: Bool) { lock.lock(); cancelledAfterGate.append(value); lock.unlock() }
        var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
        private func bump() { lock.lock(); count += 1; lock.unlock() }
        func availability(ofFileAtPath path: String) async -> OriginalAvailability {
            bump()
            if let gate { await gate.wait() }
            record(Task.isCancelled)
            return .unreachable(.volumeOffline)
        }
    }

    private func ghostPhotos(_ count: Int) async throws -> [Photo] {
        for index in 0..<count {
            let photo = Photo(id: nil, path: "\(ghostVolume)/p\(index).jpg", filename: "p\(index).jpg", fileSize: nil, importedAt: Date())
            try await db.dbQueue.write { database in var row = photo; try row.insert(database) }
        }
        return try await db.allPhotos()
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 10, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("condition not reached", line: line); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func waitForQueueIdle() async throws {
        try await waitUntil { !(self.catalog.smartPreviews.queue?.isBusy ?? false) }
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    private var queue: SmartPreviewQueue { catalog.smartPreviews.queue! }

    /// Counts finished build RUNS (the probe is also asked by housekeeping after a run, so its call count is not the number of builds).
    private final class RunLog { var completed: [Int] = [] }
    private func trackRuns() -> RunLog {
        let log = RunLog()
        let original = queue.onFinished
        queue.onFinished = { state, automatic in
            log.completed.append(state.completed)
            original?(state, automatic)
        }
        return log
    }
    private var center: BackgroundWorkCenter { catalog.backgroundWork }
    private let lowPower = PowerSnapshot(lowPowerMode: true, thermal: .nominal)

    // MARK: Policy (pure)

    func testPolicyEveryCombination() {
        for userPaused in [false, true] {
            for lowPower in [false, true] {
                for thermal in [ThermalLevel.nominal, .fair, .serious, .critical] {
                    for preference in [false, true] {
                        for kind in BackgroundJobKind.allCases {
                            for automatic in [false, true] {
                                let policy = BackgroundPolicy(userPausedAll: userPaused, power: PowerSnapshot(lowPowerMode: lowPower, thermal: thermal), pauseOnPowerPressure: preference)
                                var expected: HoldReason?
                                if (kind == .smartPreviews || kind == .metadataScan) && automatic {
                                    if userPaused { expected = .userPausedAll }
                                    else if preference && lowPower { expected = .lowPowerMode }
                                    else if preference && thermal >= .serious { expected = .hot }
                                }
                                XCTAssertEqual(policy.holdReason(for: kind, automaticWork: automatic), expected,
                                               "\(kind) auto=\(automatic) user=\(userPaused) lpm=\(lowPower) \(thermal) pref=\(preference)")
                            }
                        }
                    }
                }
            }
        }
    }

    func testTheUserSScansAreNeverHeld() {
        let policy = BackgroundPolicy(userPausedAll: true, power: PowerSnapshot(lowPowerMode: true, thermal: .critical), pauseOnPowerPressure: true)
        XCTAssertNil(policy.holdReason(for: .faceScan))
        XCTAssertNil(policy.holdReason(for: .duplicateScan))
        XCTAssertNil(policy.holdReason(for: .smartPreviews, automaticWork: false), "a manual build is never held")
    }

    func testSmartPreviewHoldActionTable() {
        typealias A = SmartPreviewHoldAction
        // held
        XCTAssertEqual(A.decide(held: true, phase: .running, runIsAutomatic: true, policyOwnsPause: false), .pause)
        XCTAssertEqual(A.decide(held: true, phase: .running, runIsAutomatic: false, policyOwnsPause: false), .none, "manual run")
        XCTAssertEqual(A.decide(held: true, phase: .paused, runIsAutomatic: true, policyOwnsPause: false), .none, "already paused by hand")
        XCTAssertEqual(A.decide(held: true, phase: .idle, runIsAutomatic: true, policyOwnsPause: false), .none)
        // released
        XCTAssertEqual(A.decide(held: false, phase: .paused, runIsAutomatic: true, policyOwnsPause: true), .resume)
        XCTAssertEqual(A.decide(held: false, phase: .paused, runIsAutomatic: true, policyOwnsPause: false), .none, "the user's pause stays")
        XCTAssertEqual(A.decide(held: false, phase: .running, runIsAutomatic: true, policyOwnsPause: true), .clearOwnership)
        XCTAssertEqual(A.decide(held: false, phase: .idle, runIsAutomatic: true, policyOwnsPause: true), .clearOwnership)
        XCTAssertEqual(A.decide(held: false, phase: .running, runIsAutomatic: true, policyOwnsPause: false), .none)
    }

    // MARK: Rows (pure)

    private func queueState(total: Int, paused: Bool, inFlight: Bool, cancelled: Bool = false) -> SmartPreviewQueueState {
        var state = SmartPreviewQueueState()
        let targets = (1...total).map { SmartPreviewTarget(ownerID: Int64($0), path: "/p/\($0).jpg", filename: "\($0).jpg") }
        state.enqueue(targets)
        if inFlight { _ = state.next() }
        if paused { state.pause() }
        if cancelled { state.cancel() }
        return state
    }

    func testSmartPreviewRowStates() throws {
        let running = try XCTUnwrap(BackgroundJobSnapshot.smartPreviews(queue: queueState(total: 3, paused: false, inFlight: true), cause: nil, heldWaiting: nil))
        XCTAssertEqual(running.state, .running)
        XCTAssertEqual(running.stateText, "Running 0 of 3")
        XCTAssertTrue(running.canPause)
        XCTAssertFalse(running.canResume)
        XCTAssertTrue(running.canStop)

        let pausing = try XCTUnwrap(BackgroundJobSnapshot.smartPreviews(queue: queueState(total: 3, paused: true, inFlight: true), cause: .hold(.lowPowerMode), heldWaiting: nil))
        XCTAssertEqual(pausing.stateText, "Pausing\u{2026}", "a photo is still in flight")
        XCTAssertFalse(pausing.canPause)

        let held = try XCTUnwrap(BackgroundJobSnapshot.smartPreviews(queue: queueState(total: 3, paused: true, inFlight: false), cause: .hold(.lowPowerMode), heldWaiting: nil))
        XCTAssertEqual(held.stateText, "Paused (Low Power Mode)")
        XCTAssertFalse(held.canResume, "a policy hold ends with the policy")

        let hot = try XCTUnwrap(BackgroundJobSnapshot.smartPreviews(queue: queueState(total: 3, paused: true, inFlight: false), cause: .hold(.hot), heldWaiting: nil))
        XCTAssertEqual(hot.stateText, "Paused (the Mac is hot)")

        let byYou = try XCTUnwrap(BackgroundJobSnapshot.smartPreviews(queue: queueState(total: 3, paused: true, inFlight: false), cause: .job, heldWaiting: nil))
        XCTAssertEqual(byYou.stateText, "Paused (by you)")
        XCTAssertTrue(byYou.canResume)
        let all = try XCTUnwrap(BackgroundJobSnapshot.smartPreviews(queue: queueState(total: 3, paused: true, inFlight: false), cause: .hold(.userPausedAll), heldWaiting: nil))
        XCTAssertEqual(all.stateText, "Paused (by you)")

        let stopping = try XCTUnwrap(BackgroundJobSnapshot.smartPreviews(queue: queueState(total: 3, paused: false, inFlight: true, cancelled: true), cause: nil, heldWaiting: nil))
        XCTAssertEqual(stopping.stateText, "Stopping\u{2026}")
        XCTAssertFalse(stopping.canStop)

        XCTAssertNil(BackgroundJobSnapshot.smartPreviews(queue: SmartPreviewQueueState(), cause: nil, heldWaiting: nil))
        let waiting = try XCTUnwrap(BackgroundJobSnapshot.smartPreviews(queue: SmartPreviewQueueState(), cause: nil, heldWaiting: .hold(.lowPowerMode)))
        XCTAssertEqual(waiting.stateText, "Paused (Low Power Mode)")
    }

    func testMetadataAndSheetScanRows() throws {
        XCTAssertNil(BackgroundJobSnapshot.metadataScan(taskRunning: false, progress: nil, hold: nil, wanted: true), "wanted but not held: the scan starts, no row yet")
        let running = try XCTUnwrap(BackgroundJobSnapshot.metadataScan(taskRunning: true, progress: (12, 340), hold: nil, wanted: false))
        XCTAssertEqual(running.stateText, "Running 12 of 340")
        XCTAssertFalse(running.canStop, "the camera-data scan has no Stop")
        XCTAssertFalse(running.canPause)
        let pausing = try XCTUnwrap(BackgroundJobSnapshot.metadataScan(taskRunning: true, progress: (12, 340), hold: .lowPowerMode, wanted: true))
        XCTAssertEqual(pausing.state, .pausing(.hold(.lowPowerMode)))
        let paused = try XCTUnwrap(BackgroundJobSnapshot.metadataScan(taskRunning: false, progress: nil, hold: .hot, wanted: true))
        XCTAssertEqual(paused.state, .paused(.hold(.hot)))
        XCTAssertNil(BackgroundJobSnapshot.metadataScan(taskRunning: false, progress: nil, hold: .hot, wanted: false), "nothing to scan: no row")
        let face = try XCTUnwrap(BackgroundJobSnapshot.sheetScan(.faceScan, isRunning: true, completed: 3, total: 9))
        XCTAssertTrue(face.canStop)
        XCTAssertFalse(face.canPause)
        XCTAssertNil(BackgroundJobSnapshot.sheetScan(.duplicateScan, isRunning: false, completed: nil, total: nil))
    }

    // MARK: Preferences

    func testPreferenceDefaultsOnAndIsSchemaTolerant() {
        let name = "BGT-prefs-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }
        let prefs = AppPreferences(defaults: suite)
        XCTAssertTrue(prefs.pauseAutomaticWorkOnPowerPressure, "default ON")
        suite.set("no", forKey: AppPreferences.Key.pauseAutomaticWorkOnPowerPressure)
        XCTAssertTrue(prefs.pauseAutomaticWorkOnPowerPressure, "a wrong-typed value reads as the default")
        prefs.pauseAutomaticWorkOnPowerPressure = false
        XCTAssertFalse(prefs.pauseAutomaticWorkOnPowerPressure)
        let model = PreferencesModel(store: prefs)
        XCTAssertFalse(model.pauseAutomaticWorkOnPowerPressure)
        model.pauseAutomaticWorkOnPowerPressure = true
        XCTAssertTrue(prefs.pauseAutomaticWorkOnPowerPressure, "written straight through")
    }

    func testTheSwitchOffMeansPowerPressureNeverHoldsButPauseAllStill() {
        catalog.preferences.pauseAutomaticWorkOnPowerPressure = false
        power.emit(PowerSnapshot(lowPowerMode: true, thermal: .critical))
        XCTAssertNil(center.holdReason(for: .smartPreviews))
        center.setUserPausedAll(true)
        XCTAssertEqual(center.holdReason(for: .smartPreviews), .userPausedAll)
    }

    // MARK: Power provider

    func testLiveProviderIsInertUnderXCTest() {
        let provider = LivePowerStateProvider() // default: inert under XCTest
        var fired = false
        provider.start { _ in fired = true }
        XCTAssertEqual(provider.observerCount, 0)
        XCTAssertEqual(provider.current, PowerSnapshot(), "always nominal under XCTest, whatever the real Mac says")
        NotificationCenter.default.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        XCTAssertFalse(fired)
    }

    func testLiveProviderObservesBothNotificationsWhenNotInertAndStopsCleanly() async throws {
        let provider = LivePowerStateProvider(isInert: false)
        var reports: [PowerSnapshot] = []
        provider.start { reports.append($0) }
        XCTAssertEqual(provider.observerCount, 2)
        NotificationCenter.default.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        try await waitUntil { reports.count >= 2 }
        provider.stop()
        XCTAssertEqual(provider.observerCount, 0)
        let before = reports.count
        NotificationCenter.default.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reports.count, before)
        XCTAssertEqual(LivePowerStateProvider.level(.critical), .critical)
        XCTAssertEqual(LivePowerStateProvider.level(.fair), .fair)
    }

    func testAnAppCatalogUnderXCTestNeverStartsMonitoring() async throws {
        let app = CatalogModel(defaults: defaults) // the launch path (opens its own temp catalog)
        try await waitUntil { app.openSettled }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(app.backgroundWork.isMonitoring)
        XCTAssertEqual(app.backgroundWork.power, PowerSnapshot())
    }

    func testThePowerSeamDrivesTheHold() {
        XCTAssertNil(center.holdReason(for: .smartPreviews))
        power.emit(lowPower)
        XCTAssertEqual(center.holdReason(for: .smartPreviews), .lowPowerMode)
        power.emit(PowerSnapshot(lowPowerMode: false, thermal: .serious))
        XCTAssertEqual(center.holdReason(for: .smartPreviews), .hot)
        power.emit(PowerSnapshot(lowPowerMode: false, thermal: .fair))
        XCTAssertNil(center.holdReason(for: .smartPreviews))
    }

    // MARK: Smart Preview races

    func testAnAutomaticEnqueueWhileHeldIsRememberedAndReplayedExactlyOnce() async throws {
        let probe = CountingProbe()
        catalog.smartPreviews.probe = probe
        let photos = try await ghostPhotos(3)
        let runs = trackRuns()
        power.emit(lowPower)
        XCTAssertEqual(catalog.buildSmartPreviews(for: photos, automatic: true), 3)
        XCTAssertFalse(queue.isBusy, "nothing starts while held")
        XCTAssertEqual(center.heldBuilds.count, 1)
        XCTAssertEqual(center.jobs.first?.stateText, "Paused (Low Power Mode)")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(probe.calls, 0)

        power.emit(PowerSnapshot())
        XCTAssertTrue(center.heldBuilds.isEmpty)
        try await waitForQueueIdle()
        XCTAssertEqual(runs.completed, [3], "one run, every photo once")
        center.reevaluate()
        center.reevaluate()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(runs.completed, [3], "a second evaluation replays nothing")
        XCTAssertTrue(center.jobs.isEmpty)
    }

    func testAManualBuildIsNeverHeld() async throws {
        let probe = CountingProbe()
        catalog.smartPreviews.probe = probe
        let photos = try await ghostPhotos(2)
        let runs = trackRuns()
        power.emit(PowerSnapshot(lowPowerMode: true, thermal: .critical))
        center.setUserPausedAll(true)
        XCTAssertEqual(catalog.buildSmartPreviews(for: photos, automatic: false), 2)
        XCTAssertTrue(center.heldBuilds.isEmpty)
        try await waitForQueueIdle()
        XCTAssertEqual(runs.completed, [2])
        XCTAssertGreaterThanOrEqual(probe.calls, 2)
    }

    func testAHoldPausesARunningAutomaticRunBetweenPhotosAndReleaseResumesIt() async throws {
        let gate = Gate()
        let probe = CountingProbe(gate: gate)
        catalog.smartPreviews.probe = probe
        let photos = try await ghostPhotos(3)
        let runs = trackRuns()
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntil { gate.waiting == 1 }
        power.emit(lowPower)
        XCTAssertTrue(queue.state.isPaused)
        XCTAssertNotNil(queue.state.inFlight, "the photo in flight is not interrupted")
        XCTAssertEqual(center.jobs.first?.stateText, "Pausing\u{2026}")
        gate.open()
        try await waitUntil { self.queue.state.inFlight == nil }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(queue.state.completed, 1, "only the photo in flight finished")
        XCTAssertEqual(center.jobs.first?.stateText, "Paused (Low Power Mode)")
        XCTAssertEqual(probe.calls, 1)

        power.emit(PowerSnapshot())
        try await waitForQueueIdle()
        XCTAssertEqual(runs.completed, [3])
    }

    func testAUserPauseBeatsAPolicyRelease() async throws {
        let gate = Gate()
        catalog.smartPreviews.probe = CountingProbe(gate: gate)
        let photos = try await ghostPhotos(3)
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntil { gate.waiting == 1 }
        power.emit(lowPower)
        XCTAssertTrue(center.policyOwnsSmartPreviewPause)
        catalog.pauseSmartPreviews() // the user pauses by hand while the policy already holds
        XCTAssertFalse(center.policyOwnsSmartPreviewPause)
        gate.open()
        try await waitUntil { self.queue.state.inFlight == nil }
        power.emit(PowerSnapshot())
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(queue.state.isPaused, "the release must not resume what the user paused")
        XCTAssertEqual(center.jobs.first?.stateText, "Paused (by you)")
        XCTAssertTrue(center.jobs.first?.canResume ?? false)
        catalog.resumeSmartPreviews()
        try await waitForQueueIdle()
        XCTAssertEqual(queue.state.completed, 3)
    }

    func testAPauseByHandBeforeTheHoldIsLeftAloneByBothTransitions() async throws {
        let gate = Gate()
        catalog.smartPreviews.probe = CountingProbe(gate: gate)
        let photos = try await ghostPhotos(3)
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntil { gate.waiting == 1 }
        catalog.pauseSmartPreviews()
        power.emit(lowPower)
        XCTAssertFalse(center.policyOwnsSmartPreviewPause, "already paused by the user: the policy does not take it over")
        gate.open()
        try await waitUntil { self.queue.state.inFlight == nil }
        power.emit(PowerSnapshot())
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(queue.state.isPaused)
        catalog.resumeSmartPreviews()
        try await waitForQueueIdle()
    }

    func testAHoldDuringMaintenanceDeferralIsHeldNotLost() async throws {
        let probe = CountingProbe()
        catalog.smartPreviews.probe = probe
        let photos = try await ghostPhotos(2)
        let runs = trackRuns()
        catalog.smartPreviews.maintenanceDepth = 1 // a maintenance window is open
        XCTAssertEqual(catalog.buildSmartPreviews(for: photos, automatic: true), 2)
        XCTAssertEqual(catalog.smartPreviews.deferredBuilds.count, 1)
        power.emit(lowPower)
        catalog.smartPreviews.maintenanceDepth = 0
        // The window ends: the deferred request replays into the hold guard.
        let deferred = catalog.smartPreviews.deferredBuilds
        catalog.smartPreviews.deferredBuilds = []
        for item in deferred { catalog.buildSmartPreviews(for: item.photos, automatic: item.automatic) }
        XCTAssertEqual(center.heldBuilds.count, 1)
        XCTAssertFalse(queue.isBusy)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(probe.calls, 0)
        power.emit(PowerSnapshot())
        try await waitForQueueIdle()
        XCTAssertEqual(runs.completed, [2])
    }

    func testAMaintenanceWindowThatEndsWhileHeldDefersThroughTheRealPath() async throws {
        let probe = CountingProbe()
        catalog.smartPreviews.probe = probe
        let photos = try await ghostPhotos(2)
        let runs = trackRuns()
        await catalog.withSmartPreviewMaintenance {
            XCTAssertEqual(catalog.buildSmartPreviews(for: photos, automatic: true), 2) // not held yet: deferred by the window
            power.emit(lowPower)
            XCTAssertEqual(center.heldBuilds.count, 0)
        }
        // The window ended: the deferred request re-entered `buildSmartPreviews`, hit the hold guard and was remembered.
        XCTAssertEqual(center.heldBuilds.count, 1)
        XCTAssertFalse(queue.isBusy)
        power.emit(PowerSnapshot())
        try await waitForQueueIdle()
        XCTAssertEqual(runs.completed, [2])
        XCTAssertGreaterThanOrEqual(probe.calls, 2)
    }

    func testAManualBuildLiftsThePolicysOwnPause() async throws {
        let gate = Gate()
        let probe = CountingProbe(gate: gate)
        catalog.smartPreviews.probe = probe
        let photos = try await ghostPhotos(3)
        let runs = trackRuns()
        catalog.buildSmartPreviews(for: Array(photos.prefix(2)), automatic: true)
        try await waitUntil { gate.waiting == 1 }
        power.emit(lowPower)
        XCTAssertTrue(center.policyOwnsSmartPreviewPause)
        catalog.buildSmartPreviews(for: [photos[2]], automatic: false)
        XCTAssertFalse(center.policyOwnsSmartPreviewPause)
        XCTAssertFalse(queue.state.isPaused, "the user asked for previews: they run")
        gate.open()
        try await waitForQueueIdle()
        XCTAssertEqual(runs.completed, [3], "the manual photo joined the run and everything finished")
        XCTAssertGreaterThanOrEqual(probe.calls, 3)
    }

    func testStopOnAPolicyPausedRunClearsOwnership() async throws {
        let gate = Gate()
        catalog.smartPreviews.probe = CountingProbe(gate: gate)
        let photos = try await ghostPhotos(3)
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntil { gate.waiting == 1 }
        power.emit(lowPower)
        catalog.cancelSmartPreviews()
        gate.open()
        try await waitForQueueIdle()
        XCTAssertFalse(center.policyOwnsSmartPreviewPause)
        power.emit(PowerSnapshot())
        XCTAssertFalse(queue.isBusy)
    }

    // MARK: Camera-data scan

    private func writeJPEGs(_ count: Int) throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.5, green: 0.4, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try XCTUnwrap(context.makeImage())
        let first = dir.appendingPathComponent("m0.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(first as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        for index in 1..<count { try FileManager.default.copyItem(at: first, to: dir.appendingPathComponent("m\(index).jpg")) }
    }

    private func importMetadataPhotos(_ count: Int) async throws {
        try writeJPEGs(count)
        let urls = (0..<count).map { dir.appendingPathComponent("m\($0).jpg") }
        _ = try await db.importPhotos(at: urls)
    }

    func testTheMetadataScanIsRememberedWhileHeldAndStartsOnceOnRelease() async throws {
        try await importMetadataPhotos(6)
        power.emit(lowPower)
        await catalog.refresh()
        XCTAssertNil(catalog.metadataScanTask, "no scan while held")
        XCTAssertTrue(catalog.metadataScanWanted, "remembered")
        XCTAssertEqual(catalog.metadataScanGeneration, 0)
        XCTAssertEqual(center.jobs.first?.stateText, "Paused (Low Power Mode)")

        power.emit(PowerSnapshot())
        try await waitUntil { self.catalog.metadataScanGeneration == 1 && self.catalog.metadataScanTask == nil }
        XCTAssertEqual(catalog.metadataScanGeneration, 1, "exactly one scan")
        XCTAssertEqual(catalog.metadataByPhotoID.count, 6)
        XCTAssertFalse(catalog.metadataScanWanted)
        center.reevaluate()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(catalog.metadataScanGeneration, 1, "a second evaluation starts nothing")
    }

    func testAHoldCancelsARunningScanThroughFinishAndAReleaseRestartsFromTheCache() async throws {
        try await importMetadataPhotos(300)
        await catalog.refresh()
        let first = catalog.metadataScanGeneration
        XCTAssertEqual(first, 1, "the refresh started a scan")
        XCTAssertNotNil(catalog.metadataScanTask)
        power.emit(lowPower)
        XCTAssertFalse(catalog.didFullMetadataPass, "the restart must be a full pass again, not just photos without a row")
        XCTAssertNil(catalog.metadataCheckedPhotoCount)
        XCTAssertNotNil(catalog.metadataScanTask, "cancelled, but only `finishMetadataScan` clears the task")
        XCTAssertTrue(catalog.metadataScanWanted)
        try await waitUntil { self.catalog.metadataScanTask == nil }
        XCTAssertNil(catalog.metadataScanProgress, "progress cleared by the same finish")
        XCTAssertTrue(catalog.metadataScanWanted, "still remembered while held")
        XCTAssertEqual(catalog.metadataScanGeneration, 1, "the held replay did not start a second scan")

        power.emit(PowerSnapshot())
        try await waitUntil { self.catalog.metadataScanGeneration == 2 && self.catalog.metadataScanTask == nil }
        XCTAssertEqual(catalog.metadataScanGeneration, 2, "single-flight: one restart")
        XCTAssertEqual(catalog.metadataByPhotoID.count, 300)
    }

    // MARK: Review fixes

    func testAPauseNeverCancelsTheJobInFlight() async throws {
        let gate = Gate()
        let probe = CountingProbe(gate: gate)
        catalog.smartPreviews.probe = probe
        let photos = try await ghostPhotos(2)
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntil { gate.waiting == 1 }
        power.emit(lowPower) // the hold arrives while the job waits
        gate.open()
        try await waitUntil { self.queue.state.inFlight == nil }
        XCTAssertEqual(probe.cancellationSeen, [false], "a RAW render holds RenderGate and must never see a cancellation")
        power.emit(PowerSnapshot())
        try await waitForQueueIdle()
        XCTAssertGreaterThanOrEqual(probe.cancellationSeen.count, 2)
        XCTAssertFalse(probe.cancellationSeen.contains(true))
    }

    func testADeferredManualBuildDuringMaintenanceDoesNotRestartAHeldAutomaticRun() async throws {
        let gate = Gate()
        catalog.smartPreviews.probe = CountingProbe(gate: gate)
        let photos = try await ghostPhotos(3)
        catalog.buildSmartPreviews(for: Array(photos.prefix(2)), automatic: true)
        try await waitUntil { gate.waiting == 1 }
        power.emit(lowPower)
        XCTAssertTrue(center.policyOwnsSmartPreviewPause)
        catalog.smartPreviews.maintenanceDepth = 1
        catalog.buildSmartPreviews(for: [photos[2]], automatic: false) // only deferred
        XCTAssertTrue(queue.state.isPaused, "the run stays held")
        XCTAssertTrue(center.policyOwnsSmartPreviewPause)
        XCTAssertTrue(queue.isAutomaticRun)
        XCTAssertNotEqual(center.jobs.first?.state, .running)
        catalog.smartPreviews.maintenanceDepth = 0
        catalog.smartPreviews.deferredBuilds = []
        gate.open()
        try await waitUntil { self.queue.state.inFlight == nil }
        power.emit(PowerSnapshot())
        try await waitForQueueIdle()
    }

    func testAManualBuildThatAcceptsNothingLeavesTheHeldRunHeld() async throws {
        let gate = Gate()
        catalog.smartPreviews.probe = CountingProbe(gate: gate)
        let photos = try await ghostPhotos(3)
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntil { gate.waiting == 1 }
        power.emit(lowPower)
        catalog.buildSmartPreviews(for: photos, automatic: false) // every photo is already queued: 0 accepted
        XCTAssertTrue(queue.state.isPaused)
        XCTAssertTrue(center.policyOwnsSmartPreviewPause)
        XCTAssertTrue(queue.isAutomaticRun)
        gate.open()
        try await waitUntil { self.queue.state.inFlight == nil }
        power.emit(PowerSnapshot())
        try await waitForQueueIdle()
        XCTAssertEqual(queue.state.completed, 3)
    }

    func testTurningThePreferenceOffReleasesAPowerHoldThroughTheCenter() async throws {
        let gate = Gate()
        catalog.smartPreviews.probe = CountingProbe(gate: gate)
        let photos = try await ghostPhotos(3)
        catalog.buildSmartPreviews(for: photos, automatic: true)
        try await waitUntil { gate.waiting == 1 }
        power.emit(lowPower)
        XCTAssertTrue(queue.state.isPaused)
        catalog.preferences.pauseAutomaticWorkOnPowerPressure = false // the Preferences switch
        center.reevaluate() // what the Settings scene's onChange calls
        XCTAssertFalse(queue.state.isPaused, "released although Low Power Mode is still on")
        XCTAssertFalse(center.policyOwnsSmartPreviewPause)
        gate.open()
        try await waitForQueueIdle()
        XCTAssertEqual(queue.state.completed, 3)
    }

    func testSettingsAndMenuWiringPins() throws {
        let app = try source("Sources/App/PhotoAppApp.swift")
        XCTAssertTrue(app.contains(".onChange(of: preferences.pauseAutomaticWorkOnPowerPressure) { _, _ in catalog.backgroundWork.reevaluate() }"))
        XCTAssertTrue(app.contains("""
                Button("Background Tasks…") { catalog.backgroundWork.popoverPresented = true }
                    .disabled(cull.isActive || !showLibrary || catalog.photos.isEmpty)
"""), "no photos = no bottom bar to anchor the popover: the item is off")
        let prefs = try source("Sources/UI/PreferencesView.swift")
        XCTAssertTrue(prefs.contains("Smart Previews held when you quit are not built automatically"))
    }

    // MARK: Source pins

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testSourcePins() throws {
        let app = try source("Sources/App/PhotoAppApp.swift")
        let libraryStart = try XCTUnwrap(app.range(of: "CommandMenu(\"Library\")")).upperBound
        XCTAssertTrue(app[libraryStart...].contains("Button(\"Background Tasks…\")"), "the item is in the Library menu")
        XCTAssertTrue(app[libraryStart...].contains("catalog.smartPreviewsPaused ? \"Resume Smart Previews\" : \"Pause Smart Previews\""), "the Smart Preview item is unchanged")

        let activity = try source("Sources/Catalog/ActivityItem.swift")
        XCTAssertTrue(activity.contains("enum Kind: String, CaseIterable, Sendable { case export, enhance, importFolders, merge, xmp, trash, backup, importCopy, smartPreviews, tether }"),
                      "no new ActivityItem.Kind")

        for file in ["Sources/UI/BackgroundTasksPopover.swift", "Sources/UI/BackgroundWorkCenter.swift", "Sources/Catalog/BackgroundWork.swift"] {
            XCTAssertFalse(try source(file).contains(".sheet("), file)
        }
        XCTAssertTrue(try source("Sources/UI/BackgroundTasksPopover.swift").contains(".popover(isPresented: $center.popoverPresented"))

        let content = try source("Sources/UI/ContentView.swift")
        XCTAssertFalse(content.contains("backgroundWork"), "ContentView must not observe the center")
        XCTAssertFalse(content.contains("BackgroundWorkCenter"))

        let model = try source("Sources/UI/CatalogModel.swift")
        XCTAssertTrue(model.contains("let backgroundWork = BackgroundWorkCenter()"), "a plain let, not @Published")
        XCTAssertFalse(model.contains("@Published var backgroundWork") || model.contains("@Published private(set) var backgroundWork"))
        // The XCTest guard around starting the power watcher.
        XCTAssertTrue(model.contains("if !CatalogDatabase.isRunningUnderXCTest { await MainActor.run { self?.backgroundWork.startMonitoring(provider: LivePowerStateProvider()) } }"))
        // The cancel path ends in finishMetadataScan: the hold only cancels the task and never clears it itself.
        let hold = try XCTUnwrap(model.range(of: "func holdMetadataScan()"))
        let holdBody = String(model[hold.lowerBound...].prefix(600))
        XCTAssertTrue(holdBody.contains("task.cancel()"))
        XCTAssertFalse(holdBody.contains("metadataScanTask = nil"))
        XCTAssertTrue(model.contains("withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }"))
    }

    func testTheCenterIsNotObservedByTheModelsItWorksOn() throws {
        // `catalog.objectWillChange` must not fire for a center change (the center is not @Published on the model).
        var fired = 0
        let token = catalog.objectWillChange.sink { fired += 1 }
        defer { token.cancel() }
        center.setUserPausedAll(true)
        center.setUserPausedAll(false)
        XCTAssertEqual(fired, 0)
    }
}

import Foundation

/// The one place that decides whether AUTOMATIC background work (Smart Preview builds started by the app, the camera-data scan) is held, and
/// that lists what is running for the Background Tasks popover.
///
/// Observation: a plain `let` on `CatalogModel`, observed ONLY by the popover and its button (like `ActivityCenter`): `ContentView` must not
/// observe it, or every scan tick would redraw the window.
///
/// Rules (the tests pin each):
/// - Only automatic work is held: Low Power Mode or a serious / critical thermal state (Preferences switch, default ON), or the user's
///   "Pause all background work" (session only, never persisted, so the app never starts silently paused).
/// - A hold does not drop work while the app runs: the enqueue sites REMEMBER it (`heldBuilds`, `metadataScanWanted`) and a release replays it
///   once. Across a QUIT the in-memory list is lost, but every automatic build is also
///   remembered in a small persisted WANTED set (`SmartPreviewWantedSet`); with 'Build Smart Previews on import' ON the next launch's catch-up
///   (`runSmartPreviewCatchUp`) builds only those, as an automatic build (held again if the policy says so). It never backfills a library
///   and never rebuilds what the user discarded; Stop and a pause by hand are not remembered either, so a relaunch builds what is still wanted; a cache cap can leave it no room; the camera-data scan simply runs again at the next launch.
/// - A release resumes only what the POLICY paused (`policyOwnsSmartPreviewPause`); a pause the user made by hand stays.
/// - Pause takes effect only between photos (a RAW render holds `RenderGate` and never sees a cancellation): the row says "Pausing…"
///   until the queue reports paused.
@MainActor
final class BackgroundWorkCenter: ObservableObject {
    @Published private(set) var userPausedAll = false
    @Published private(set) var power = PowerSnapshot()
    @Published private(set) var jobs: [BackgroundJobSnapshot] = []
    /// The popover is open (set by the Library menu item and the button).
    @Published var popoverPresented = false

    weak var catalog: CatalogModel?
    /// Automatic builds asked for while held; replayed once on release.
    var heldBuilds: [(photos: [Photo], automatic: Bool)] = []
    /// The center paused the Smart Preview queue (only then may it resume it).
    var policyOwnsSmartPreviewPause = false
    private var provider: (any PowerStateProvider)?
    /// A power provider is installed (never true in an app catalog under XCTest).
    var isMonitoring: Bool { provider != nil }

    func attach(_ catalog: CatalogModel) { self.catalog = catalog }

    // MARK: Policy

    var policy: BackgroundPolicy {
        BackgroundPolicy(userPausedAll: userPausedAll, power: power, pauseOnPowerPressure: catalog?.preferences.pauseAutomaticWorkOnPowerPressure ?? true)
    }

    func holdReason(for kind: BackgroundJobKind, automaticWork: Bool = true) -> HoldReason? {
        policy.holdReason(for: kind, automaticWork: automaticWork)
    }

    // MARK: Power monitoring

    /// Starts watching the system. Never called under XCTest by the app (tests inject a fake provider and call this themselves).
    func startMonitoring(provider: any PowerStateProvider) {
        self.provider?.stop()
        self.provider = provider
        power = provider.current
        provider.start { [weak self] snapshot in self?.powerChanged(snapshot) }
        reevaluate()
    }

    func stopMonitoring() {
        provider?.stop()
        provider = nil
    }

    func powerChanged(_ snapshot: PowerSnapshot) {
        guard snapshot != power else { return }
        power = snapshot
        reevaluate()
    }

    func setUserPausedAll(_ on: Bool) {
        guard on != userPausedAll else { return }
        userPausedAll = on
        reevaluate()
    }

    // MARK: Applying the policy

    /// Idempotent: compares the CURRENT hold state with the work's state and acts. Called after every policy input changes (power, Pause all,
    /// the Preferences switch). Running it twice does nothing the second time, so a release replays exactly once.
    func reevaluate() {
        guard let catalog else { return }
        applySmartPreviewHold(catalog)
        applyMetadataHold(catalog)
        refresh()
    }

    private func applySmartPreviewHold(_ catalog: CatalogModel) {
        let held = holdReason(for: .smartPreviews) != nil
        if let queue = catalog.smartPreviews.queue {
            switch SmartPreviewHoldAction.decide(held: held, phase: queue.state.phase, runIsAutomatic: queue.isAutomaticRun, policyOwnsPause: policyOwnsSmartPreviewPause) {
            case .pause:
                policyOwnsSmartPreviewPause = true // before pause(): its onChange must see the owner
                queue.pause()
            case .resume:
                policyOwnsSmartPreviewPause = false
                queue.resume()
            case .clearOwnership:
                policyOwnsSmartPreviewPause = false
            case .none:
                break
            }
        }
        if !held, !heldBuilds.isEmpty {
            let replay = heldBuilds
            heldBuilds = [] // cleared BEFORE replaying: a replay that re-enters cannot double-queue
            for item in replay { catalog.buildSmartPreviews(for: item.photos, automatic: item.automatic) }
        }
    }

    private func applyMetadataHold(_ catalog: CatalogModel) {
        if holdReason(for: .metadataScan) != nil {
            catalog.holdMetadataScan()
        } else {
            catalog.releaseMetadataScan()
        }
    }

    // MARK: Rows

    /// Recomputes the Smart Preview and camera-data rows. Cheap; called from the queue's onChange and the scan's progress hooks.
    func refresh() {
        guard let catalog else { return }
        var rows: [BackgroundJobSnapshot] = []
        let smartHold = holdReason(for: .smartPreviews)
        if let queue = catalog.smartPreviews.queue {
            let cause: BackgroundPauseCause? = queue.state.isPaused ? (policyOwnsSmartPreviewPause ? smartHold.map { .hold($0) } ?? .job : .job) : nil
            let waiting: BackgroundPauseCause? = (!heldBuilds.isEmpty && smartHold != nil) ? smartHold.map { .hold($0) } : nil
            if let row = BackgroundJobSnapshot.smartPreviews(queue: queue.state, cause: cause, heldWaiting: waiting) { rows.append(row) }
        } else if !heldBuilds.isEmpty, let smartHold {
            rows.append(BackgroundJobSnapshot(kind: .smartPreviews, state: .paused(.hold(smartHold)), completed: nil, total: nil))
        }
        let progress = catalog.metadataScanProgress.map { (completed: $0.completed, total: $0.total) }
        if let row = BackgroundJobSnapshot.metadataScan(
            taskRunning: catalog.metadataScanTask != nil, progress: progress, hold: holdReason(for: .metadataScan), wanted: catalog.metadataScanWanted) {
            rows.append(row)
        }
        if rows != jobs { jobs = rows }
    }

    /// The rows for the user-started scans, built from their models (never held, Stop only).
    static func sheetScanRows(faces: FacesModel, duplicates: DuplicatesModel) -> [BackgroundJobSnapshot] {
        [
            BackgroundJobSnapshot.sheetScan(.faceScan, isRunning: faces.isWorking, completed: faces.progress?.completed, total: faces.progress?.total),
            BackgroundJobSnapshot.sheetScan(.duplicateScan, isRunning: duplicates.isScanning, completed: duplicates.progress?.completed, total: duplicates.progress?.total)
        ].compactMap { $0 }
    }
}

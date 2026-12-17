import Foundation

// MARK: - Power state

/// How hot the Mac says it is (`ProcessInfo.ThermalState`, copied so the policy stays pure and testable).
enum ThermalLevel: Int, Comparable, Sendable {
    case nominal, fair, serious, critical
    static func < (lhs: ThermalLevel, rhs: ThermalLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The two system facts the background-work policy reads.
struct PowerSnapshot: Equatable, Sendable {
    var lowPowerMode = false
    var thermal = ThermalLevel.nominal
}

// MARK: - Policy

/// Why automatic work is held. `userPausedAll` is the popover's session-only "Pause all background work" switch.
enum HoldReason: Equatable, Sendable {
    case lowPowerMode, hot, userPausedAll

    /// The words in a row's state: "Paused (Low Power Mode)".
    var text: String {
        switch self {
        case .lowPowerMode: return "Low Power Mode"
        case .hot: return "the Mac is hot"
        case .userPausedAll: return "by you"
        }
    }
}

/// The kinds of background job the manager lists. Only the first two are AUTOMATIC (started by the app, never by a sheet or a menu item);
/// the face and duplicate scans are started by the user from a sheet and are never held by the policy.
enum BackgroundJobKind: String, CaseIterable, Sendable {
    case smartPreviews, metadataScan, faceScan, duplicateScan

    var title: String {
        switch self {
        case .smartPreviews: return "Smart Previews"
        case .metadataScan: return "Camera data"
        case .faceScan: return "Face scan"
        case .duplicateScan: return "Duplicate scan"
        }
    }

    /// May the policy hold this kind (when the WORK in question is automatic)?
    var mayBeHeldByPolicy: Bool { self == .smartPreviews || self == .metadataScan }
    /// A real Pause / Resume button (the Smart Preview queue pauses between photos; the others can only be stopped or held).
    var supportsPause: Bool { self == .smartPreviews }
    var supportsStop: Bool { self != .metadataScan }
}

/// When automatic background work is held. Pure. Holds only AUTOMATIC work: a manual "Build Smart Previews" and the sheet scans are never held.
///
/// `pauseOnPowerPressure` is the Preferences switch (default ON): it gates Low Power Mode and heat, NOT the user's own "Pause all".
struct BackgroundPolicy: Equatable, Sendable {
    var userPausedAll = false
    var power = PowerSnapshot()
    var pauseOnPowerPressure = true

    /// Low Power Mode or a serious / critical thermal state, while the preference is on.
    var powerReason: HoldReason? {
        guard pauseOnPowerPressure else { return nil }
        if power.lowPowerMode { return .lowPowerMode }
        if power.thermal >= .serious { return .hot }
        return nil
    }

    /// The reason this work is held right now, or nil. `automaticWork` is whether THIS piece of work was started by the app (a manual build is not).
    func holdReason(for kind: BackgroundJobKind, automaticWork: Bool = true) -> HoldReason? {
        guard kind.mayBeHeldByPolicy, automaticWork else { return nil }
        if userPausedAll { return .userPausedAll }
        return powerReason
    }
}

// MARK: - Smart Preview hold decisions

/// What to do with the Smart Preview queue when the hold state is (re)evaluated. Pure. `policyOwnsPause` = the CENTER paused the queue (so
/// only the center may resume it): a pause the user made by hand is never undone by a release.
enum SmartPreviewHoldAction: Equatable, Sendable {
    case pause, resume, clearOwnership, none

    static func decide(held: Bool, phase: SmartPreviewQueueState.Phase, runIsAutomatic: Bool, policyOwnsPause: Bool) -> SmartPreviewHoldAction {
        if held {
            // Only a RUNNING run that the app started is paused; a manual run (the user chose Build) and a run the user paused stay as they are.
            return phase == .running && runIsAutomatic ? .pause : .none
        }
        guard policyOwnsPause else { return .none }
        return phase == .paused ? .resume : .clearOwnership
    }
}

// MARK: - Rows

/// Why a job is paused: by hand (that job), or held by the policy.
enum BackgroundPauseCause: Equatable, Sendable {
    case job
    case hold(HoldReason)

    var suffix: String {
        switch self {
        case .job, .hold(.userPausedAll): return "by you"
        case .hold(let reason): return reason.text
        }
    }
}

enum BackgroundJobState: Equatable, Sendable {
    case running
    /// A pause was asked for; the photo in flight finishes first (pause only takes effect between photos).
    case pausing(BackgroundPauseCause)
    case paused(BackgroundPauseCause)
    case stopping
}

/// One row of the Background Tasks popover. Only jobs that are running or held get a row.
struct BackgroundJobSnapshot: Equatable, Identifiable, Sendable {
    let kind: BackgroundJobKind
    var state: BackgroundJobState
    var completed: Int?
    var total: Int?
    var id: BackgroundJobKind { kind }

    var stateText: String {
        switch state {
        case .running:
            if let completed, let total, total > 0 { return "Running \(completed) of \(total)" }
            return "Running"
        case .pausing: return "Pausing\u{2026}"
        case .paused(let cause): return "Paused (\(cause.suffix))"
        case .stopping: return "Stopping\u{2026}"
        }
    }

    var progressFraction: Double? {
        guard let completed, let total, total > 0 else { return nil }
        return min(1, max(0, Double(completed) / Double(total)))
    }

    var canPause: Bool { kind.supportsPause && state == .running }
    /// Resume is offered for a pause made by hand; a policy hold ends when the policy does (or via Pause all off).
    var canResume: Bool {
        guard kind.supportsPause else { return false }
        if case .paused(.job) = state { return true }
        return false
    }
    var canStop: Bool {
        guard kind.supportsStop else { return false }
        switch state {
        case .running, .paused, .pausing: return true
        case .stopping: return false
        }
    }

    // MARK: Builders (pure)

    /// The Smart Preview row. `cause` is who paused the queue (nil = not paused); `heldWaiting` = automatic builds are being held back while
    /// the queue itself is idle.
    static func smartPreviews(queue: SmartPreviewQueueState, cause: BackgroundPauseCause?, heldWaiting: BackgroundPauseCause?) -> BackgroundJobSnapshot? {
        if queue.isBusy {
            let state: BackgroundJobState
            if queue.wasCancelled { state = .stopping }
            else if queue.isPaused { state = queue.inFlight != nil ? .pausing(cause ?? .job) : .paused(cause ?? .job) }
            else { state = .running }
            return BackgroundJobSnapshot(kind: .smartPreviews, state: state, completed: queue.completed, total: queue.total)
        }
        guard let heldWaiting else { return nil }
        return BackgroundJobSnapshot(kind: .smartPreviews, state: .paused(heldWaiting), completed: nil, total: nil)
    }

    /// The camera-data scan row. `hold` = the reason automatic work is held now; `wanted` = a scan is wanted (remembered while held).
    static func metadataScan(taskRunning: Bool, progress: (completed: Int, total: Int)?, hold: HoldReason?, wanted: Bool) -> BackgroundJobSnapshot? {
        if let hold {
            if taskRunning { return BackgroundJobSnapshot(kind: .metadataScan, state: .pausing(.hold(hold)), completed: progress?.completed, total: progress?.total) }
            return wanted ? BackgroundJobSnapshot(kind: .metadataScan, state: .paused(.hold(hold)), completed: nil, total: nil) : nil
        }
        guard taskRunning else { return nil }
        return BackgroundJobSnapshot(kind: .metadataScan, state: .running, completed: progress?.completed, total: progress?.total)
    }

    /// A sheet scan (faces, duplicates): running with a count, Stop only.
    static func sheetScan(_ kind: BackgroundJobKind, isRunning: Bool, completed: Int?, total: Int?) -> BackgroundJobSnapshot? {
        guard isRunning else { return nil }
        return BackgroundJobSnapshot(kind: kind, state: .running, completed: completed, total: total)
    }
}

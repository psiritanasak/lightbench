import Foundation

/// Runs Smart Preview builds one at a time in the background. The bookkeeping is `SmartPreviewQueueState` (pure); this class only
/// drives it: ONE worker task, jobs strictly in order, `work` does the actual build.
///
/// - Single worker, so builds never overlap each other; a RAW build also goes through `RawDecoder.RenderGate` (inside
///   `SmartPreviewBuilder`), so it never overlaps another RAW render either. The queue adds no concurrency of its own.
/// - Low priority: the worker task is `.utility`; the caller's `work` should run the decode off the main thread.
/// - Pause stops handing out jobs (the one in flight finishes). Cancel drops what has not started and NEVER cancels the job in flight
///   (a RAW render holds the gate; it must not see a Task cancellation).
/// - Main-actor isolated: the state is touched only here. `onChange` fires after every state change, `onFinished` once per run.
@MainActor
final class SmartPreviewQueue {
    private(set) var state = SmartPreviewQueueState()
    var onChange: ((SmartPreviewQueueState) -> Void)?
    /// Called once when a run ends (drained, or stopped and the job in flight finished). `automatic` is what the run's first
    /// `enqueue` said; a user-started enqueue into an automatic run makes the whole run manual (the user is waiting for the answer).
    var onFinished: ((SmartPreviewQueueState, _ automatic: Bool) -> Void)?

    private let work: @MainActor (SmartPreviewTarget) async -> SmartPreviewQueueState.Outcome
    private var worker: Task<Void, Never>?
    private var summaryPending = false
    private var runIsAutomatic = true

    init(work: @escaping @MainActor (SmartPreviewTarget) async -> SmartPreviewQueueState.Outcome) {
        self.work = work
    }

    var isBusy: Bool { state.isBusy }
    /// Whether the current run was started by the app (a user-started enqueue made it manual). The Background Tasks policy holds only these.
    var isAutomaticRun: Bool { runIsAutomatic }

    /// Adds jobs and starts the worker. Returns how many were new.
    @discardableResult
    func enqueue(_ targets: [SmartPreviewTarget], automatic: Bool) -> Int {
        let wasIdle = state.phase == .idle
        let accepted = state.enqueue(targets)
        if accepted > 0 {
            if wasIdle { summaryPending = true; runIsAutomatic = automatic } else if !automatic { runIsAutomatic = false }
            onChange?(state)
            startWorkerIfNeeded()
        }
        return accepted
    }

    func pause() { state.pause(); onChange?(state) }

    func resume() {
        state.resume()
        onChange?(state)
        startWorkerIfNeeded()
        reportIfFinished()
    }

    func cancel() {
        state.cancel()
        onChange?(state)
        reportIfFinished()
    }

    private func startWorkerIfNeeded() {
        guard worker == nil, state.phase == .running else { return }
        worker = Task(priority: .utility) { [weak self] in
            while let self, let job = self.state.next() {
                self.onChange?(self.state)
                let outcome = await self.work(job)
                self.state.finish(outcome)
                self.onChange?(self.state)
            }
            self?.worker = nil
            self?.reportIfFinished()
        }
    }

    private func reportIfFinished() {
        guard summaryPending, state.hasFinishedRun else { return }
        summaryPending = false
        onFinished?(state, runIsAutomatic)
    }
}

import AppKit
import Foundation
import GRDB

/// The "Repair Catalog" sheet's brain (engine: `CatalogHealth`, `CatalogRepair`, `CatalogDatabase+Backup`; rules: `CatalogRepairRules`).
///
/// It works on the catalog FILE, never on the open database, so it runs the same whether the catalog is open (File ▸ Check Catalog Health…,
/// the health alert) or failed to open (`CatalogOpenFailedView`). Nothing here touches the live file: every repair builds its result in a
/// scratch folder, the result is validated by the engine, and it is STAGED for the next launch (`applyPendingRestore` swaps it in and keeps
/// the old catalog as `-damaged`). A salvage result is shown to the user first and staged only after an explicit confirmation.
///
/// Cancel: the engine has no cancellation hook and SQLite work is never interrupted, so Cancel while an operation runs only marks the
/// result to be DISCARDED when the operation returns (`cancelRequested`); nothing is staged.
@MainActor
final class CatalogRepairModel: ObservableObject {
    // MARK: Types

    struct BackupEntry: Equatable, Identifiable {
        var url: URL
        var kind: CatalogBackupKind
        var date: Date?
        var photoCount: Int
        var needsMigration: Bool
        var id: String { url.path }
    }

    enum Operation: Equatable { case checking, quickRepair, salvage, staging }

    struct SalvageReview: Equatable {
        var url: URL
        var report: SalvageReport
    }

    /// A staging that found a restore already waiting for the next launch.
    enum PendingStage: Equatable {
        case restore(BackupEntry)
        case repaired(url: URL, photoCount: Int, what: String)
    }

    enum Step: Equatable {
        case choosing
        case working(Operation)
        case confirmingRestore(BackupEntry)
        case reviewingSalvage(SalvageReview)
        case pendingConflict(PendingStage)
        case staged(String)
    }

    /// Everything outside the model: injectable so tests never touch the real catalog folder, a real panel or the real engine.
    struct Seams {
        var catalogDirectory: () throws -> URL = { try CatalogDatabase.defaultCatalogDirectory() }
        /// Used only when the catalog is NOT open (open-failed): the file is checked through its own read-only connection.
        var check: @Sendable (_ path: String, _ thorough: Bool) -> CatalogHealthResult = { CatalogHealth.check(atPath: $0, thorough: $1) }
        /// Used when the catalog is open: runs through the app's own queue (see `CatalogHealthSeams.checkOpen`).
        var checkOpen: @Sendable (_ queue: DatabaseQueue, _ thorough: Bool) -> CatalogHealthResult = { CatalogHealth.check(using: $0, thorough: $1) }
        var inspectBackup: @Sendable (URL) throws -> CatalogFileInfo = { try CatalogDatabase.inspectCatalogFile(at: $0) }
        /// `live`: the app's open queue when the catalog is open (the copy is then taken through SQLite's backup API), nil for the file-only case.
        var quickRepair: @Sendable (_ damaged: URL, _ scratch: URL, _ live: DatabaseQueue?) throws -> RepairOutcome = {
            try CatalogRepair.quickRepair(damaged: $0, scratchDir: $1, liveSource: $2)
        }
        var salvage: @Sendable (_ damaged: URL, _ scratch: URL, _ live: DatabaseQueue?) throws -> SalvageOutcome = {
            try CatalogRepair.salvage(damaged: $0, scratchDir: $1, liveSource: $2)
        }
        var stageRepaired: @Sendable (_ validated: URL, _ scratch: URL, _ catalogDir: URL) throws -> CatalogFileInfo = {
            try CatalogRepair.stageRepaired(validated: $0, scratchDir: $1, catalogDir: $2)
        }
        var stageRestore: @Sendable (_ backup: URL, _ catalogDir: URL) throws -> CatalogFileInfo = {
            try CatalogDatabase.stageRestore(from: $0, into: $1)
        }
        var revealInFinder: @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        var quit: @MainActor () -> Void = { NSApp.terminate(nil) }
        var now: () -> Date = { Date() }
        /// One retry of the quit after this many seconds (a by-eye guess, not measured), in case the first attempt landed while the window still had
        /// an attachment. Nil = no retry. If the first quit worked the process is gone and this never runs.
        var quitRetryDelay: TimeInterval? = 1.0
    }

    static let feedbackTitle = "Repair Catalog"
    /// How many backups the sheet lists (newest valid first).
    static let backupListLimit = 8

    // MARK: State

    @Published var isPresented = false { didSet { publishBusy() } }
    @Published private(set) var step: Step = .choosing { didSet { publishBusy() } }
    /// What the last check said (nil while it has not run yet).
    @Published private(set) var finding: CatalogHealthResult?
    @Published private(set) var backups: [BackupEntry] = []
    @Published private(set) var backupsLoaded = false
    @Published private(set) var status: SheetStatus?
    /// The finished action's result, relayed to the window's one feedback inbox by `CatalogRepairDialogModifier`.
    @Published var feedback: Feedback?
    /// The must-read 'staged' notice, released into `feedback` only when the sheet closes without Quit Now.
    private(set) var stagedNotice: Feedback?
    /// Set by `quitNow()`; the sheet's `onDismiss` (`sheetDidDismiss`) performs the quit once the sheet is really gone.
    private(set) var quitAfterDismiss = false

    var seams = Seams()

    private weak var catalog: CatalogModel?
    private var cancelRequested = false
    private var scratchDir: URL?
    private var generation = 0

    /// The sheet is up or an operation is running.
    var isBusy: Bool { isPresented }
    var isWorking: Bool { if case .working = step { return true } else { return false } }

    var options: [CatalogRepairOption] { CatalogRepairRules.options(for: finding, hasBackups: !backups.isEmpty) }

    private func publishBusy() { catalog?.refreshRepairBusy() }

    // MARK: Opening

    /// Starts a session. `initial` is a result the caller already has (the health state); nil runs a check first (thorough when asked).
    func begin(initial: CatalogHealthResult?, thorough: Bool = false, catalog: CatalogModel?) {
        guard !isPresented else { return }
        self.catalog = catalog
        generation += 1
        let mine = generation
        cancelRequested = false
        quitAfterDismiss = false
        stagedNotice = nil
        finding = initial
        backups = []
        backupsLoaded = false
        status = nil
        step = .choosing
        removeAllScratch()
        isPresented = true
        Task { await loadBackups(generation: mine) }
        if initial == nil { Task { await runCheck(thorough: thorough, generation: mine) } }
    }

    private func catalogFile() throws -> URL {
        try seams.catalogDirectory().appendingPathComponent("catalog.sqlite")
    }

    private func runCheck(thorough: Bool, generation mine: Int) async {
        step = .working(.checking)
        let check = seams.check
        let checkOpen = seams.checkOpen
        let queue = catalog?.database?.dbQueue
        do {
            let path = try catalogFile().path
            let result = await Task.detached { () -> CatalogHealthResult in
                if let queue { return checkOpen(queue, thorough) }
                return check(path, thorough)
            }.value
            guard mine == generation else { return }
            finding = result
            if case .couldNotCheck(let reason) = result { setStatus(CatalogHealthMessages.couldNotCheck(reason: reason), .caution) }
        } catch {
            guard mine == generation else { return }
            setStatus("Couldn\u{2019}t find the catalog: \(Self.describe(error))", .error)
        }
        step = .choosing
    }

    private func loadBackups(generation mine: Int) async {
        let inspect = seams.inspectBackup
        let limit = Self.backupListLimit
        do {
            let directory = CatalogDatabase.backupsDirectory(in: try seams.catalogDirectory())
            let entries = await Task.detached { Self.listBackups(in: directory, inspect: inspect, limit: limit) }.value
            guard mine == generation else { return }
            backups = entries
        } catch {
            guard mine == generation else { return }
            backups = []
        }
        backupsLoaded = true
    }

    /// The newest valid backups first. Every file is judged by `inspect` (the engine's own `inspectCatalogFile`): one that fails is not offered.
    nonisolated static func listBackups(in directory: URL, inspect: (URL) throws -> CatalogFileInfo, limit: Int) -> [BackupEntry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let candidates = names.compactMap { name -> (String, CatalogBackupKind, String)? in
            guard let parsed = CatalogDatabase.parseBackupFileName(name), CatalogRepairRules.isRestorable(parsed.kind) else { return nil }
            return (name, parsed.kind, parsed.stamp)
        }.sorted { ($0.2, $0.0) > ($1.2, $1.0) }
        var out: [BackupEntry] = []
        for (name, kind, stamp) in candidates {
            if out.count >= limit { break }
            let url = directory.appendingPathComponent(name)
            guard let info = try? inspect(url) else { continue }
            out.append(BackupEntry(url: url, kind: kind, date: CatalogRepairRules.backupDate(fromStamp: stamp),
                                   photoCount: info.photoCount, needsMigration: info.needsMigration))
        }
        return out
    }

    // MARK: Quick repair

    func startQuickRepair() {
        guard step == .choosing, options.contains(.quickRepair) else { return }
        let damaged: URL
        let scratch: URL
        do { damaged = try catalogFile(); scratch = try makeScratch() } catch { fail("Couldn\u{2019}t start the repair: \(Self.describe(error))"); return }
        step = .working(.quickRepair)
        setStatus("Rebuilding the catalog\u{2019}s indexes in a copy\u{2026}", .info)
        cancelRequested = false
        let engine = seams.quickRepair
        let live = catalog?.database?.dbQueue
        let mine = generation
        Task {
            let result = await Task.detached { Result { try engine(damaged, scratch, live) } }.value
            guard mine == generation else { return }
            if cancelRequested { discardAfterCancel(); return }
            switch result {
            case .failure(let error):
                removeScratch()
                step = .choosing
                setStatus("The quick repair failed: \(Self.describe(error)) Try \u{201C}Recover what is readable\u{201D} or a backup.", .error)
            case .success(.notApplicable(let reason)):
                removeScratch()
                step = .choosing
                setStatus("Quick repair can\u{2019}t fix this file: \(reason) Try \u{201C}Recover what is readable\u{201D} or a backup.", .caution)
            case .success(.repaired(let repaired)):
                stage(.repaired(url: repaired.url, photoCount: repaired.photoCount, what: "a repaired catalog"))
            }
        }
    }

    // MARK: Salvage

    func startSalvage() {
        guard step == .choosing, options.contains(.salvage) else { return }
        let damaged: URL
        let scratch: URL
        do { damaged = try catalogFile(); scratch = try makeScratch() } catch { fail("Couldn\u{2019}t start the recovery: \(Self.describe(error))"); return }
        step = .working(.salvage)
        setStatus("Reading what can be read into a new catalog\u{2026} this can take a while.", .info)
        cancelRequested = false
        let engine = seams.salvage
        let live = catalog?.database?.dbQueue
        let mine = generation
        Task {
            let result = await Task.detached { Result { try engine(damaged, scratch, live) } }.value
            guard mine == generation else { return }
            if cancelRequested { discardAfterCancel(); return }
            switch result {
            case .failure(let error):
                removeScratch()
                step = .choosing
                setStatus("Couldn\u{2019}t recover the catalog: \(Self.describe(error))", .error)
            case .success(let outcome):
                // Nothing is staged yet: the user reads the report and confirms (`confirmSalvage`).
                step = .reviewingSalvage(SalvageReview(url: outcome.url, report: outcome.report))
                setStatus(CatalogRepairRules.salvageCompareNote, .caution)
            }
        }
    }

    /// The user confirmed the salvage result ("Use Recovered Catalog"). Stages it; ONLY reachable from `.reviewingSalvage`.
    func confirmSalvage() {
        guard case .reviewingSalvage(let review) = step else { return }
        stage(.repaired(url: review.url, photoCount: review.report.photoCount, what: "a recovered catalog"))
    }

    /// Cancel on the review: the scratch result is deleted and nothing is staged.
    func discardSalvage() {
        guard case .reviewingSalvage = step else { return }
        removeScratch()
        step = .choosing
        setStatus("Nothing was changed. The recovered copy was discarded.", .info)
    }

    // MARK: Restore

    func chooseBackup(_ entry: BackupEntry) {
        guard step == .choosing else { return }
        step = .confirmingRestore(entry)
        setStatus(nil)
    }

    func cancelRestoreChoice() {
        guard case .confirmingRestore = step else { return }
        step = .choosing
    }

    func confirmRestore() {
        guard case .confirmingRestore(let entry) = step else { return }
        stage(.restore(entry))
    }

    // MARK: Staging

    /// Stages `what`. A restore already waiting for the next launch is never replaced silently: it becomes `.pendingConflict` and the user
    /// decides (`discardEarlierRestoreAndContinue` / `keepEarlierRestore`).
    private func stage(_ what: PendingStage) {
        let directory: URL
        do { directory = try seams.catalogDirectory() } catch { fail("Couldn\u{2019}t stage it: \(Self.describe(error))"); return }
        let pending = directory.appendingPathComponent(CatalogDatabase.pendingRestoreFileName)
        if FileManager.default.fileExists(atPath: pending.path) {
            step = .pendingConflict(what)
            setStatus(nil)
            return
        }
        step = .working(.staging)
        setStatus("Staging for the next launch\u{2026} this step can\u{2019}t be cancelled.", .info)
        let scratch = scratchDir
        let stageRepaired = seams.stageRepaired
        let stageRestore = seams.stageRestore
        let mine = generation
        Task {
            let result = await Task.detached { () -> Result<(CatalogFileInfo, String), Error> in
                Result {
                    switch what {
                    case .restore(let entry):
                        return (try stageRestore(entry.url, directory), "the backup")
                    case .repaired(let url, _, let label):
                        guard let scratch else { throw CatalogRepairError.notInScratch }
                        return (try stageRepaired(url, scratch, directory), label)
                    }
                }
            }.value
            guard mine == generation else { return }
            switch result {
            case .success(let (info, label)):
                removeScratch()
                let text = CatalogHealthMessages.stagedMessage(photoCount: info.photoCount, what: label)
                step = .staged(text)
                setStatus(nil)
                // Held until the sheet closes WITHOUT quitting: posted now it would attach an alert to the window just as Quit Now needs it clear.
                stagedNotice = .notice(Self.feedbackTitle, text)
            case .failure(let error):
                if let repairError = error as? CatalogRepairError, repairError == .restoreAlreadyPending {
                    step = .pendingConflict(what)
                    setStatus(nil)
                } else {
                    // The scratch file stays only while the user can still act on it: a repaired result that failed to stage is deleted.
                    removeScratch()
                    step = .choosing
                    setStatus("Couldn\u{2019}t prepare it: \(Self.describe(error)) Your catalog was not changed.", .error)
                }
            }
        }
    }

    /// The user confirmed discarding the earlier staged restore; the staging then continues.
    func discardEarlierRestoreAndContinue() {
        guard case .pendingConflict(let what) = step else { return }
        do {
            let pending = try seams.catalogDirectory().appendingPathComponent(CatalogDatabase.pendingRestoreFileName)
            if FileManager.default.fileExists(atPath: pending.path) { try FileManager.default.removeItem(at: pending) }
        } catch {
            setStatus("Couldn\u{2019}t discard the earlier restore: \(Self.describe(error))", .error)
            return
        }
        stage(what)
    }

    /// The user keeps the earlier staged restore: whatever was about to be staged is dropped (a scratch result is deleted).
    func keepEarlierRestore() {
        guard case .pendingConflict(let what) = step else { return }
        if case .repaired = what { removeScratch() }
        step = .choosing
        setStatus("The earlier restore is still waiting for the next launch. Nothing was changed.", .info)
    }

    // MARK: Cancel / close

    /// Cancel while an operation runs: its result will be discarded when it returns (see the type's note).
    func cancelWork() {
        // Staging cannot be cancelled: it would still finish, so Cancel is refused (the sheet disables the button too).
        guard isWorking, step != .working(.staging) else { return }
        cancelRequested = true
        setStatus("Cancelling\u{2026} the step in progress has to finish first; nothing will be used.", .caution)
    }

    private func discardAfterCancel() {
        cancelRequested = false
        removeScratch()
        step = .choosing
        setStatus("Cancelled. Nothing was changed.", .info)
    }

    /// Done: closes the sheet and deletes any scratch result. Refused while an operation runs.
    func close() {
        guard !isWorking else { return }
        generation += 1
        removeAllScratch()
        step = .choosing
        if !quitAfterDismiss, let notice = stagedNotice { feedback = notice }
        stagedNotice = nil
        isPresented = false
    }

    /// The Escape / Cancel button, by step.
    func cancelOrBack() {
        switch step {
        case .working: cancelWork()
        case .confirmingRestore: cancelRestoreChoice()
        case .reviewingSalvage: discardSalvage()
        case .pendingConflict: keepEarlierRestore()
        case .choosing, .staged: close()
        }
    }

    func showDamagedCatalogInFinder() {
        guard let file = try? catalogFile() else { return }
        seams.revealInFinder(file)
    }

    /// Quit Now (staged step only): closes the sheet and asks for the quit; `sheetDidDismiss` (the sheet's `onDismiss`) runs it once the sheet is
    /// really gone. A quit is refused while a window has a sheet attached, and `close()` only flips `isPresented` (SwiftUI dismisses on a later
    /// update), so neither a synchronous nor a next-turn terminate is enough. The staged notice is dropped on this path (the sheet showed it).
    /// The staged restore file is not touched.
    func quitNow() {
        guard case .staged = step else { return }
        quitAfterDismiss = true
        stagedNotice = nil
        close()
    }

    /// The sheet's `onDismiss`: performs a requested quit on the next main turn, with at most one delayed retry.
    func sheetDidDismiss() {
        guard quitAfterDismiss else { return }
        quitAfterDismiss = false
        let quit = seams.quit
        DispatchQueue.main.async { quit() }
        if let delay = seams.quitRetryDelay {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { quit() }
        }
    }

    // MARK: Scratch

    private func scratchRoot() throws -> URL {
        try seams.catalogDirectory().appendingPathComponent("Repair", isDirectory: true)
    }

    private func makeScratch() throws -> URL {
        let dir = try scratchRoot().appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        scratchDir = dir
        return dir
    }

    /// Deletes this run's scratch folder (and with it any repaired result not yet staged).
    private func removeScratch() {
        if let scratchDir { try? FileManager.default.removeItem(at: scratchDir) }
        scratchDir = nil
    }

    /// Also removes folders an earlier run left behind (a crash): the root holds nothing but run folders. Never touches the Backups folder.
    private func removeAllScratch() {
        removeScratch()
        guard let root = try? scratchRoot(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix("run-") { try? FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
    }

    /// Launch-time cleanup of run folders a crashed repair left behind (nothing runs at launch). Pure file work, safe off the main actor.
    nonisolated static func removeStaleScratch(catalogDirectory: URL) {
        let root = catalogDirectory.appendingPathComponent("Repair", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix("run-") { try? FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
    }

    // MARK: Status

    private func setStatus(_ text: String?, _ tone: SheetStatus.Tone = .info) {
        status = text.map { SheetStatus(text: $0, tone: tone) }
    }

    private func fail(_ text: String) {
        removeScratch()
        step = .choosing
        setStatus(text, .error)
    }

    nonisolated static func describe(_ error: Error) -> String {
        let text = (error as? CatalogDatabaseError)?.message ?? error.localizedDescription
        return text.hasSuffix(".") ? text : text + "."
    }
}

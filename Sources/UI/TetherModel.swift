import AppKit
import Foundation

/// "Tether…": while a session runs, every photo that appears in the source is downloaded into the destination folder (named by a
/// `NamingTemplate`), added to the Library and, as the user chose, selected or opened. The source is a folder the camera software writes into
/// (`FolderTetherSource`, tested) or a camera on USB (`CameraTetherSource`, UNVERIFIED on hardware); both sit behind `TetherSource`, so every
/// rule here is tested with a fake.
///
/// Safety rules (tested): the source is only READ; nothing is ever deleted from a camera or a watched folder; a photo is staged in a hidden temp
/// file, size-checked, and published without overwriting anything (`TetherIngest`); a photo that arrives while another file tool is busy WAITS in
/// a queue (it is never dropped) and is checked again before it is added; only photos that reached the destination are added to the Library.
@MainActor
final class TetherModel: ObservableObject {
    @Published var options: TetherOptions
    @Published private(set) var sourceFolder: URL?
    @Published private(set) var destination: URL?
    /// The sheet is up (set by `TetherDialogModifier`).
    @Published var isPresenting = false { didSet { publishBusy() } }
    @Published private(set) var isRunning = false
    /// A photo is being downloaded and added right now; mirrored to `CatalogModel.tetherBusy`.
    @Published private(set) var isIngesting = false { didSet { publishBusy() } }
    @Published private(set) var receivedCount = 0
    @Published private(set) var failedCount = 0
    @Published private(set) var waitingCount = 0
    @Published private(set) var lastName: String?
    @Published private(set) var deviceName: String?
    /// Shown inside the sheet (a refusal that leaves it open).
    @Published private(set) var sheetError: String?
    /// The finished action's result, relayed to the window's one feedback inbox.
    @Published var feedback: Feedback?
    nonisolated static let feedbackTitle = "Tether"

    var statusLine: String {
        TetherSummary.statusLine(running: isRunning, device: deviceName, kind: options.source, received: receivedCount,
                                 failed: failedCount, last: lastName, waiting: waitingCount)
    }
    var activityItem: ActivityItem? { isRunning ? .tethering(received: receivedCount, waiting: waitingCount) : nil }

    private weak var catalog: CatalogModel?
    private let preferences: AppPreferences
    private let chooseFolder: (_ message: String, _ prompt: String, _ canCreate: Bool) -> URL?
    private let makeSource: (TetherOptions, URL?) -> TetherSource
    private let environment: TetherIngest.Environment
    /// Seconds between busy re-checks (a by-eye convention).
    var retryDelay: TimeInterval = 3
    /// Reads the destination to find where `{seq}` continues; injectable so a test can hold the scan.
    var sequenceScan: @Sendable (TetherOptions, URL) -> Int = TetherSequenceScan.sequenceStart
    /// Opens a photo in the Editor; returns false when that is not possible right now (set by `TetherDialogModifier`).
    var openPhoto: ((URL) -> Bool)?

    private var source: TetherSource?
    private var providers: RenameProviders?
    private var token = UUID()
    private var queue: [TetherRemoteFile] = []
    private var seen: Set<String> = []
    /// Failed attempts per file id in this session (a failure is retried, up to `maxAttempts`, before it is reported).
    private var attempts: [String: Int] = [:]
    nonisolated static let maxAttempts = 3
    private var namer = TetherNamer()
    private var draining = false
    private var drainTask: Task<Void, Never>?
    /// A stop that arrived while a photo was being copied: the summary and the release of the folders wait for that photo to finish.
    private var pendingFinish: (reason: String?, notDownloaded: Int)?
    private var scopes: [URL] = []
    private var shownDestination = false

    init(
        preferences: AppPreferences = .shared,
        chooseFolder: @escaping (String, String, Bool) -> URL? = ImportCopyModel.runPanel,
        makeSource: @escaping (TetherOptions, URL?) -> TetherSource = TetherModel.liveSource,
        environment: TetherIngest.Environment = .live
    ) {
        self.preferences = preferences
        self.chooseFolder = chooseFolder
        self.makeSource = makeSource
        self.environment = environment
        options = preferences.tetherOptions
    }

    nonisolated static func liveSource(options: TetherOptions, folder: URL?) -> TetherSource {
        switch options.source {
        case .folder: return FolderTetherSource(folder: folder ?? URL(fileURLWithPath: "/"))
        case .camera: return CameraTetherSource()
        }
    }

    private func publishBusy() {
        catalog?.tetherBusy = isIngesting
        catalog?.tetherSheetPresented = isPresenting
    }

    // MARK: - The sheet

    func present(catalog: CatalogModel) {
        self.catalog = catalog
        guard !isPresenting else { return }
        if !isRunning { options = preferences.tetherOptions }
        sheetError = nil
        isPresenting = true
    }

    func dismiss() {
        isPresenting = false
        sheetError = nil
    }

    func chooseSourceFolder() {
        guard !isRunning else { return }
        guard let folder = chooseFolder("Choose the folder your camera software saves new photos into.", "Choose", false) else { return }
        sheetError = destination.flatMap { TetherIngest.destinationProblem($0, source: folder) }
        sourceFolder = sheetError == nil ? folder : nil
    }

    func chooseDestination() {
        guard !isRunning else { return }
        guard let folder = chooseFolder("Choose (or create) the folder tethered photos are saved into.", "Choose", true) else { return }
        sheetError = TetherIngest.destinationProblem(folder, source: options.source == .folder ? sourceFolder : nil)
        destination = sheetError == nil ? folder : nil
    }

    var templateError: NamingError? { NamingTemplate.validate(options.renameTemplate) }

    var canStart: Bool {
        guard !isRunning, destination != nil, templateError == nil else { return false }
        return options.source == .camera || sourceFolder != nil
    }

    /// The first photos' names, for the sheet's preview (pure rules, no disk access).
    func previewLines() -> [String] {
        guard templateError == nil, case .success(let template) = NamingTemplate.compile(options.renameTemplate) else { return [] }
        var namer = TetherNamer()
        let sample = Date(timeIntervalSince1970: 1_700_000_000)
        return ["DSC_0001.NEF", "DSC_0001.JPG", "DSC_0002.NEF"].compactMap { name in
            guard case .success(let base) = namer.baseName(for: name, template: template, captureDate: sample) else { return nil }
            let folder = ImportCopyPlan.destinationFolder(root: URL(fileURLWithPath: "/"), date: sample, subfolders: options.subfolders)
            let relative = folder.path == "/" ? "" : String(folder.path.dropFirst()) + "/"
            return "\(name) → \(relative)\(base).\(URL(fileURLWithPath: name).pathExtension)"
        }
    }

    // MARK: - Start / stop

    private func refusal(_ providers: RenameProviders, _ catalog: CatalogModel) -> String? {
        if catalog.isRenameInProgress { return CatalogModel.renameInProgressMessage }
        return providers.busyReason()
    }

    /// Begins a session. Refused (the sheet stays open with the reason) while another tool is busy.
    func start(providers: RenameProviders, catalog: CatalogModel) {
        self.catalog = catalog
        self.providers = providers
        guard canStart, let destination else { return }
        // A stopped session's last photo may still be copying (into the same folder, with the old counters): wait for it.
        if isIngesting || draining || pendingFinish != nil { sheetError = "The previous session is still finishing its last photo. Try again in a moment."; return }
        if let reason = refusal(providers, catalog) { sheetError = reason; return }
        let folderForSource = options.source == .folder ? sourceFolder : nil
        if let problem = TetherIngest.destinationProblem(destination, source: folderForSource) { sheetError = problem; return }
        // A folder the Library already watches for new photos would import the camera's originals as well as the copies.
        // Compared by the same key as the destination check (symlinks resolved, standardized, NFC, case-insensitive). Turning "Watch for New
        // Photos" ON for this folder after the session has started is not guarded (see docs/TETHERING_NOTES.md).
        if let folderForSource, catalog.watchedFolderPaths.contains(where: { TetherIngest.folderKey(URL(fileURLWithPath: $0)) == TetherIngest.folderKey(folderForSource) }) {
            sheetError = "That folder is also set to \u{201C}Watch for New Photos\u{201D} in the Library, which would import the originals as well as the copies. Turn that off first, or choose another folder."
            return
        }
        preferences.tetherOptions = options

        for url in [destination] + (folderForSource.map { [$0] } ?? []) where url.startAccessingSecurityScopedResource() { scopes.append(url) }
        let newToken = UUID()
        token = newToken
        let source = makeSource(options, folderForSource)
        self.source = source
        queue = []
        seen = []
        attempts = [:]
        namer = TetherNamer()
        let startOptions = options
        receivedCount = 0
        failedCount = 0
        waitingCount = 0
        lastName = nil
        deviceName = nil
        shownDestination = false
        sheetError = nil
        isRunning = true
        // Sweeping and starting the source touch the disk (a card, a network volume): off the main thread.
        Task { [weak self] in
            // The destination's own listing (to continue `{seq}` after the numbers already there) is blocking disk I/O too.
            let scan = self?.sequenceScan ?? TetherSequenceScan.sequenceStart
            let sequenceStart = await Task.detached { () -> Int in
                TetherIngest.sweepStaleTempFiles(in: destination)
                return scan(startOptions, destination)
            }.value
            // Stopped (or restarted) while the destination was being read: the source is never started for a session that is over.
            guard let self, self.token == newToken else { return }
            // No event can arrive before the source starts below, so the namer is in place before the first photo.
            self.namer = TetherNamer(sequenceStart: sequenceStart)
            let result = await source.start { [weak self] event in
                Task { @MainActor in self?.handle(event, token: newToken) }
            }
            guard self.token == newToken else {
                if result == .started { source.stop() }   // stopped while it was starting
                return
            }
            if case .failed(let reason) = result {
                self.isRunning = false
                self.token = UUID()
                self.source = nil
                self.releaseScopes()
                self.sheetError = reason
            }
        }
    }

    /// Stops the session (the Stop button, the activity strip, or the source going away). Photos still waiting were never downloaded: they
    /// stay where they are (on the camera, in the folder).
    func stop() { end(reason: nil) }

    private func end(reason: String?) {
        guard isRunning else { return }
        isRunning = false   // from here events are ignored and the drain loop leaves after the photo in flight
        source?.stop()
        let notDownloaded = queue.count
        queue = []
        waitingCount = 0
        if isIngesting {
            // The photo being copied is finished (and counted) first: the folders stay open and the summary waits for it.
            pendingFinish = (reason, notDownloaded)
        } else {
            drainTask?.cancel()
            finish(reason: reason, notDownloaded: notDownloaded)
        }
    }

    private func finishIfPending() {
        guard let pending = pendingFinish, !isIngesting else { return }
        pendingFinish = nil
        finish(reason: pending.reason, notDownloaded: pending.notDownloaded)
    }

    private func finish(reason: String?, notDownloaded: Int) {
        token = UUID()
        source = nil
        releaseScopes()
        let summary = TetherSummary.photos(receivedCount) + " added"
        var lines = [reason ?? "Tethering stopped."]
        lines.append(summary + (failedCount > 0 ? ", \(failedCount) failed." : "."))
        if notDownloaded > 0 {
            lines.append("\(TetherSummary.photos(notDownloaded)) had not been downloaded yet and were left where they are.")
        }
        lines.append("Nothing was deleted from the camera or the watched folder.")
        let kind: FeedbackKind = reason != nil || failedCount > 0 || notDownloaded > 0 ? .incomplete : .done
        feedback = Feedback(kind: kind, title: Self.feedbackTitle, message: lines.joined(separator: "\n"))
    }

    private func releaseScopes() {
        for url in scopes { url.stopAccessingSecurityScopedResource() }
        scopes = []
    }

    // MARK: - Events

    func handle(_ event: TetherEvent, token eventToken: UUID) {
        guard isRunning, eventToken == token else { return }
        switch event {
        case .device(let name):
            deviceName = name
        case .ended(let reason):
            end(reason: reason)
        case .newFile(let file):
            guard TetherIngest.isPhotoName(file.name) else { return }
            guard seen.insert(file.id).inserted else { return }
            queue.append(file)
            waitingCount = queue.count
            pump()
        }
    }

    private func pump() {
        guard !draining, isRunning, !queue.isEmpty, let catalog else { return }
        draining = true
        drainTask = Task { [weak self] in
            await self?.drain(catalog: catalog)
            self?.draining = false
            self?.finishIfPending()
        }
    }

    /// Adds the queued photos one at a time, oldest first. A photo waits (checked again every `retryDelay`) while another file tool is busy.
    private func drain(catalog: CatalogModel) async {
        while isRunning, let next = queue.first {
            if gateReason(catalog: catalog) != nil {
                try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
                continue
            }
            queue.removeFirst()
            waitingCount = queue.count
            isIngesting = true
            let outcome = await ingest(next, catalog: catalog)
            isIngesting = false
            switch outcome {
            case .added, .skipped:
                attempts[next.id] = nil
                source?.finished(next, success: true)
            case .abandoned:
                source?.finished(next, success: false)
            case .failed(let reason, let retryable):
                let tries = (attempts[next.id] ?? 0) + 1
                if retryable && tries < Self.maxAttempts && isRunning {
                    // Offered again here, at the back of the queue, after the usual pause (still counted as waiting, so a Stop reports it).
                    attempts[next.id] = tries
                    queue.append(next)
                    waitingCount = queue.count
                    try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
                } else {
                    // The last attempt: reported ONCE, and the source is told the file is handled so it never offers it again.
                    attempts[next.id] = nil
                    failedCount += 1
                    // A failed file is a result the user asked for and did not get: an alert, never a toast.
                    catalog.post(.error(Self.feedbackTitle, "\u{201C}\(next.name)\u{201D} was not added.\n\(reason)\nNothing was deleted from the camera or the watched folder."))
                    source?.finished(next, success: true)
                }
            }
            waitingCount = queue.count
        }
    }

    /// Why a waiting photo cannot be added yet (another file tool, a rename, a load, a dialog...), or nil. Re-read before every photo: the
    /// providers read the window's live state. `fileToolBusy` is the drop import / XMP / Trash / Copy gate the providers do not all cover.
    func gateReason(catalog: CatalogModel) -> String? {
        guard let providers else { return nil }
        if let reason = refusal(providers, catalog) { return reason }
        if catalog.fileToolBusy && !isIngesting { return "Another file task is running." }
        return nil
    }

    private enum IngestOutcome {
        case added
        /// Not a photo this app imports (nothing to do, nothing wrong).
        case skipped
        /// The download was abandoned because the session was stopped, or the session changed: neither a failure nor a retry.
        case abandoned
        /// `retryable` is false once the file is already in the destination (a retry would save a second copy).
        case failed(String, retryable: Bool)
    }

    /// Downloads, names and registers one photo.
    private func ingest(_ file: TetherRemoteFile, catalog: CatalogModel) async -> IngestOutcome {
        guard let destination else { return .abandoned }
        let myToken = token
        let environment = self.environment
        let options = self.options
        let staged = await Task.detached { await TetherIngest.stage(file, in: destination, environment: environment) }.value
        let temp: URL
        switch staged {
        case .failure(let reason):
            // Pressing Stop abandons the download in flight: that is not a failure, the photo simply was not downloaded.
            // Only the source's own stop error counts: any other error during a pending stop (a full disk, a vanished source) is real.
            if pendingFinish != nil, reason.abandonedByStop { pendingFinish?.notDownloaded += 1; return .abandoned }
            return .failed(reason.text, retryable: true)
        case .success(let url): temp = url
        }
        let startNamer = namer
        let (outcome, endNamer) = await Task.detached { () -> (TetherIngest.Outcome, TetherNamer) in
            var namer = startNamer
            let outcome = TetherIngest.commit(staged: temp, file: file, destination: destination, options: options, namer: &namer, environment: environment)
            return (outcome, namer)
        }.value
        guard myToken == token else { return .abandoned }   // defensive: start() is refused while a copy is in flight, so this cannot happen today
        namer = endNamer
        let url: URL
        switch outcome {
        case .saved(let saved): url = saved
        case .skipped: return .skipped
        case .failed(let reason): return .failed(reason, retryable: true)
        }
        do {
            _ = try await catalog.registerCopiedPhotos([url], under: destination)
        } catch {
            // The file is safely in the destination; only the Library row is missing (a later import of the folder adds it).
            return .failed("Saved as \u{201C}\(url.lastPathComponent)\u{201D} but could not be added to the Library: \(error.localizedDescription)", retryable: false)
        }
        await showNewest(url, catalog: catalog)
        guard myToken == token else { return .abandoned }   // defensive, as above
        // Counted once the photo is saved, in the Library AND shown, so a status that says "added" is true in every respect.
        receivedCount += 1
        lastName = url.lastPathComponent
        return .added
    }

    // MARK: - The newest photo

    private func showNewest(_ url: URL, catalog: CatalogModel) async {
        guard options.newest != .nothing, let photo = try? await catalog.catalogedPhoto(atPath: url.path), let id = photo.id else { return }
        if !shownDestination || !catalog.displayedPhotos.contains(where: { $0.id == id }) {
            let folder = url.deletingLastPathComponent().path
            if let collection = catalog.collections.first(where: { $0.isFolder && $0.folderPath == folder }), let collectionID = collection.id {
                catalog.selectedFilter = .collection(collectionID)
            } else {
                catalog.selectedFilter = .allPhotos
            }
            shownDestination = true
            await catalog.refresh()
        }
        if catalog.displayedPhotos.contains(where: { $0.id == id }) { catalog.setSelection([id]) }
        if options.newest == .openInEditor { _ = openPhoto?(url) }
    }
}

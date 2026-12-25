import AppKit
import Foundation

/// The UI-facing coordinator for batch export (Phase 5 slice 1) —
/// deliberately kept in `Sources/UI`, not `Sources/Rendering`, mirroring
/// `CatalogModel`'s own separation from `Sources/Catalog` (the actual
/// export engine, `PhotoExporter`, stays UI-free).
///
/// `completed` = photos FINISHED (success or failure), 0 while the first is in flight; the photo in flight has index `completed`.
struct ExportProgress: Equatable {
    var completed: Int
    var total: Int
}

@MainActor
final class ExportModel: ObservableObject {
    @Published var isPresentingOptions = false
    @Published var settings: ExportSettings {
        didSet { if settings != oldValue { store.save(settings) } }
    }
    /// The result of the last export, taken by `feedbackAlert`. Written ONCE per completed action.
    @Published var feedback: Feedback?
    @Published private(set) var isExporting = false
    @Published private(set) var progress: ExportProgress?
    /// The user asked to stop. Read by the export loop at the TOP of each photo on the MainActor, so the photo in flight always finishes
    /// (it is staged and committed atomically) and nothing is ever cut off mid-write. A flag, never `Task.cancel()`: Task cancellation
    /// could throw out of the awaited render or `RawDecoder.RenderGate` in the middle of a photo.
    @Published private(set) var isCancelRequested = false

    private let store: ExportSettingsStore
    nonisolated static let feedbackTitle = "Export"

    /// The saved Export presets, in saved order (see `ExportPreset`). Every change is written straight through to the store.
    @Published private(set) var presets: [ExportPreset]
    private let presetStore: ExportPresetStore
    private let avifProbe: @Sendable () -> Bool
    private let webpProbe: @Sendable () -> Bool

    /// Whether the HDR probe has answered and been applied (tests wait on it).
    @Published private(set) var hdrProbeApplied = false
    private let hdrProbe: @Sendable () -> Bool

    /// Whether the gain-map probe has answered (the sheet re-reads the cached answer when this flips; until then the choice is hidden).
    @Published private(set) var gainMapProbeApplied = false
    private let gainMapProbe: @Sendable (ExportFormat) -> Bool

    init(
        store: ExportSettingsStore = ExportSettingsStore(), hdrProbe: @escaping @Sendable () -> Bool = { HDRExportSupport.isWritable },
        gainMapProbe: @escaping @Sendable (ExportFormat) -> Bool = { GainMapSupport.isWritable(for: $0) },
        presetStore: ExportPresetStore = ExportPresetStore(),
        avifProbe: @escaping @Sendable () -> Bool = { AVIFSupport.isWritable },
        webpProbe: @escaping @Sendable () -> Bool = { WebPSupport.isWritable }
    ) {
        self.store = store
        self.presetStore = presetStore
        self.presets = presetStore.load()
        self.avifProbe = avifProbe
        self.webpProbe = webpProbe
        self.hdrProbe = hdrProbe
        self.gainMapProbe = gainMapProbe
        // A stored HDR choice is loaded as is (the probe is a real encode and must not run here, on the main thread) and reset below once
        // the background probe has answered. Every other coercion (AVIF, WebP, HDR on a non-HEIC format) still happens in `load`.
        self.settings = store.load(hdrWritable: true, gainMapWritable: { _ in true })
        // The AVIF probe (a real encode, about 190 ms cold) runs in the background so the first Export sheet does not wait for it.
        Task.detached(priority: .utility) { _ = AVIFSupport.isWritable }
        // Same for the HDR probe (two small HEIF encodes); a machine that cannot write HDR drops a remembered HDR choice back to SDR.
        Task.detached(priority: .utility) { [weak self, hdrProbe] in
            let writable = hdrProbe()
            await MainActor.run { self?.applyHDRProbeResult(writable: writable) }
        }
        // And the gain-map probe (a small HEIC and JPEG encode); a remembered gain-map choice is dropped where it cannot be written.
        Task.detached(priority: .utility) { [weak self, gainMapProbe] in
            let heic = gainMapProbe(.heic), jpeg = gainMapProbe(.jpeg)
            await MainActor.run { self?.applyGainMapProbeResult { $0 == .heic ? heic : jpeg } }
        }
    }

    /// The background probe's answer: a machine that cannot write HDR drops a remembered HDR choice back to SDR; one that can keeps it.
    func applyHDRProbeResult(writable: Bool) {
        settings = settings.resolvingHDR(writable: writable)
        hdrProbeApplied = true
    }

    /// The background gain-map probe's answer (per format).
    func applyGainMapProbeResult(writable: (ExportFormat) -> Bool) {
        gainMapProbeApplied = true
        settings = settings.resolvingGainMap(writable: writable)
    }

    /// The settings a run uses: a remembered HDR choice is checked against the probe once more here, closing the short window
    /// before the background probe has answered. (An SDR run never evaluates the probe.)
    /// Runs on the main actor: if an HDR export starts before the background probe has finished, the first read of the cached probe waits on the
    /// main thread for its two small HEIF encodes (rare and short). The same holds for the gain-map probe: a gain-map export that starts before
    /// the warm-up has finished runs its cold full encode (HEIC or JPEG) synchronously on the main actor; `GainMapSupport.isWritable(for:)` is
    /// not single-flight, so the warm-up and this call may both compute it (harmless: the same answer, written twice).
    func settingsForRun() -> ExportSettings { settings.resolvingHDR(writable: hdrProbe()).resolvingGainMap(writable: gainMapProbe) }

    // MARK: - Presets

    /// The preset whose settings equal what the sheet SHOWS, if any (`shown` = the model's settings with the sheet-local resize applied, see
    /// `ExportOptionsView.shownSettings`). Derived every time (no stored "selected" flag), so it can never be stale: changing any control
    /// after choosing a preset simply stops matching.
    func matchingPreset(for shown: ExportSettings) -> ExportPreset? {
        let target = shown.forComparison
        return presets.first { $0.settings.forComparison == target }
    }

    /// The preset with this name (same identity rule as the naming check), if any.
    func preset(named typed: String) -> ExportPreset? {
        guard let name = KeywordName.normalize(typed) else { return nil }
        let key = KeywordName.key(for: name)
        return presets.first { KeywordName.key(for: $0.name) == key }
    }

    /// Saves the sheet's current settings under a new name.
    @discardableResult
    func savePreset(named typed: String) -> ExportPresetNaming.Verdict {
        let verdict = ExportPresetNaming.verdict(for: typed, existing: presets)
        guard case .ok(let name) = verdict else { return verdict }
        var snapshot = settings
        snapshot.kind = .rendered // a preset is never an Original copy
        presets.append(ExportPreset(id: UUID(), name: name, settings: snapshot))
        presetStore.save(presets)
        return verdict
    }

    /// Replaces an existing preset's settings with the sheet's current ones (its name stays).
    func overwritePreset(id: UUID) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        var snapshot = settings
        snapshot.kind = .rendered
        presets[index].settings = snapshot
        presetStore.save(presets)
    }

    @discardableResult
    func renamePreset(id: UUID, to typed: String) -> ExportPresetNaming.Verdict {
        let verdict = ExportPresetNaming.verdict(for: typed, existing: presets, renaming: id)
        guard case .ok(let name) = verdict, let index = presets.firstIndex(where: { $0.id == id }) else { return verdict }
        presets[index].name = name
        presetStore.save(presets)
        return verdict
    }

    func deletePreset(id: UUID) {
        presets.removeAll { $0.id == id }
        presetStore.save(presets)
    }

    /// Makes the preset's settings the sheet's settings (and, through `settings.didSet`, the remembered last-used set). Goes through the same
    /// coercion as a launch (`ExportSettingsStore.coerced`): a format or HDR choice this Mac cannot write resets that field only. Always
    /// rendered: a preset never arms Original. A stored HDR or gain-map choice reads the cached probe on the main actor, the same accepted
    /// window as `settingsForRun()`: the answer is warmed in the background at launch, so it only waits if applied before that finished.
    func applyPreset(_ preset: ExportPreset) {
        var next = ExportSettingsStore.coerced(
            preset.settings, avifWritable: avifProbe(), webpWritable: webpProbe(), hdrWritable: hdrProbe(), gainMapWritable: gainMapProbe)
        next.kind = .rendered
        settings = next
    }

    /// Opens the format/quality/resize options sheet. The destination
    /// folder is picked AFTER the user confirms those options, in
    /// `runExport(photos:keywordsByPhotoID:infoByPhotoID:)`.
    func beginExport() {
        // Original (a byte copy that keeps the GPS) is never armed from an earlier sheet: this model lives as long as the window.
        settings.kind = .rendered
        isPresentingOptions = true
    }

    /// Asks the running export to stop after the photo in flight. Does nothing when no export is running (a stale click can never arm the
    /// next run: the flag is also cleared when a run starts and when it finishes). Pressing it twice is the same as once.
    func cancelExport() {
        guard isExporting else { return }
        isCancelRequested = true
    }

    /// Prompts for a destination folder, then exports every photo in
    /// `photos` into it using the current `settings`. One photo failing
    /// to export doesn't abort the batch — each is attempted
    /// independently and the final status message reports both counts.
    func runExport(photos: [Photo], keywordsByPhotoID: [Int64: [String]], infoByPhotoID: [Int64: PhotoInfo] = [:]) {
        guard !isExporting else { return }
        let originalCount = photos.count
        guard !photos.isEmpty else {
            feedback = Feedback(kind: .nothingToDo, title: Self.feedbackTitle, message: "No photos to export.")
            return
        }
        // Original files: virtual copies share their master's file, so each FILE is copied once. Done BEFORE the panel so
        // its count is the number of files that will really be copied.
        let settingsSnapshot = settingsForRun()
        let isOriginal = settingsSnapshot.kind == .original
        let batch = isOriginal ? PhotoExporter.photosForOriginalExport(photos) : photos
        let duplicatesSkipped = originalCount - batch.count

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        let wording = ExportSheetRules.folderPanel(count: batch.count, kind: settingsSnapshot.kind)
        panel.message = wording.message
        panel.prompt = wording.prompt
        guard panel.runModal() == .OK, let rawDestination = panel.url else { return }

        // Live debugging of this feature found the app's sandbox
        // entitlement was `user-selected.read-only` (`project.yml`) —
        // a hard sandbox-profile cap that made every export write fail
        // with "Operation not permitted" regardless of thread, write API,
        // or destination folder; fixed by changing it to
        // `user-selected.read-write` (re-verified live that the Open…
        // picker, which broke under this same entitlement once before,
        // still works). This bookmark round-trip (rather than using
        // `rawDestination` directly) was added and tested alongside that
        // entitlement fix, mirroring `ImageDocumentModel.requestFolderAccess`'s
        // own working pattern — kept as the proven-together combination
        // rather than stripped back down and re-verified in isolation.
        guard
            let bookmarkData = try? rawDestination.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        else {
            feedback = .error(Self.feedbackTitle, "Couldn't get access to the destination folder.")
            return
        }
        var isStale = false
        guard
            let destination = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        else {
            feedback = .error(Self.feedbackTitle, "Couldn't get access to the destination folder.")
            return
        }

        isExporting = true
        isCancelRequested = false
        progress = ExportProgress(completed: 0, total: batch.count)

        Task.detached { [weak self] in
            // `startAccessingSecurityScopedResource()` is called here, on
            // the SAME execution context as the writes it's guarding —
            // live-tested working in this configuration. This was only
            // ever tested together with the bookmark round-trip above and
            // the read-write entitlement fix, all applied at once; its
            // necessity independent of those wasn't isolated (Apple
            // documents this call as process-scoped, not thread-scoped,
            // so it may not be required) — kept as part of the
            // proven-together combination rather than re-verified alone.
            guard destination.startAccessingSecurityScopedResource() else {
                await MainActor.run {
                    self?.isExporting = false
                    self?.isCancelRequested = false
                    self?.progress = nil
                    self?.feedback = .error(Self.feedbackTitle, "Couldn't get access to the destination folder.")
                }
                return
            }
            defer { destination.stopAccessingSecurityScopedResource() }
            var succeeded = 0
            var failed = 0
            var firstFailureMessage: String?
            var overLimit = 0
            var truncated = 0
            var written: [URL] = []
            var cancelled = 0
            for (index, photo) in batch.enumerated() {
                // The only place a stop is honoured: between photos. Pressing Cancel while the LAST photo is in flight never reaches
                // this line again, so nothing is skipped and the result never says "Stopped: 0".
                if await MainActor.run(body: { self?.isCancelRequested ?? false }) {
                    cancelled = batch.count - index
                    break
                }
                do {
                    if isOriginal {
                        let result = try await PhotoExporter.exportOriginalGuarded(photo, to: destination, settings: settingsSnapshot, sequenceIndex: index)
                        if result.sourceWasTruncated { truncated += 1 }
                        written.append(result.url)
                    } else {
                        // The availability check comes FIRST: the edit file lives beside the original, and reading it on a dead mount
                        // would block here before the time-limited probe could refuse the photo. (`exportReporting` probes again
                        // itself; the second answer is as cheap as a stat.)
                        try await OriginalAvailabilityGuard.require(path: photo.path, probe: FileSystemOriginalAvailabilityProbe())
                        let editState = PhotoExporter.loadEditState(for: photo)
                        let outcome = try await PhotoExporter.exportReporting(
                            photo, editState: editState, to: destination, settings: settingsSnapshot, sequenceIndex: index,
                            keywords: photo.id.flatMap { keywordsByPhotoID[$0] } ?? [],
                            info: photo.id.flatMap { infoByPhotoID[$0] } ?? PhotoInfo()
                        )
                        if outcome.overLimit { overLimit += 1 }
                        written.append(outcome.url)
                    }
                    succeeded += 1
                } catch {
                    failed += 1
                    if firstFailureMessage == nil {
                        firstFailureMessage = error.localizedDescription
                    }
                }
                await MainActor.run {
                    self?.progress = ExportProgress(completed: index + 1, total: batch.count)
                }
            }
            await MainActor.run {
                self?.isExporting = false
                self?.isCancelRequested = false
                self?.progress = nil
                self?.feedback = ExportSummary.feedback(
                    succeeded: succeeded, failed: failed, firstFailureMessage: firstFailureMessage,
                    overLimit: overLimit, original: isOriginal, truncated: truncated, duplicatesSkipped: duplicatesSkipped,
                    cancelled: cancelled, written: written
                )
            }
        }
    }
}

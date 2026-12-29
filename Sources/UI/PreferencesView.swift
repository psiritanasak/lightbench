import AppKit
import SwiftUI

/// The Preferences window's state: each setting reads from and writes straight through to `AppPreferences` (so a change takes effect
/// the next time its feature looks — a culling pass starts, an import finishes, the next launch backup runs).
@MainActor
final class PreferencesModel: ObservableObject {
    private let store: AppPreferences

    @Published var cullAutoAdvance: Bool { didSet { store.cullAutoAdvance = cullAutoAdvance } }
    @Published var cullAdvanceAfterRating: Bool { didSet { store.cullAdvanceAfterRating = cullAdvanceAfterRating } }
    @Published var cullStartUnflaggedOnly: Bool { didSet { store.cullStartUnflaggedOnly = cullStartUnflaggedOnly } }
    @Published var autoReadXMPOnImport: Bool { didSet { store.autoReadXMPOnImport = autoReadXMPOnImport } }
    @Published var quickRawPreviews: Bool { didSet { store.quickRawPreviews = quickRawPreviews } }
    @Published var hdrPreview: Bool { didSet { store.hdrPreview = hdrPreview } }
    @Published var cropShade: CropShade { didSet { store.cropShade = cropShade } }
    @Published var smartPreviewsBuildOnImport: Bool { didSet { store.smartPreviewsBuildOnImport = smartPreviewsBuildOnImport } }
    @Published var smartPreviewLongEdge: Int { didSet { store.smartPreviewLongEdge = smartPreviewLongEdge } }
    @Published var smartPreviewCapMegabytes: Int { didSet { store.smartPreviewCapMegabytes = smartPreviewCapMegabytes } }
    @Published var pauseAutomaticWorkOnPowerPressure: Bool { didSet { store.pauseAutomaticWorkOnPowerPressure = pauseAutomaticWorkOnPowerPressure } }
    @Published var backupsToKeep: Int {
        didSet {
            let clamped = min(max(backupsToKeep, AppPreferences.keepBackupsRange.lowerBound), AppPreferences.keepBackupsRange.upperBound)
            store.backupsToKeep = clamped
            if clamped != backupsToKeep { backupsToKeep = clamped }
        }
    }

    init(store: AppPreferences = .shared) {
        self.store = store
        cullAutoAdvance = store.cullAutoAdvance
        cullAdvanceAfterRating = store.cullAdvanceAfterRating
        cullStartUnflaggedOnly = store.cullStartUnflaggedOnly
        autoReadXMPOnImport = store.autoReadXMPOnImport
        quickRawPreviews = store.quickRawPreviews
        hdrPreview = store.hdrPreview
        cropShade = store.cropShade
        smartPreviewsBuildOnImport = store.smartPreviewsBuildOnImport
        smartPreviewLongEdge = store.smartPreviewLongEdge
        smartPreviewCapMegabytes = store.smartPreviewCapMegabytes
        pauseAutomaticWorkOnPowerPressure = store.pauseAutomaticWorkOnPowerPressure
        backupsToKeep = store.backupsToKeep
    }
}

/// ⌘, — the app's Preferences window.
struct PreferencesView: View {
    @ObservedObject var model: PreferencesModel
    /// Plain values and actions, not the whole `CatalogModel`: observing it would redraw this window on every catalog change.
    /// The Library's "Show Photos in Subfolders" flag lives on `CatalogModel` (it re-reads the grid when it changes and the sidebar's
    /// context menu flips it too), so it is passed as a binding to that one value rather than copied into this model.
    var showPhotosInSubfolders: Binding<Bool>
    var isBackupBusy: Bool
    var backUpNow: () async -> String
    var backupsFolder: () -> URL?
    /// Smart Previews: the size of the preview folder (a directory walk, run off-main by the caller), and Delete All (returns the result text).
    var smartPreviewBytes: () async -> Int64 = { 0 }
    var smartPreviewsBusy = false
    var deleteAllSmartPreviews: () async -> String = { "" }
    /// Applies the cap right now (the same eviction the launch and the end of a build run); returns how many previews were removed.
    var applySmartPreviewCap: () async -> Int = { 0 }
    /// Recomputed when the screens change; the HDR preview switch is disabled while no screen can show more than SDR white.
    @State private var hdrAvailable = HDRPreviewPolicy.isAvailable(potentialEDR: HDRPreviewPolicy.bestPotentialEDR(of: NSScreen.screens))
    @State private var backupStatus: String?
    @State private var smartPreviewUsed: Int64?
    @State private var smartPreviewStatus: String?
    @State private var confirmingDeleteAll = false

    var body: some View {
        Form {
            Section("Culling") {
                Toggle("Move to the next photo after Pick, Reject or Unflag", isOn: $model.cullAutoAdvance)
                Toggle("Also move to the next photo after a star rating (0-5)", isOn: $model.cullAdvanceAfterRating)
                Toggle("Start a pass on unflagged photos only", isOn: $model.cullStartUnflaggedOnly)
                Text("Applies the next time you start a culling pass.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
            }
            Section("Library") {
                Toggle("Show photos from subfolders when a folder is selected", isOn: showPhotosInSubfolders)
                Text("Applies to folders imported as a tree. Also in the folder\u{2019}s right-click menu.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
                Toggle("Show a quick preview while RAW thumbnails render", isOn: $model.quickRawPreviews)
                Text("Uses the camera\u{2019}s own JPEG preview, so a thumbnail may change colour a little when the real render arrives.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
            }
            Section("Editor") {
                Toggle("HDR preview", isOn: $model.hdrPreview)
                    .disabled(!hdrAvailable && !model.hdrPreview)
                Text(hdrAvailable
                     ? "Shows highlights brighter than white on a display that supports it. Off keeps the ordinary view. Exports are set in the Export sheet."
                     : "No connected display reports room for HDR highlights, so the preview stays in the ordinary view.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
            }
            Section("Crop") {
                Picker("Shade outside the crop", selection: $model.cropShade) {
                    ForEach(CropShade.allCases) { Text($0.title).tag($0) }
                }
                Text("How dark the Crop tool paints the part of the photo that will be cut away.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
            }
            Section("Smart Previews") {
                Toggle("Build a Smart Preview for each photo as it is imported", isOn: $model.smartPreviewsBuildOnImport)
                Picker("Preview size (long edge)", selection: $model.smartPreviewLongEdge) {
                    ForEach(SmartPreviewSettings.longEdgeChoices, id: \.self) { Text(SmartPreviewSettings.longEdgeTitle($0)).tag($0) }
                }
                Picker("Keep at most", selection: $model.smartPreviewCapMegabytes) {
                    ForEach(SmartPreviewSettings.capChoicesMB, id: \.self) { Text(SmartPreviewSettings.capTitle(megabytes: $0)).tag($0) }
                }
                HStack {
                    Text(smartPreviewUsed.map { "Disk used: \(SmartPreviewEviction.sizeText(bytes: $0))" } ?? "Disk used: \u{2026}")
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Delete All\u{2026}") { confirmingDeleteAll = true }
                        .disabled(smartPreviewsBusy)
                }
                if let smartPreviewStatus {
                    Text(smartPreviewStatus).font(.footnote).foregroundStyle(Theme.textSecondary)
                }
                Text("A Smart Preview is a small stand-in for an original on a drive that is not connected, so you can keep editing. The size applies to previews built from now on. When the folder grows past the limit the oldest previews are removed first, except those of photos that are offline now. Exports always use the original.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
            }
            Section("Background work") {
                Toggle("Pause automatic background work in Low Power Mode or when the Mac is hot", isOn: $model.pauseAutomaticWorkOnPowerPressure)
                Text("Holds only work the app starts by itself: Smart Previews built after an import and the camera-data scan for search. They continue on their own afterwards. Smart Previews that were held or still waiting when you quit are built after the next launch (only while \u{201C}Build a Smart Preview for each photo as it is imported\u{201D} is on; turning it on does not build previews for photos already in the library, and photos you discarded are not rebuilt). With a size limit set, the launch only builds what fits under 90% of the limit, so a small limit can mean it builds nothing; use Photo \u{25B8} Build Smart Previews for those. Smart Previews, People and Duplicates that you start yourself are never held. \u{201C}Pause all background work\u{201D} (Library \u{25B8} Background Tasks\u{2026}) lasts until you quit the app, and neither a Smart Preview pause nor Stop is remembered after a relaunch: the next launch builds whatever is still waiting.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
            }
            Section("Import") {
                Toggle("Read rating, label and keywords from .xmp files next to imported photos", isOn: $model.autoReadXMPOnImport)
                Text("Never overwrites a value you already set. Photo ▸ Read Metadata from XMP… does it on request.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
            }
            Section("Catalog backups") {
                Stepper(value: $model.backupsToKeep, in: AppPreferences.keepBackupsRange) {
                    Text("Keep the newest \(model.backupsToKeep) backups of each kind")
                }
                HStack {
                    Button("Back Up Now") { startBackUpNow() }
                        .disabled(isBackupBusy)
                    Button("Show Backups in Finder") { revealBackups() }
                    if isBackupBusy { ProgressView().controlSize(.small) }
                }
                if let backupStatus {
                    Text(backupStatus)
                        .font(.footnote)
                        .foregroundStyle(Theme.textSecondary)
                }
                Text("A backup holds your ratings, flags, labels, keywords and collections, not your edits (those are saved next to each photo).")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .task { await refreshSmartPreviewUsed() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            hdrAvailable = HDRPreviewPolicy.isAvailable(potentialEDR: HDRPreviewPolicy.bestPotentialEDR(of: NSScreen.screens))
        }
        .onChange(of: model.smartPreviewCapMegabytes) { _, _ in
            Task {
                _ = await applySmartPreviewCap()
                await refreshSmartPreviewUsed()
            }
        }
        .confirmationDialog("Delete all Smart Previews?", isPresented: $confirmingDeleteAll, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) {
                Task {
                    smartPreviewStatus = await deleteAllSmartPreviews()
                    await refreshSmartPreviewUsed()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Photos whose drive is not connected can no longer be edited until you build their previews again. Originals are not touched.")
        }
    }

    private func refreshSmartPreviewUsed() async { smartPreviewUsed = await smartPreviewBytes() }

    private func startBackUpNow() {
        backupStatus = nil
        Task { backupStatus = await backUpNow() }
    }

    private func revealBackups() {
        guard let folder = backupsFolder() else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}

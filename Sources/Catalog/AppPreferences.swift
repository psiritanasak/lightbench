import Foundation

/// The app's few user-facing preferences (the Preferences window, ⌘,), stored in `UserDefaults`.
///
/// Reads are schema-tolerant like `ExportSettingsStore`: a missing key, a value of the wrong type or an out-of-range number gives the
/// default, never a crash or a surprising state. Every setter clamps. The defaults reproduce the behaviour the app had before the window
/// existed, so a user who never opens it sees no change.
///
/// Under XCTest `shared` is a private throwaway suite, so a test host never reads or writes the developer's real preferences; tests that
/// care inject their own suite and remove it in tearDown.
struct AppPreferences: @unchecked Sendable { // UserDefaults is thread-safe
    static let keepBackupsRange = 1...30
    static let defaultBackupsToKeep = 5

    enum Key {
        static let cullAutoAdvance = "prefs.v1.cullAutoAdvance"
        static let cullAdvanceAfterRating = "prefs.v1.cullAdvanceAfterRating"
        static let cullStartUnflaggedOnly = "prefs.v1.cullStartUnflaggedOnly"
        static let autoReadXMPOnImport = "prefs.v1.autoReadXMPOnImport"
        static let backupsToKeep = "prefs.v1.backupsToKeep"
        static let importCopySubfolders = "prefs.v1.importCopySubfolders"
        static let importCopyTemplate = "prefs.v1.importCopyTemplate"
        static let importCopySkipAlreadyCopied = "prefs.v1.importCopySkipAlreadyCopied"
        static let tetherSource = "prefs.v1.tetherSource"
        static let tetherSubfolders = "prefs.v1.tetherSubfolders"
        static let tetherTemplate = "prefs.v1.tetherTemplate"
        static let tetherNewest = "prefs.v1.tetherNewest"
        static let showPhotosInSubfolders = "prefs.v1.showPhotosInSubfolders"
        static let findSmallFaces = "prefs.v1.findSmallFaces"
        static let quickRawPreviews = "prefs.v1.quickRawPreviews"
        static let libraryInfoPanelVisible = "prefs.v1.libraryInfoPanelVisible"
        static let editPanelOpenSections = "prefs.v1.editPanelOpenSections"
        static let toolPanelOpenSections = "prefs.v1.toolPanelOpenSections"
        static let pasteSyncGroups = "prefs.v1.pasteSyncGroups"
        static let watchedFolderPaths = "prefs.v1.watchedFolderPaths"
        static let smartPreviewWanted = "prefs.v1.smartPreviewWanted"
        static let smartPreviewFailures = "prefs.v1.smartPreviewFailures"
        static let smartPreviewsBuildOnImport = "prefs.v1.smartPreviewsBuildOnImport"
        static let smartPreviewLongEdge = "prefs.v1.smartPreviewLongEdge"
        static let smartPreviewCapMegabytes = "prefs.v1.smartPreviewCapMegabytes"
        static let pauseAutomaticWorkOnPowerPressure = "prefs.v1.pauseAutomaticWorkOnPowerPressure"
        static let hdrPreview = "prefs.v1.hdrPreview"
        static let cropShade = "prefs.v1.cropShade"
        static let lastCatalogHealthCheck = "prefs.v1.lastCatalogHealthCheck"
    }

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static let shared: AppPreferences = {
        guard CatalogDatabase.isRunningUnderXCTest else { return AppPreferences() }
        let name = "PhotoApp-XCTest-AppPreferences"
        let suite = UserDefaults(suiteName: name) ?? .standard
        suite.removePersistentDomain(forName: name)
        return AppPreferences(defaults: suite)
    }()

    private func bool(_ key: String, default value: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? value }

    /// Culling: after a Pick / Reject / Unflag key the pass moves to the next photo.
    var cullAutoAdvance: Bool {
        get { bool(Key.cullAutoAdvance, default: true) }
        nonmutating set { defaults.set(newValue, forKey: Key.cullAutoAdvance) }
    }

    /// Culling: after a rating key (0-5) the pass also moves to the next photo. Off by default (rating never advanced before).
    var cullAdvanceAfterRating: Bool {
        get { bool(Key.cullAdvanceAfterRating, default: false) }
        nonmutating set { defaults.set(newValue, forKey: Key.cullAdvanceAfterRating) }
    }

    /// Culling: a new pass starts on the photos with no flag yet (when there are any).
    var cullStartUnflaggedOnly: Bool {
        get { bool(Key.cullStartUnflaggedOnly, default: true) }
        nonmutating set { defaults.set(newValue, forKey: Key.cullStartUnflaggedOnly) }
    }

    /// Import: read rating / label / keywords from `.xmp` sidecars next to newly imported photos (never overwriting a value already set).
    var autoReadXMPOnImport: Bool {
        get { bool(Key.autoReadXMPOnImport, default: true) }
        nonmutating set { defaults.set(newValue, forKey: Key.autoReadXMPOnImport) }
    }

    /// Library: a selected folder (folder-mirrored collection) also shows the photos of all its subfolders. Off by default: a folder shows only
    /// the photos directly inside it, as before.
    var showPhotosInSubfolders: Bool {
        get { bool(Key.showPhotosInSubfolders, default: false) }
        nonmutating set { defaults.set(newValue, forKey: Key.showPhotosInSubfolders) }
    }

    /// Smart Previews: build one for each photo as it is imported (a drop, a copy, a watched folder too). Off by default: a build reads every
    /// new original in full, which is slow for RAW files and unwanted by most users.
    var smartPreviewsBuildOnImport: Bool {
        get { bool(Key.smartPreviewsBuildOnImport, default: false) }
        nonmutating set { defaults.set(newValue, forKey: Key.smartPreviewsBuildOnImport) }
    }

    /// Smart Previews: the long edge of a NEW preview, in pixels (`SmartPreviewSettings.longEdgeChoices`). Anything else reads as the default.
    var smartPreviewLongEdge: Int {
        get { SmartPreviewSettings.normalizedLongEdge(defaults.object(forKey: Key.smartPreviewLongEdge) as? Int ?? SmartPreviewSettings.defaultLongEdge) }
        nonmutating set { defaults.set(SmartPreviewSettings.normalizedLongEdge(newValue), forKey: Key.smartPreviewLongEdge) }
    }

    /// Smart Previews: the cache size cap in megabytes (`SmartPreviewSettings.capChoicesMB`; 0 = no limit). Anything else reads as the default.
    var smartPreviewCapMegabytes: Int {
        get { SmartPreviewSettings.normalizedCapMB(defaults.object(forKey: Key.smartPreviewCapMegabytes) as? Int ?? SmartPreviewSettings.defaultCapMB) }
        nonmutating set { defaults.set(SmartPreviewSettings.normalizedCapMB(newValue), forKey: Key.smartPreviewCapMegabytes) }
    }

    /// Background Tasks: hold the app's AUTOMATIC background work (Smart Previews built after an import, the camera-data scan) while Low Power Mode
    /// is on or the Mac reports a serious / critical thermal state; it resumes by itself afterwards. Default ON: macOS asks apps to do less in
    /// Low Power Mode and a hot Mac is already throttling, and the switch touches only work the user did not start (a Build Smart Previews
    /// the user chose, and the People / Duplicates scans, are never held), whose progress is cached, so pausing loses nothing.
    var pauseAutomaticWorkOnPowerPressure: Bool {
        get { bool(Key.pauseAutomaticWorkOnPowerPressure, default: true) }
        nonmutating set { defaults.set(newValue, forKey: Key.pauseAutomaticWorkOnPowerPressure) }
    }

    /// Library: folders (by path) marked "Watch for New Photos". Default none; a value of the wrong type reads as none; stored sorted and de-duplicated.
    var watchedFolderPaths: [String] {
        get { WatchedFolderSet.normalized(defaults.stringArray(forKey: Key.watchedFolderPaths) ?? []) }
        nonmutating set { defaults.set(WatchedFolderSet.normalized(newValue), forKey: Key.watchedFolderPaths) }
    }

    /// Smart Previews: the owner ids an automatic build was asked for and has not finished, and the permanent decode failures
    /// (`SmartPreviewWantedSet`). Stored as strings; entries of the wrong shape are ignored, a value of the wrong type reads as empty.
    var smartPreviewWantedSet: SmartPreviewWantedSet {
        get {
            SmartPreviewWantedSet(
                wanted: (defaults.stringArray(forKey: Key.smartPreviewWanted) ?? []).compactMap { Int64($0) },
                failures: defaults.stringArray(forKey: Key.smartPreviewFailures) ?? [])
        }
        nonmutating set {
            defaults.set(newValue.wanted.map(String.init), forKey: Key.smartPreviewWanted)
            defaults.set(newValue.failures, forKey: Key.smartPreviewFailures)
        }
    }

    /// Editor: the names (`AdjustSection` raw values) of the open Edit-tab sections. nil = never stored (the panel then opens Light and Color);
    /// `[]` = all closed. A value of the wrong type reads as nil; setting nil removes the key.
    var editPanelOpenSections: [String]? {
        get { defaults.stringArray(forKey: Key.editPanelOpenSections) }
        nonmutating set { defaults.set(newValue, forKey: Key.editPanelOpenSections) }
    }

    /// The Sync Settings groups last ticked for Paste (`SyncGroup` raw values). nil = never set: the defaults. `[]` = none.
    var pasteSyncGroups: [String]? {
        get { defaults.stringArray(forKey: Key.pasteSyncGroups) }
        nonmutating set { defaults.set(newValue, forKey: Key.pasteSyncGroups) }
    }

    /// Which Masks / Crop groups are open (`ToolSection` raw values). nil = never set: every group open. `[]` = all closed.
    var toolPanelOpenSections: [String]? {
        get { defaults.stringArray(forKey: Key.toolPanelOpenSections) }
        nonmutating set { defaults.set(newValue, forKey: Key.toolPanelOpenSections) }
    }

    /// Whether the Library's right-hand info panel is shown (default OFF: the grid keeps its full width until asked).
    var libraryInfoPanelVisible: Bool {
        get { bool(Key.libraryInfoPanelVisible, default: false) }
        nonmutating set { defaults.set(newValue, forKey: Key.libraryInfoPanelVisible) }
    }

    /// Library: while a RAW photo's real thumbnail is still rendering, show the camera's embedded JPEG preview in its cell (it has the camera's
    /// colours, so the cell changes colour a little when the real render arrives). On by default; off keeps the grid blank until the render.
    var quickRawPreviews: Bool {
        get { bool(Key.quickRawPreviews, default: true) }
        nonmutating set { defaults.set(newValue, forKey: Key.quickRawPreviews) }
    }

    /// How dark the Crop tool paints everything outside the crop. Stored as the case name; an unknown or missing value is `.medium`.
    var cropShade: CropShade {
        get { (defaults.object(forKey: Key.cropShade) as? String).flatMap(CropShade.init(rawValue:)) ?? .medium }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Key.cropShade) }
    }

    /// Editor: show the photo with HDR highlights (extended dynamic range) on a screen that can display them. Off by default; the SDR view is
    /// untouched while it is off. Exports and thumbnails never depend on it.
    var hdrPreview: Bool {
        get { bool(Key.hdrPreview, default: false) }
        nonmutating set { defaults.set(newValue, forKey: Key.hdrPreview) }
    }

    /// People: also search each photo in tiles at higher resolution for small faces (group photos). Slower; off by default. Small faces are
    /// never grouped automatically.
    var findSmallFaces: Bool {
        get { bool(Key.findSmallFaces, default: false) }
        nonmutating set { defaults.set(newValue, forKey: Key.findSmallFaces) }
    }

    /// When the background catalog health check last RAN to a result (seconds since 1970). Missing, not a number or not finite reads as nil
    /// (never checked); a nil write removes the key.
    var lastCatalogHealthCheck: Date? {
        get {
            guard let seconds = defaults.object(forKey: Key.lastCatalogHealthCheck) as? Double, seconds.isFinite else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
        nonmutating set {
            if let newValue { defaults.set(newValue.timeIntervalSince1970, forKey: Key.lastCatalogHealthCheck) }
            else { defaults.removeObject(forKey: Key.lastCatalogHealthCheck) }
        }
    }

    /// How many backups of each kind (daily, manual) are kept in the Backups folder. The safety kinds (before-migration, before-restore, damaged)
    /// keep at least 5 whatever this is, and Back Up Now prunes only the manual pool.
    var backupsToKeep: Int {
        get {
            guard let stored = defaults.object(forKey: Key.backupsToKeep) as? Int, Self.keepBackupsRange.contains(stored) else {
                return Self.defaultBackupsToKeep
            }
            return stored
        }
        nonmutating set {
            defaults.set(min(max(newValue, Self.keepBackupsRange.lowerBound), Self.keepBackupsRange.upperBound), forKey: Key.backupsToKeep)
        }
    }

    /// "Copy Photos into Library…": the last options used (the destination folder is NOT remembered: a saved path carries no sandbox grant).
    /// A stored value that is no longer valid reads back as the default.
    var importCopyOptions: ImportCopyOptions {
        get {
            var options = ImportCopyOptions()
            if let raw = defaults.string(forKey: Key.importCopySubfolders), let stored = ImportCopyOptions.Subfolders(rawValue: raw) {
                options.subfolders = stored
            }
            if let template = defaults.string(forKey: Key.importCopyTemplate), !template.isEmpty { options.renameTemplate = template }
            options.skipAlreadyCopied = bool(Key.importCopySkipAlreadyCopied, default: true)
            return options
        }
        nonmutating set {
            defaults.set(newValue.subfolders.rawValue, forKey: Key.importCopySubfolders)
            defaults.set(newValue.renameTemplate, forKey: Key.importCopyTemplate)
            defaults.set(newValue.skipAlreadyCopied, forKey: Key.importCopySkipAlreadyCopied)
        }
    }

    /// "Tether…": the last options used (neither folder is remembered: a saved path carries no sandbox grant). A stored value that is no
    /// longer valid reads back as the default.
    var tetherOptions: TetherOptions {
        get {
            var options = TetherOptions()
            if let raw = defaults.string(forKey: Key.tetherSource), let stored = TetherOptions.SourceKind(rawValue: raw) { options.source = stored }
            if let raw = defaults.string(forKey: Key.tetherSubfolders), let stored = ImportCopyOptions.Subfolders(rawValue: raw) { options.subfolders = stored }
            if let template = defaults.string(forKey: Key.tetherTemplate), !template.isEmpty { options.renameTemplate = template }
            if let raw = defaults.string(forKey: Key.tetherNewest), let stored = TetherOptions.Newest(rawValue: raw) { options.newest = stored }
            return options
        }
        nonmutating set {
            defaults.set(newValue.source.rawValue, forKey: Key.tetherSource)
            defaults.set(newValue.subfolders.rawValue, forKey: Key.tetherSubfolders)
            defaults.set(newValue.renameTemplate, forKey: Key.tetherTemplate)
            defaults.set(newValue.newest.rawValue, forKey: Key.tetherNewest)
        }
    }
}

/// The darkness of the Crop overlay outside the crop rectangle (Lightroom's crop-mask opacity). `.medium` is the 0.5 the overlay always used.
enum CropShade: String, CaseIterable, Identifiable {
    case light, medium, dark
    var id: String { rawValue }
    /// Black opacity over the cropped-away area.
    var opacity: Double {
        switch self {
        case .light: return 0.3
        case .medium: return 0.5
        case .dark: return 0.75
        }
    }
    var title: String {
        switch self {
        case .light: return "Light"
        case .medium: return "Medium"
        case .dark: return "Dark"
        }
    }
}

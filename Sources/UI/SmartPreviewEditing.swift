import CoreImage
import Foundation

/// Everything `ImageDocumentModel` needs to edit a photo from its Smart Preview while the original is offline. A SEAM: the model
/// has `var smartPreviews: SmartPreviewEnvironment?`, nil by default (then every photo opens exactly as before, from its file).
/// The app wires one in once the catalog is open (`ContentView`), and tests inject their own probe, stores and flusher.
///
/// Batch 5 owns the long-lived pieces (the background build queue, the launch / mount flusher). `flusher` is a plain parameter so
/// the instance that owns the launch pass can be passed in here; `standard(database:flusher:)` builds a private one only when none
/// is given.
struct SmartPreviewEnvironment: Sendable {
    var database: CatalogDatabase
    var store: SmartPreviewStore
    var spool: PendingEditStore
    var flusher: PendingEditFlusher
    var probe: any OriginalAvailabilityProbe
    /// Passed to `OriginalAvailabilityGuard.resolve` (the longer second try after a first timeout).
    var retryTimeout: TimeInterval = OriginalAvailabilityGuard.retryTimeout
    /// How often an open preview asks whether its original is back (by eye).
    var pollInterval: Duration = .seconds(5)
    /// Called after the Editor spooled an edit or resolved one, so the catalog's offline-edit snapshot / badges refresh.
    var didChange: @MainActor @Sendable () -> Void = {}
    /// Asks the catalog for a background offline-edits pass (the Editor closed an original session that still had edits queued while its
    /// drive was away: those rows were off limits to the pass while the session was open).
    var requestFlushPass: @MainActor @Sendable () -> Void = {}
    /// The baselines of the edit files (`SidecarSnapshotStore`): a preview with no spooled edits opens from its snapshot. nil = none
    /// (every preview then opens at default settings with an unknown base, the behaviour before snapshots existed).
    var snapshots: SidecarSnapshotStore?

    /// The app's environment: built from the catalog's ONE spool store and ONE flusher (`CatalogModel.offlineEditsStore()` /
    /// `offlineEditsFlusher()`), which are required here. There is deliberately no fallback that makes a private flusher; tests
    /// build the memberwise initializer with their own doubles.
    static func standard(
        database: CatalogDatabase, store: SmartPreviewStore, spool: PendingEditStore, flusher: PendingEditFlusher,
        probe: any OriginalAvailabilityProbe, snapshots: SidecarSnapshotStore? = nil,
        didChange: @escaping @MainActor @Sendable () -> Void = {},
        requestFlushPass: @escaping @MainActor @Sendable () -> Void = {}
    ) -> SmartPreviewEnvironment {
        SmartPreviewEnvironment(
            database: database, store: store, spool: spool, flusher: flusher, probe: probe, didChange: didChange, requestFlushPass: requestFlushPass, snapshots: snapshots)
    }

    /// Where a photo's pixels come from right now. The availability probe runs first and off the main thread; the catalog and the
    /// store are only consulted when the original is NOT reachable.
    func resolve(photo: Photo) async -> EditorSource {
        let availability = await OriginalAvailabilityGuard.resolve(path: photo.path, probe: probe, retryTimeout: retryTimeout)
        if availability.isReachable { return .original }
        var record: SmartPreviewRecord?
        if let owner = SmartPreviewRecord.ownerID(of: photo) {
            record = (try? await database.smartPreview(forOwnerID: owner)) ?? nil
        }
        let intact = record.map { store.isIntact($0) } ?? false
        return EditorSource.resolve(photo: photo, preview: record, previewFileIntact: intact, availability: availability)
    }

    /// The preview's pixels. A preview built by this app is already upright (`orientationBaked`), so no tag is applied again;
    /// otherwise the file's own orientation is honoured like any other photo.
    func previewImage(for record: SmartPreviewRecord) -> CIImage? {
        guard let url = store.fileURL(forKey: record.cacheKey) else { return nil }
        if record.orientationBaked { return CIImage(contentsOf: url) }
        // Same call the ordinary non-RAW load makes (`CIImage(contentsOf:)` alone does not apply the orientation tag).
        return CIImage(contentsOf: url)?.oriented(RawDecoder.exifOrientation(of: url))
    }
}

/// A conflict the user must decide: the sidecar on disk changed (or could not be read) while the offline edits waited. Carries the
/// photo it was raised for, so an answer is never applied to whatever is open by then.
struct OfflineEditConflict: Identifiable, Equatable {
    var id: String { editKey }
    let editKey: String
    let photo: Photo
    let reasonCase: PendingEditReconcile.ConflictReason
    /// The spooled payload the user was shown: a newer edit makes the answer `.superseded` instead of applying it.
    let payloadFile: String?
    /// True for a conflict raised by an ORIGINAL opened over a waiting row when the user has edited since opening: both answers reload
    /// the photo from its edit file, which drops those edits (the sheet says so).
    var discardsOpenEdits = false

    var photoName: String { photo.filename }
    var reason: String { reasonCase.message }
}

/// The words of the conflict sheet, chosen by what the reconcile rules found. Pure.
enum OfflineConflictText {
    static let backupLocation = "PendingEdits/Conflicts/ (in this app's Application Support folder)"

    static func explanation(for reason: PendingEditReconcile.ConflictReason) -> String {
        switch reason {
        case .baseUnknown:
            return "This photo has saved edits next to the original, but this app had no copy of them from before the drive went offline, so your offline edits started from unedited settings. "
                + "Keep Offline REPLACES those saved edits with the offline ones; Keep Saved discards the offline edits."
        case .diskChanged:
            return "You edited this photo while its drive was disconnected, and the saved edits next to the photo changed in the meantime. Nothing has been changed yet. Choose which version to keep."
        case .diskRemoved:
            return "You edited this photo while its drive was disconnected, and the saved edits next to the photo have since been removed. Keep Offline writes the offline edits back; Keep Saved leaves the photo without saved edits and discards the offline ones."
        case .diskUnreadable:
            return "The saved edits next to this photo cannot be used (damaged or unreadable). Keep Offline replaces that file with the offline edits only if its bytes can be read to back up first; if they cannot, nothing is replaced and the offline edits stay queued. Keep Saved discards the offline edits and leaves the file as it is."
        }
    }

    /// What Keep Offline does to the file it replaces (always the same promise: a backup first).
    static func backupNote(for reason: PendingEditReconcile.ConflictReason) -> String {
        switch reason {
        case .diskRemoved: return "There is no saved file to back up."
        case .diskUnreadable: return "If the file can be read, a copy is kept in \(backupLocation) before it is replaced; if not, it is left untouched."
        case .baseUnknown, .diskChanged: return "Before replacing the saved edits, a copy is kept in \(backupLocation)."
        }
    }
}

extension OfflineConflictText {
    static let discardsOpenEditsNote = "Edits you made since opening this photo are discarded when you apply either choice."
}

/// The two answers to an `OfflineEditConflict`.
enum OfflineConflictChoice: Equatable {
    case keepOffline
    case keepDisk

    var resolution: PendingEditReconcile.Resolution {
        switch self {
        case .keepOffline: return .keepOffline
        case .keepDisk: return .keepDisk
        }
    }
}

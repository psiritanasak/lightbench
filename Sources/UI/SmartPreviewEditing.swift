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

    /// The real stores. `flusher` defaults to a private instance over the same spool (its non-prompting folder access treats a
    /// folder in `isCatalogFolderActive` as granted).
    @MainActor
    static func standard(
        database: CatalogDatabase, flusher: PendingEditFlusher? = nil, isCatalogFolderActive: @escaping (URL) -> Bool = { _ in false }
    ) -> SmartPreviewEnvironment {
        let spool = PendingEditStore(directory: PendingEditStore.defaultDirectory(), database: database)
        let probe = FileSystemOriginalAvailabilityProbe()
        let owned = flusher ?? PendingEditFlusher(
            store: spool, probe: probe, access: SidecarPendingEditAccess(isCatalogFolderActive: isCatalogFolderActive))
        return SmartPreviewEnvironment(database: database, store: .shared, spool: spool, flusher: owned, probe: probe)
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

/// A conflict the user must decide: the sidecar on disk changed (or could not be read) while the offline edits waited.
struct OfflineEditConflict: Identifiable, Equatable {
    var id: String { editKey }
    let editKey: String
    let photoName: String
    /// What the reconcile rules found (`PendingEditReconcile.ConflictReason.message`).
    let reason: String
    /// The spooled payload the user was shown: a newer edit makes the answer `.superseded` instead of applying it.
    let payloadFile: String?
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

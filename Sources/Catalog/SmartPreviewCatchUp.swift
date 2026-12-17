import Foundation

/// Launch catch-up for Smart Previews: which photos an automatic build should still cover after a launch (previews that were held by the
/// Background Tasks policy and lost on quit, never built because the app quit first, or made stale by a changed original).
/// Pure: the model gathers the facts. The build queue stays the last judge (it re-stats the original and skips a current preview).
enum SmartPreviewCatchUp {
    /// Photos handled by one launch's catch-up. A by-eye bound, not measured: the rest is found by the next launch.
    static let maxPhotosPerLaunch = 1000
    /// With a cache cap set, no catch-up once the cache is at or above this fraction of it: the cap's eviction would otherwise throw the
    /// new previews away again and the next launch would rebuild them (a by-eye number).
    static let capHeadroomFraction = 0.9

    /// - Parameters:
    ///   - photos: every catalog row (virtual copies included; they share their master's preview, so one target per owner).
    ///   - offlinePhotoIDs: rows whose original's drive is away (`SmartPreviewSnapshot.offlinePhotoIDs`): never enqueued.
    ///   - validPreviewOwnerIDs: owners with a current-format preview whose file is intact (`SmartPreviewSnapshot.previewOwnerIDs`).
    ///   - records: the preview rows, to notice an original whose catalog size no longer matches the one a preview was built from.
    ///     (A changed modification time alone is not visible without a stat; the queue's own check then skips or rebuilds it.)
    ///   - capBytes: the cache cap, 0 = no limit. `bytesUsed`: the current size of the preview files.
    static func photosToBuild(
        photos: [Photo], offlinePhotoIDs: Set<Int64>, validPreviewOwnerIDs: Set<Int64>, records: [SmartPreviewRecord],
        buildOnImportPreference: Bool, capBytes: Int64 = 0, bytesUsed: Int64 = 0, limit: Int = maxPhotosPerLaunch
    ) -> [Photo] {
        guard buildOnImportPreference, limit > 0 else { return [] }
        if capBytes > 0, Double(bytesUsed) >= Double(capBytes) * capHeadroomFraction { return [] }
        let recordByOwner = Dictionary(records.map { ($0.photoId, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<Int64>()
        var result: [Photo] = []
        for photo in photos {
            guard let id = photo.id, let owner = SmartPreviewRecord.ownerID(of: photo), !offlinePhotoIDs.contains(id) else { continue }
            // A virtual copy whose master's drive is away is as unreachable as the master (same file).
            if let masterId = photo.masterId, offlinePhotoIDs.contains(masterId) { continue }
            if validPreviewOwnerIDs.contains(owner) {
                let sizeChanged = photo.fileSize.flatMap { size in recordByOwner[owner].map { $0.fileSize != size } } ?? false
                if !sizeChanged { continue }
            }
            guard seen.insert(owner).inserted else { continue }
            result.append(photo)
            if result.count >= limit { break }
        }
        return result
    }
}

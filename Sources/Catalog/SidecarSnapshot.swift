import Foundation
import GRDB

/// The baseline of one edit set for offline Smart Preview editing (`Migration022PreviewSidecarSnapshot`): the exact bytes of its edit
/// file the last time the original was reachable, or the explicit fact that there was none.
struct SidecarSnapshot: Codable, Equatable, Sendable {
    /// `Photo.editKey`.
    var editKey: String
    var photoId: Int64?
    /// The photo that owns the Smart Preview (`SmartPreviewRecord.ownerID(of:)`).
    var ownerId: Int64
    /// The copy of the bytes in the snapshot folder (`SidecarSnapshotStore`); nil = no edit file existed.
    var fileName: String?
    /// `PendingEditFingerprint.of(bytes)`, or `PendingEditFingerprint.none` for an absent baseline.
    var fingerprint: String
    var capturedAt: Date

    var isAbsentBaseline: Bool { fileName == nil && fingerprint == PendingEditFingerprint.none }
}

extension SidecarSnapshot: FetchableRecord, PersistableRecord, TableRecord {
    static let databaseTableName = "preview_sidecar_snapshot"
}

/// What reading the edit file beside a reachable original found, and what the snapshot should therefore do. Pure.
enum SidecarSnapshotDecision: Equatable, Sendable {
    /// Store these bytes as the baseline.
    case store(fingerprint: String)
    /// Record "no edit file existed".
    case recordAbsent
    /// The baseline already says exactly this: nothing to write.
    case unchanged
    /// The file exists but is not a readable edit file: no baseline can be trusted, so any old one is removed (the Editor then opens
    /// at defaults with an unknown base, as before this feature).
    case remove

    /// `disk` is what was read; `existing` the row already stored (nil = none).
    static func decide(disk: PendingEditFingerprint.Disk, existing: SidecarSnapshot?) -> SidecarSnapshotDecision {
        switch disk {
        case .missing:
            return existing?.isAbsentBaseline == true ? .unchanged : .recordAbsent
        case .present(let fingerprint):
            return existing?.fingerprint == fingerprint && existing?.fileName != nil ? .unchanged : .store(fingerprint: fingerprint)
        case .undecodable:
            return .remove
        }
    }
}

/// The rows of `preview_sidecar_snapshot`. Plain row access; `SidecarSnapshotStore` keeps the files in step.
extension CatalogDatabase {
    func sidecarSnapshot(forKey editKey: String) async throws -> SidecarSnapshot? {
        try await dbQueue.read { db in try SidecarSnapshot.fetchOne(db, key: editKey) }
    }

    func allSidecarSnapshots() async throws -> [SidecarSnapshot] {
        try await dbQueue.read { db in try SidecarSnapshot.order(Column("editKey")).fetchAll(db) }
    }

    func saveSidecarSnapshot(_ snapshot: SidecarSnapshot) async throws {
        try await dbQueue.write { db in try snapshot.save(db) }
    }

    @discardableResult
    func deleteSidecarSnapshot(forKey editKey: String) async throws -> Bool {
        try await dbQueue.write { db in try SidecarSnapshot.deleteOne(db, key: editKey) }
    }

    /// Every snapshot file name a row still refers to (what the snapshot folder's cleanup must keep).
    func referencedSidecarSnapshotFiles() async throws -> Set<String> {
        try await dbQueue.read { db in
            Set(try String.fetchAll(db, sql: "SELECT fileName FROM preview_sidecar_snapshot WHERE fileName IS NOT NULL"))
        }
    }

    /// The master and the virtual copies of `ownerID` (what a capture for one preview needs, without reading the whole catalog).
    func photos(ownerID: Int64) async throws -> [Photo] {
        try await dbQueue.read { db in try Photo.fetchAll(db, sql: "SELECT * FROM photo WHERE id = ? OR masterId = ?", arguments: [ownerID, ownerID]) }
    }

    /// Removes the rows nothing needs: the owner has no Smart Preview, or the photo the row belongs to is gone or has moved to another
    /// path, AND no offline edit is waiting for that key. A snapshot a
    /// `pending_edit` row depends on is never removed here, whatever happened to the preview. Returns the number removed.
    @discardableResult
    func pruneSidecarSnapshots() async throws -> Int {
        try await dbQueue.write { db in
            try db.execute(sql: """
                DELETE FROM preview_sidecar_snapshot
                WHERE editKey NOT IN (SELECT editKey FROM pending_edit)
                  AND (
                    ownerId NOT IN (SELECT photoId FROM smart_preview)
                    -- the row's photo is gone, or now lives at another path (a rename): the key no longer names it
                    OR (photoId IS NOT NULL AND NOT EXISTS (
                        SELECT 1 FROM photo p WHERE p.id = photoId
                          AND editKey = CASE WHEN p.versionKey IS NULL THEN p.path ELSE p.path || char(31) || p.versionKey END))
                  )
                """)
            return db.changesCount
        }
    }
}

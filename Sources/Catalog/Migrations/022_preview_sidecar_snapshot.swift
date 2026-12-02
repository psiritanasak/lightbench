import GRDB

/// Migrations are append-only. Adds `preview_sidecar_snapshot`: the baseline an offline Smart Preview edit session starts from.
///
/// One row per EDIT SET (`Photo.editKey`: a master, and each virtual copy of it, because each version has its own edit file). The row
/// says what the edit file beside the original looked like when the original was last reachable: `fileName` names a copy of its exact
/// bytes in the snapshot folder (Application Support, never beside an original), `fingerprint` is `PendingEditFingerprint.of(bytes)`,
/// and `fileName` NULL with `fingerprint` = `PendingEditFingerprint.none` records "there was no edit file" explicitly (an absent
/// baseline is not the same as an unknown one).
///
/// `photoId` and `ownerId` (the photo that owns the Smart Preview: the master) have NO foreign key on purpose, like `pending_edit`:
/// removing a photo from the catalog must not silently delete a baseline a waiting offline edit still depends on. A row is pruned only
/// when its owner has no Smart Preview AND no `pending_edit` row exists for its key (`CatalogDatabase.pruneSidecarSnapshots`).
enum Migration022PreviewSidecarSnapshot {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("022_preview_sidecar_snapshot") { db in
            try db.create(table: "preview_sidecar_snapshot") { table in
                table.column("editKey", .text).notNull().primaryKey()
                table.column("photoId", .integer)
                table.column("ownerId", .integer).notNull()
                table.column("fileName", .text)
                table.column("fingerprint", .text).notNull()
                table.column("capturedAt", .datetime).notNull()
            }
            try db.create(index: "preview_sidecar_snapshot_owner", on: "preview_sidecar_snapshot", columns: ["ownerId"])
        }
    }
}

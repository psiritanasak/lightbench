import GRDB

/// Migrations are append-only. Adds the two tables behind Smart Previews (offline editing); purely additive.
///
/// `smart_preview`: one row per PHOTOGRAPH (the master row: a virtual copy shares its master's file, hence its preview;
/// `SmartPreviewRecord.ownerID`) describing the cached preview file under Application Support. The file's identity is
/// `cacheKey` (SHA-256 of path | size | mtime | format version | decoder version, never of the file's bytes); `fileSize` and
/// `mtime` are the ORIGINAL's, as seen when the preview was built. Cascades with the photo like `photo_fingerprint`.
///
/// `pending_edit`: the spool of edits made while the original was offline, one row per EDIT SET (`Photo.editKey`: the path, or
/// path + version key for a virtual copy). The edit JSON itself is a file in the spool folder (`payloadFile`), because it may
/// carry the whole `_history` archive. `baseSidecarFingerprint` is the fingerprint of the on-disk sidecar the edits were
/// started from (`PendingEditFingerprint`; NULL = never known). `photoId` has NO foreign key on purpose: removing a photo from the
/// catalog must not silently delete edits the user made offline.
enum Migration021SmartPreviews {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("021_smart_previews") { db in
            try db.create(table: "smart_preview") { table in
                table.column("photoId", .integer).notNull().primaryKey()
                    .references("photo", onDelete: .cascade)
                table.column("cacheKey", .text).notNull()
                table.column("fileSize", .integer).notNull()
                table.column("mtime", .double).notNull()
                table.column("pixelWidth", .integer).notNull()
                table.column("pixelHeight", .integer).notNull()
                table.column("longEdge", .integer).notNull()
                table.column("formatVersion", .integer).notNull()
                table.column("decoderVersion", .text).notNull()
                table.column("colorSpace", .text).notNull()
                table.column("bytes", .integer).notNull()
                table.column("orientationBaked", .boolean).notNull().defaults(to: true)
                table.column("builtAt", .datetime).notNull()
            }
            try db.create(table: "pending_edit") { table in
                table.column("editKey", .text).notNull().primaryKey()
                table.column("photoId", .integer)
                table.column("payloadFile", .text).notNull()
                table.column("baseSidecarFingerprint", .text)
                table.column("updatedAt", .datetime).notNull()
                table.column("status", .text).notNull().defaults(to: "queued")
                table.column("statusDetail", .text)
            }
        }
    }
}

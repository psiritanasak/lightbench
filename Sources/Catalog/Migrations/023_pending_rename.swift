import GRDB

/// Migrations are append-only. Adds `pending_rename`, the write-ahead journal of a batch rename (IMPROVEMENTS.md D40).
///
/// `RenameApplier` writes one row per FILE the batch will move (the photo, its edit file, its darktable-style xmp, its copies' edit
/// files, an owned shared `<base>.xmp`) in its own committed transaction BEFORE the first file moves. The same transaction that points
/// the catalog rows at the new names deletes the batch's rows, so the table only ever holds a batch whose files may be in an
/// in-between state (a crash or force-quit). `PendingRenameReconciler` inspects the real files at the next launch and rolls them back
/// or forward; it never deletes or overwrites anything.
///
/// `photoId` has NO foreign key on purpose (like `rename_entry`): a row must survive whatever happened to the photo so the reconciler
/// can still report. `direction` is `apply` or `undo`; for `undo`, `undoOfBatchId` is the `rename_batch` the undo reverts.
/// `fileId` (the INODE only, nullable: the device number is not stable across a replug or reboot) says WHICH file is meant when two names could be it: in a swap one file's old name is another's final name. `destShared` (the photo row only) is the engine's `destinationShared`: an `.xmp` at the new name legitimately belongs to a sibling. `deferrals` counts the launches that could not read the folder.
/// A file's moves are `oldPath` → `tempPath` (phase 1) → `finalPath` (phase 2); all three are full paths in ONE folder.
enum Migration023PendingRename {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("023_pending_rename") { db in
            try db.create(table: "pending_rename") { table in
                table.autoIncrementedPrimaryKey("id")
                table.column("token", .text).notNull()
                table.column("direction", .text).notNull()
                table.column("undoOfBatchId", .integer)
                table.column("createdAt", .datetime).notNull()
                table.column("moveIndex", .integer).notNull()
                table.column("photoId", .integer).notNull()
                table.column("role", .text).notNull()
                table.column("oldPath", .text).notNull()
                table.column("tempPath", .text).notNull()
                table.column("finalPath", .text).notNull()
                table.column("fileId", .text)
                table.column("deferrals", .integer).notNull().defaults(to: 0)
                table.column("destShared", .boolean).notNull().defaults(to: false)
            }
            try db.create(index: "pending_rename_token", on: "pending_rename", columns: ["token"])
        }
    }
}

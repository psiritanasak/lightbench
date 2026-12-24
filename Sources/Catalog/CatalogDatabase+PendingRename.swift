import Foundation
import GRDB

/// One row of the write-ahead journal of a batch rename (`Migrations/023_pending_rename.swift`): one FILE the batch moves.
struct PendingRenameRow: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    static let databaseTableName = "pending_rename"
    var id: Int64?
    var token: String
    /// `"apply"` or `"undo"`.
    var direction: String
    var undoOfBatchId: Int64?
    var createdAt: Date
    var moveIndex: Int
    var photoId: Int64
    var role: String
    var oldPath: String
    var tempPath: String
    var finalPath: String
    var fileId: String?
    var deferrals: Int = 0
    var destShared: Bool = false

    mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

enum PendingRenameDirection: String, Sendable {
    case apply
    case undo
    /// The in-session rollback of a failed batch (`RenameApplier`): a crash during it must be COMPLETED (files to their `final` names),
    /// where an apply or undo batch cut short in phase 1 is abandoned (files back to `old`).
    case rollback
}

extension CatalogDatabase {
    /// Records the whole batch BEFORE any file moves, in its own committed transaction. Throws (and writes nothing) on failure, in which
    /// case the caller must not move anything.
    func beginPendingRename(
        token: String, direction: PendingRenameDirection, undoOfBatchID: Int64? = nil,
        moves: [RenameMove], files: [RenameEngine.PlannedFile], replacingToken: String? = nil
    ) async throws {
        let now = Date()
        try await dbQueue.write { db in
            // The in-session rollback's journal replaces the batch it undoes, atomically (two overlapping journals would confuse the reconciler).
            if let replacingToken { try Self.deletePendingRename(token: replacingToken, in: db) }
            for file in files {
                guard moves.indices.contains(file.moveIndex) else { continue }
                var row = PendingRenameRow(
                    id: nil, token: token, direction: direction.rawValue, undoOfBatchId: undoOfBatchID, createdAt: now,
                    moveIndex: file.moveIndex, photoId: moves[file.moveIndex].photoID, role: file.role,
                    oldPath: file.old, tempPath: file.temp, finalPath: file.final, fileId: file.fileID, deferrals: 0, destShared: file.destinationShared
                )
                try row.insert(db)
            }
        }
    }

    /// Forgets a batch whose files are known to be back in their original place (or that the reconciler has dealt with).
    func discardPendingRename(token: String) async throws {
        try await dbQueue.write { db in try Self.deletePendingRename(token: token, in: db) }
    }

    /// Counts one more launch that could not read this batch's folder; returns the new count.
    func notePendingRenameDeferred(token: String) async throws -> Int {
        try await dbQueue.write { db in
            try db.execute(sql: "UPDATE pending_rename SET deferrals = deferrals + 1 WHERE token = ?", arguments: [token])
            return try Int.fetchOne(db, sql: "SELECT MAX(deferrals) FROM pending_rename WHERE token = ?", arguments: [token]) ?? 0
        }
    }

    /// Relocate Folder: points every journalled path at or under `oldRoot` at the same place under `newRoot` (same leading-prefix rule as
    /// the other re-keyed paths), in the caller's transaction, so the next launch reconciles at the folder's real location.
    /// Returns how many rows changed.
    ///
    /// LIMIT: a photo that was parked under its hidden name when Relocate ran fails the plan's same-size "found" check, so its catalog
    /// row keeps the OLD root while its pending row moves to the new root. The reconciler then puts the file back under the new root, but
    /// the catalog still lists the old root, so that photo stays missing and is reported. Nothing is lost.
    @discardableResult
    static func rekeyPendingRenames(from oldRoot: String, to newRoot: String, in db: Database) throws -> Int {
        let prefix = oldRoot + "/"
        func moved(_ path: String) -> String {
            if path == oldRoot { return newRoot }
            return path.hasPrefix(prefix) ? newRoot + "/" + path.dropFirst(prefix.count) : path
        }
        var changed = 0
        for row in try PendingRenameRow.fetchAll(db) {
            let (old, temp, final) = (moved(row.oldPath), moved(row.tempPath), moved(row.finalPath))
            guard (old, temp, final) != (row.oldPath, row.tempPath, row.finalPath), let id = row.id else { continue }
            try db.execute(sql: "UPDATE pending_rename SET oldPath = ?, tempPath = ?, finalPath = ? WHERE id = ?", arguments: [old, temp, final, id])
            changed += 1
        }
        return changed
    }

    /// Every journalled file, oldest batch first, in move order.
    func pendingRenameRows() async throws -> [PendingRenameRow] {
        try await dbQueue.read { db in
            try PendingRenameRow.order(Column("id")).fetchAll(db)
        }
    }

    static func deletePendingRename(token: String, in db: Database) throws {
        _ = try PendingRenameRow.filter(Column("token") == token).deleteAll(db)
    }
}

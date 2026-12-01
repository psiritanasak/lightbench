import Foundation
import GRDB

/// The offline-edit spool's rows (`pending_edit`). Plain row access; the store (`PendingEditStore`) keeps the payload files
/// and these rows in step.
extension CatalogDatabase {
    func pendingEdit(forKey editKey: String) async throws -> PendingEdit? {
        try await dbQueue.read { db in try PendingEdit.fetchOne(db, key: editKey) }
    }

    func allPendingEdits() async throws -> [PendingEdit] {
        try await dbQueue.read { db in try PendingEdit.order(Column("editKey")).fetchAll(db) }
    }

    func savePendingEdit(_ edit: PendingEdit) async throws {
        try await dbQueue.write { db in try edit.save(db) }
    }

    /// Sets status and detail of one row (a no-op for an unknown key).
    func setPendingEditStatus(_ status: PendingEditStatus, detail: String?, forKey editKey: String) async throws {
        try await dbQueue.write { db in
            try db.execute(sql: "UPDATE pending_edit SET status = ?, statusDetail = ? WHERE editKey = ?", arguments: [status, detail, editKey])
        }
    }

    @discardableResult
    func deletePendingEdit(forKey editKey: String) async throws -> Bool {
        try await dbQueue.write { db in try PendingEdit.deleteOne(db, key: editKey) }
    }
}

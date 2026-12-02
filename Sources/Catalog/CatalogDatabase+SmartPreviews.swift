import Foundation
import GRDB

/// Smart Preview rows (`Migration021SmartPreviews`). A virtual copy resolves to its master's row: copies share one preview.
extension CatalogDatabase {
    func smartPreview(forOwnerID ownerID: Int64) async throws -> SmartPreviewRecord? {
        try await dbQueue.read { db in try SmartPreviewRecord.fetchOne(db, key: ownerID) }
    }

    func allSmartPreviews() async throws -> [SmartPreviewRecord] {
        try await dbQueue.read { db in try SmartPreviewRecord.fetchAll(db) }
    }

    /// Inserts or replaces the row of `record.photoId`.
    func saveSmartPreview(_ record: SmartPreviewRecord) async throws {
        try await dbQueue.write { db in try record.save(db) }
    }

    /// Removes the rows of these photographs; returns how many existed.
    @discardableResult
    func deleteSmartPreviews(forOwnerIDs ids: [Int64]) async throws -> Int {
        try await dbQueue.write { db in
            var removed = 0
            for id in ids { removed += try SmartPreviewRecord.deleteOne(db, key: id) ? 1 : 0 }
            return removed
        }
    }

    /// Removes exactly these rows: a row is deleted only while it still has the given cache key, so a preview rebuilt since the caller
    /// read it (new key, same owner) is never removed. Returns how many existed.
    @discardableResult
    func deleteSmartPreviews(matching pairs: [(ownerID: Int64, cacheKey: String)]) async throws -> Int {
        try await dbQueue.write { db in
            var removed = 0
            for pair in pairs {
                try db.execute(sql: "DELETE FROM smart_preview WHERE photoId = ? AND cacheKey = ?", arguments: [pair.ownerID, pair.cacheKey])
                removed += db.changesCount
            }
            return removed
        }
    }

    func deleteAllSmartPreviews() async throws {
        try await dbQueue.write { db in _ = try SmartPreviewRecord.deleteAll(db) }
    }

    /// Every cache key a row still refers to (what the store's garbage collection must keep).
    func referencedSmartPreviewKeys() async throws -> Set<String> {
        try await dbQueue.read { db in Set(try String.fetchAll(db, sql: "SELECT cacheKey FROM smart_preview")) }
    }
}

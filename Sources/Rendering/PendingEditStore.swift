import Foundation

/// The spool of edits made while a photo's original was offline: payload files (the exact JSON `SidecarStore` would have
/// written, `_history` included) under `<directory>/<sha256(editKey)>.json`, plus their `pending_edit` rows. Keyed by
/// `Photo.editKey`, so a master and each virtual copy spool separately.
///
/// This type never touches a photo's real sidecar; `PendingEditFlusher` does that, under the reconcile rules. The folder is in
/// Application Support, never beside an original.
struct PendingEditStore: Sendable {
    let directory: URL
    let database: CatalogDatabase

    init(directory: URL, database: CatalogDatabase) {
        self.directory = directory
        self.database = database
    }

    /// The real folder; a throwaway temp folder under XCTest.
    static func defaultDirectory(isRunningUnderXCTest: Bool = CatalogDatabase.isRunningUnderXCTest) -> URL {
        if isRunningUnderXCTest {
            return FileManager.default.temporaryDirectory.appendingPathComponent(
                "PhotoApp-XCTest-pendingedits-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PhotoApp", isDirectory: true).appendingPathComponent("PendingEdits", isDirectory: true)
    }

    /// Hashed so an edit key (a path, possibly with a unit separator) never becomes a path component.
    static func payloadFileName(forEditKey editKey: String) -> String {
        PendingEditFingerprint.of(Data(editKey.utf8)) + ".json"
    }

    var conflictsDirectory: URL { directory.appendingPathComponent("Conflicts", isDirectory: true) }

    func payloadURL(forEditKey editKey: String) -> URL {
        directory.appendingPathComponent(Self.payloadFileName(forEditKey: editKey))
    }

    /// The bytes a normal save would write for `state` + `historyObject` (see `SidecarStore.encodedData`).
    static func payload(state: EditState, historyObject: [String: Any]?) throws -> Data {
        try SidecarStore.encodedData(state, historyObject: historyObject)
    }

    /// Spools `payload` for `editKey`. The FIRST enqueue records `baseSidecarFingerprint` (what the sidecar on disk was when the
    /// offline editing began; `nil` = unknown); a later enqueue replaces the payload and keeps the original base and status, so
    /// continued editing never re-bases onto a sidecar it did not load. The payload file is written (atomically) before the row.
    @discardableResult
    func enqueue(
        editKey: String, photoId: Int64?, payload: Data, baseSidecarFingerprint: String?, now: Date = Date()
    ) async throws -> PendingEdit {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileName = Self.payloadFileName(forEditKey: editKey)
        try payload.write(to: directory.appendingPathComponent(fileName), options: .atomic)
        var row = PendingEdit(
            editKey: editKey, photoId: photoId, payloadFile: fileName, baseSidecarFingerprint: baseSidecarFingerprint, updatedAt: now)
        if let existing = try await database.pendingEdit(forKey: editKey) {
            row.baseSidecarFingerprint = existing.baseSidecarFingerprint
            row.status = existing.status
            row.statusDetail = existing.statusDetail
            row.photoId = photoId ?? existing.photoId
        }
        try await database.savePendingEdit(row)
        return row
    }

    func payloadData(forEditKey editKey: String) -> Data? {
        try? Data(contentsOf: payloadURL(forEditKey: editKey))
    }

    func pendingEdit(forEditKey editKey: String) async throws -> PendingEdit? {
        try await database.pendingEdit(forKey: editKey)
    }

    func allPendingEdits() async throws -> [PendingEdit] {
        try await database.allPendingEdits()
    }

    /// Removes the row and its payload file.
    func remove(editKey: String) async throws {
        _ = try await database.deletePendingEdit(forKey: editKey)
        try? FileManager.default.removeItem(at: payloadURL(forEditKey: editKey))
    }
}

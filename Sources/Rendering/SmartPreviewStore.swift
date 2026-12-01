import Foundation

/// The folder of cached Smart Preview files: `<directory>/<aa>/<cacheKey>.heic` (`aa` = the key's first two characters).
/// Lives under Application Support, never beside an original. The store knows nothing about the catalog: callers pass the
/// set of keys that are still referenced when they ask for garbage collection. A key is a 64-character lowercase hex string
/// (`SmartPreviewRecord.cacheKey`) and is validated before it becomes a path component.
struct SmartPreviewStore: Sendable {
    static let fileExtension = "heic"

    /// Where a build writes before the finished file is stored; garbage collection never treats it as a shard.
    static let temporaryFolderName = "tmp"
    /// A by-eye age after which a leftover temp file is considered dead.
    static let staleTemporaryAge: TimeInterval = 3600

    let directory: URL
    var temporaryDirectory: URL { directory.appendingPathComponent(Self.temporaryFolderName, isDirectory: true) }

    init(directory: URL) { self.directory = directory }

    /// The real folder. Under XCTest it is a throwaway temp folder so tests never touch Application Support.
    static func defaultDirectory(isRunningUnderXCTest: Bool = CatalogDatabase.isRunningUnderXCTest) -> URL {
        if isRunningUnderXCTest {
            return FileManager.default.temporaryDirectory.appendingPathComponent(
                "PhotoApp-XCTest-smartpreviews-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PhotoApp", isDirectory: true).appendingPathComponent("SmartPreviews", isDirectory: true)
    }

    static let shared = SmartPreviewStore(directory: defaultDirectory())

    static func isValidKey(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    /// The file for `key`, or nil for a malformed key.
    func fileURL(forKey key: String) -> URL? {
        guard Self.isValidKey(key) else { return nil }
        return directory.appendingPathComponent(String(key.prefix(2)), isDirectory: true)
            .appendingPathComponent(key).appendingPathExtension(Self.fileExtension)
    }

    /// Writes `data` as the file of `key` atomically (a crash never leaves a half file under the final name).
    @discardableResult
    func write(_ data: Data, forKey key: String) throws -> URL {
        guard let url = fileURL(forKey: key) else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    /// True when the file exists and has exactly the size the record claims (a cheap truncation check; no hashing).
    func isIntact(_ record: SmartPreviewRecord) -> Bool {
        guard let url = fileURL(forKey: record.cacheKey),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value
        else { return false }
        return size == record.bytes && size > 0
    }

    func remove(key: String) {
        guard let url = fileURL(forKey: key) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Every `.heic` file in the store with a well-formed name: (key, size).
    func storedFiles() -> [(key: String, bytes: Int64)] {
        let fm = FileManager.default
        guard let shards = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        var result: [(String, Int64)] = []
        for shard in shards where shard.lastPathComponent != Self.temporaryFolderName {
            let files = (try? fm.contentsOfDirectory(at: shard, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            for file in files where file.pathExtension == Self.fileExtension {
                let key = file.deletingPathExtension().lastPathComponent
                guard Self.isValidKey(key), key.hasPrefix(shard.lastPathComponent) else { continue }
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
                result.append((key, Int64(size)))
            }
        }
        return result
    }

    /// Total size of the stored preview files.
    func bytesUsed() -> Int64 { storedFiles().reduce(0) { $0 + $1.bytes } }

    /// Removes every stored file whose key is not in `referencedKeys`, plus stray files (leftover temp files, foreign names)
    /// inside the store's shard folders; returns the number of preview files removed. Never touches anything outside `directory`.
    @discardableResult
    func garbageCollect(referencedKeys: Set<String>) -> Int {
        let fm = FileManager.default
        var removed = 0
        for entry in storedFiles() where !referencedKeys.contains(entry.key) {
            remove(key: entry.key)
            removed += 1
        }
        // Temp files of builds in progress live in `tmp/`, which is never treated as a shard: only ones older than an hour
        // (a build that died) are removed.
        let stale = Date(timeIntervalSinceNow: -Self.staleTemporaryAge)
        for file in (try? fm.contentsOfDirectory(at: temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? nil
            if let modified, modified < stale { try? fm.removeItem(at: file) }
        }
        if let shards = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for shard in shards where shard.lastPathComponent != Self.temporaryFolderName {
                let files = (try? fm.contentsOfDirectory(at: shard, includingPropertiesForKeys: nil)) ?? []
                for file in files {
                    let key = file.deletingPathExtension().lastPathComponent
                    let isPreview = file.pathExtension == Self.fileExtension && Self.isValidKey(key)
                    if !isPreview { try? fm.removeItem(at: file) }
                }
                if ((try? fm.contentsOfDirectory(atPath: shard.path)) ?? []).isEmpty { try? fm.removeItem(at: shard) }
            }
        }
        return removed
    }

    /// Deletes the whole store folder.
    func deleteAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

import Foundation

/// Why a folder relocation was refused before anything was planned.
enum FolderRelocationRefusal: Error, Equatable, Sendable {
    /// The old root is empty or not an absolute path (a stored `folderPath` that cannot be a prefix of photo paths).
    case invalidOldRoot
    /// The new root is empty, relative, or `/`.
    case invalidNewRoot
    /// The new root is the old root.
    case sameFolder
    /// The new root lies inside the old root.
    case newInsideOld
    /// The old root lies inside the new root.
    case oldInsideNew
}

/// What `CatalogDatabase.relocateFolder(plan:)` changed.
struct FolderRelocationResult: Equatable, Sendable {
    var movedMasters = 0
    var copiesFollowed = 0
    var collectionsRewritten = 0
    var pendingEditsRekeyed = 0
    var snapshotsRekeyed = 0
}

/// Why applying a plan was refused inside the transaction (the catalog changed since the plan was made, or the plan cannot be
/// applied). Nothing was written.
enum FolderRelocationWriteError: Error, Equatable, Sendable {
    /// The plan has nothing to apply (`canApply` is false: no photo moves, or a collection collision blocks it).
    case nothingToApply
    /// The photo row is gone, is a copy, no longer holds the planned old path, or no longer has the planned catalogued size.
    case photoChanged(Int64)
    /// Another master already owns this destination path (ASCII-case-insensitively, like a rename).
    case destinationTaken(String)
    /// The folder collection is gone or no longer holds the planned old path.
    case collectionChanged(Int64)
    /// Another collection already holds this folder path (trailing slashes ignored).
    case collectionPathTaken(String)
    /// A folder collection at or under the old root was created after the plan was made.
    case unplannedFolderCollection(Int64)
    /// A `pending_edit` row (a leftover of a removed photo: the table has no foreign key) already holds this new edit key.
    case pendingEditKeyTaken(String)
    /// A `preview_sidecar_snapshot` row already holds this new edit key.
    case snapshotKeyTaken(String)
}

/// The pure half of "relocate a whole missing folder": maps every catalogued photo under an old root to the same relative
/// place under a new root and classifies it, with no disk, UI or database access (`exists` / `size` / the path-owner probe are
/// injected). `CatalogDatabase.relocateFolder(plan:)` applies it. Files are never touched.
///
/// Paths are compared as STORED apart from two Swift `String` facts: only the FIRST occurrence (the leading prefix
/// `oldRoot + "/"`) is replaced, and `hasPrefix` uses canonical equivalence, so an NFD-spelled stored path under an NFC-spelled
/// root IS mapped (the suffix after the prefix is kept byte for byte, so the re-keyed edit keys stay right). A combining mark
/// directly after the `/` forms one character with it, so such a path does NOT match and is counted in `ignoredOutsideRoot`.
/// Only trailing slashes are dropped from the two roots; there is no case folding of stored paths and no symlink resolution
/// (`/private/tmp` and `/tmp` are different spellings).
///
/// Identity is deliberately weak: a master is "found" when a regular file exists at the new path and its size equals the
/// catalogued `fileSize`. A different file of the same size is accepted. A row whose catalogued `fileSize` is nil can never be
/// found (there is nothing to compare), so it always lands in `stillMissing`; a sheet should word that reason as "no
/// recorded size" or similar, not "file absent".
///
/// Destination ownership rule (shared by the plan and the transaction): another MASTER row owning the new path blocks it,
/// compared ASCII-case-insensitively (SQLite NOCASE), like a rename, because APFS is usually case-insensitive and `/N/a.jpg`
/// and `/n/a.jpg` can be one file. Virtual copies never count (they share their master's path). The `isOwnedByOtherMaster`
/// closure that batch 2 passes MUST apply the same rule (`RelocateFolderRules.ownerCheck`). `collides` collisions are therefore
/// ASCII-case-folded, while the COLLECTION collision check (`collectionCollisions`) is exact-case apart from trailing slashes.
struct FolderRelocationPlan: Equatable, Sendable {
    /// One catalogued photo row under the old root (masters and virtual copies).
    struct PhotoInput: Equatable, Sendable {
        var id: Int64
        var path: String
        var fileSize: Int64?
        var masterId: Int64?
        var versionKey: String?

        var isVirtualCopy: Bool { versionKey != nil }
    }

    /// One folder-mirrored collection of the catalog (the caller passes every collection that has a `folderPath`).
    struct CollectionInput: Equatable, Sendable {
        var id: Int64
        var name: String
        var folderPath: String?
        var isFolder: Bool
        var parentId: Int64? = nil
    }

    /// A master that will be repointed.
    struct Move: Equatable, Sendable {
        var photoID: Int64
        var oldPath: String
        var newPath: String
        /// The catalogued size at plan time; the transaction refuses a row whose size has changed since.
        var catalogSize: Int64
        /// The size read at the new path, written to the row (equal to `catalogSize` for a plan built by `make`).
        var fileSize: Int64
    }

    /// A folder collection whose `folderPath` (and, for the root only, `name`) changes.
    struct CollectionRewrite: Equatable, Sendable {
        var id: Int64
        var oldPath: String
        var newPath: String
        /// Non-nil only for the root collection: the new root's last path component.
        var newName: String?
        /// True only for the root: its parent folder does not contain the new location, so it becomes a top-level folder.
        var clearsParent = false
    }

    var oldRoot: String
    var newRoot: String
    /// Masters found at the new location with the catalogued size.
    var moves: [Move]
    /// Masters with no regular file at the new path, a different size, or no catalogued size to compare.
    var stillMissing: [Int64]
    /// Masters whose new path another master outside the set already owns (or that a second photo of the set maps to).
    var collides: [Int64]
    /// Virtual copies that follow a found master.
    var copiesFollowing: Int
    /// Photos whose path is not under the old root (ignored).
    var ignoredOutsideRoot: Int
    var collectionRewrites: [CollectionRewrite]
    /// New `folderPath`s already held by a collection outside the rewrite set. Any entry blocks the whole operation.
    var collectionCollisions: [String]

    /// True when the operation may be applied: nothing blocks it (collection collisions) and at least one photo moves.
    var canApply: Bool { collectionCollisions.isEmpty && !moves.isEmpty }

    /// Builds the plan, or throws a refusal.
    /// - Parameters:
    ///   - photos: every photo row whose path may be under `oldRoot` (extra rows are ignored and counted).
    ///   - collections: every collection that has a `folderPath`.
    ///   - exists: true only for a REGULAR FILE at the path (the caller decides what that means).
    ///   - size: the file's size in bytes, nil when unreadable.
    ///   - isOwnedByOtherMaster: true when a master row OUTSIDE `photos` already holds the path, ASCII-case-insensitively
    ///     (see the type's ownership rule).
    static func make(
        oldRoot rawOldRoot: String,
        newRoot rawNewRoot: String,
        photos: [PhotoInput],
        collections: [CollectionInput],
        exists: (String) -> Bool,
        size: (String) -> Int64?,
        isOwnedByOtherMaster: (String) -> Bool
    ) throws -> FolderRelocationPlan {
        let oldRoot = trimmed(rawOldRoot)
        let newRoot = trimmed(rawNewRoot)
        guard oldRoot.hasPrefix("/"), oldRoot.count > 1 else { throw FolderRelocationRefusal.invalidOldRoot }
        guard newRoot.hasPrefix("/"), newRoot.count > 1 else { throw FolderRelocationRefusal.invalidNewRoot }
        guard newRoot != oldRoot else { throw FolderRelocationRefusal.sameFolder }
        guard !newRoot.hasPrefix(oldRoot + "/") else { throw FolderRelocationRefusal.newInsideOld }
        guard !oldRoot.hasPrefix(newRoot + "/") else { throw FolderRelocationRefusal.oldInsideNew }

        let oldPrefix = oldRoot + "/"
        let newPrefix = newRoot + "/"
        func mapped(_ path: String) -> String? {
            path.hasPrefix(oldPrefix) ? newPrefix + path.dropFirst(oldPrefix.count) : nil
        }

        var moves: [Move] = []
        var stillMissing: [Int64] = []
        var collides: [Int64] = []
        var ignored = 0
        var claimed: Set<String> = []
        var foundMasterIDs: Set<Int64> = []
        for photo in photos.sorted(by: { $0.id < $1.id }) where !photo.isVirtualCopy {
            guard let newPath = mapped(photo.path) else { ignored += 1; continue }
            if isOwnedByOtherMaster(newPath) || !claimed.insert(asciiFolded(newPath)).inserted {
                collides.append(photo.id)
                continue
            }
            if exists(newPath), let onDisk = size(newPath), let catalogued = photo.fileSize, onDisk == catalogued {
                moves.append(Move(
                    photoID: photo.id, oldPath: photo.path, newPath: newPath, catalogSize: catalogued, fileSize: onDisk
                ))
                foundMasterIDs.insert(photo.id)
            } else {
                stillMissing.append(photo.id)
            }
        }
        var copies = 0
        for photo in photos where photo.isVirtualCopy {
            guard mapped(photo.path) != nil else { ignored += 1; continue }
            if let masterId = photo.masterId, foundMasterIDs.contains(masterId) { copies += 1 }
        }

        let foldersByID = Dictionary(collections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var rewrites: [CollectionRewrite] = []
        for collection in collections.sorted(by: { $0.id < $1.id }) where collection.isFolder {
            guard let path = collection.folderPath.map(trimmed) else { continue }
            if path == oldRoot {
                // A nested root keeps its parent only when the new location is still inside that parent's folder.
                var clearsParent = false
                if let parentID = collection.parentId {
                    let parentPath = foldersByID[parentID]?.folderPath.map(trimmed)
                    clearsParent = parentPath.map { !newRoot.hasPrefix($0 == "/" ? "/" : $0 + "/") } ?? true
                }
                rewrites.append(CollectionRewrite(
                    id: collection.id, oldPath: path, newPath: newRoot, newName: lastComponent(of: newRoot),
                    clearsParent: clearsParent
                ))
            } else if let newPath = mapped(path) {
                rewrites.append(CollectionRewrite(id: collection.id, oldPath: path, newPath: newPath, newName: nil))
            }
        }
        let rewrittenIDs = Set(rewrites.map(\.id))
        let targets = Set(rewrites.map(\.newPath))
        var collisions: [String] = []
        for collection in collections where !rewrittenIDs.contains(collection.id) {
            if let path = collection.folderPath.map(trimmed), targets.contains(path), !collisions.contains(path) {
                collisions.append(path)
            }
        }

        return FolderRelocationPlan(
            oldRoot: oldRoot, newRoot: newRoot, moves: moves, stillMissing: stillMissing, collides: collides,
            copiesFollowing: copies, ignoredOutsideRoot: ignored, collectionRewrites: rewrites,
            collectionCollisions: collisions.sorted()
        )
    }

    /// A root with trailing slashes dropped (the form every comparison here uses).
    static func trimmedRoot(_ path: String) -> String { trimmed(path) }

    private static func trimmed(_ path: String) -> String {
        var result = path
        while result.count > 1, result.hasSuffix("/") { result.removeLast() }
        return result
    }

    /// ASCII letters lower-cased, everything else untouched: the same folding as SQLite's NOCASE.
    static func asciiFolded(_ path: String) -> String {
        String(String.UnicodeScalarView(path.unicodeScalars.map {
            ($0.value >= 0x41 && $0.value <= 0x5A) ? Unicode.Scalar($0.value + 32) ?? $0 : $0
        }))
    }

    private static func lastComponent(of path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}

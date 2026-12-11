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

/// Why applying a plan was refused inside the transaction (the catalog changed since the plan was made). Nothing was written.
enum FolderRelocationWriteError: Error, Equatable, Sendable {
    /// The photo row is gone, is a copy, or no longer holds the planned old path.
    case photoChanged(Int64)
    /// Another master already owns this destination path.
    case destinationTaken(String)
    /// The folder collection is gone or no longer holds the planned old path.
    case collectionChanged(Int64)
    /// Another collection already holds this folder path.
    case collectionPathTaken(String)
}

/// The pure half of "relocate a whole missing folder": maps every catalogued photo under an old root to the same relative
/// place under a new root and classifies it, with no disk, UI or database access (`exists` / `size` / the path-owner probe are
/// injected). `CatalogDatabase.relocateFolder(plan:)` applies it. Files are never touched.
///
/// Paths are compared as STORED: the exact prefix `oldRoot + "/"` is replaced by `newRoot + "/"`. Only trailing slashes are
/// dropped from the two roots; there is no case folding and no symlink resolution (`/private/tmp` and `/tmp` are different
/// spellings). A photo whose path does not start with `oldRoot + "/"` is ignored and counted.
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
    }

    /// A master that will be repointed.
    struct Move: Equatable, Sendable {
        var photoID: Int64
        var oldPath: String
        var newPath: String
        /// The size read at the new path (equal to the catalog's by construction of `found`).
        var fileSize: Int64
    }

    /// A folder collection whose `folderPath` (and, for the root only, `name`) changes.
    struct CollectionRewrite: Equatable, Sendable {
        var id: Int64
        var oldPath: String
        var newPath: String
        /// Non-nil only for the root collection: the new root's last path component.
        var newName: String?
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
    ///   - isOwnedByOtherMaster: true when a master row OUTSIDE `photos` already holds the path.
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
            if isOwnedByOtherMaster(newPath) || !claimed.insert(newPath).inserted {
                collides.append(photo.id)
                continue
            }
            if exists(newPath), let onDisk = size(newPath), let catalogued = photo.fileSize, onDisk == catalogued {
                moves.append(Move(photoID: photo.id, oldPath: photo.path, newPath: newPath, fileSize: onDisk))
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

        var rewrites: [CollectionRewrite] = []
        for collection in collections.sorted(by: { $0.id < $1.id }) where collection.isFolder {
            guard let path = collection.folderPath.map(trimmed) else { continue }
            if path == oldRoot {
                rewrites.append(CollectionRewrite(
                    id: collection.id, oldPath: path, newPath: newRoot, newName: lastComponent(of: newRoot)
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

    private static func lastComponent(of path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}

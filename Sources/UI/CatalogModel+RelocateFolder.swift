import Darwin
import Foundation

/// The catalog half of "Relocate Folder…" (the flow and its dialogs are `RelocateFolderModel`): building the preview, applying the plan through
/// the D94 write chain, and the bookkeeping that follows (saved folder access, watched folders, in-memory caches, the "missing" marks).
/// Nothing here moves, copies, renames or deletes a file: the catalog is the only thing rewritten.
extension CatalogModel {
    /// Reads the photos and folders under `oldRoot`, checks `newRoot` on disk (off the main actor) and builds the plan. Throws
    /// `FolderRelocationRefusal` for a root that cannot be used.
    func buildRelocationPreview(collectionID: Int64, oldRoot: String, newRoot: String) async throws -> RelocateFolderRules.Preview {
        guard let database else { throw CatalogDatabaseError(message: "The photo catalog isn't ready yet — try again in a moment.") }
        let everything = try await database.allPhotos()
        let allCollections = try await database.allCollections()
        let prefix = FolderRelocationPlan.trimmedRoot(oldRoot) + "/"
        let masterPaths = everything.filter { !$0.isVirtualCopy }.map(\.path) // the O(N) fold into the owner set happens inside the detached task
        let underRoot = everything.filter { $0.path.hasPrefix(prefix) }
        let inputs = underRoot.compactMap { photo -> FolderRelocationPlan.PhotoInput? in
            guard let id = photo.id else { return nil }
            return .init(id: id, path: photo.path, fileSize: photo.fileSize, masterId: photo.masterId, versionKey: photo.versionKey)
        }
        let noSize = Set(inputs.filter { $0.fileSize == nil && !$0.isVirtualCopy }.map(\.id))
        let collections = allCollections.compactMap { collection -> FolderRelocationPlan.CollectionInput? in
            guard let id = collection.id, collection.folderPath != nil else { return nil }
            return .init(id: id, name: collection.name, folderPath: collection.folderPath, isFolder: collection.isFolder, parentId: collection.parentId)
        }
        let plan = try await Task.detached(priority: .userInitiated) {
            let owner = RelocateFolderRules.ownerCheck(masterPaths: masterPaths, oldRoot: oldRoot)
            return try FolderRelocationPlan.make(
                oldRoot: oldRoot, newRoot: newRoot, photos: inputs, collections: collections,
                exists: { Self.isRegularFile($0) }, size: { Self.fileSize($0) }, isOwnedByOtherMaster: owner)
        }.value
        return RelocateFolderRules.Preview(
            collectionID: collectionID, plan: plan, stillMissingNoSize: plan.stillMissing.filter { noSize.contains($0) }.count)
    }

    /// A regular file at the path (a symlink is followed, like opening it would).
    nonisolated static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    nonisolated static func fileSize(_ path: String) -> Int64? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    /// Applies `preview.plan` behind every write already queued (D94), then does the follow-up bookkeeping. A failure changed nothing.
    func applyFolderRelocation(_ preview: RelocateFolderRules.Preview) async -> Result<FolderRelocationResult, Error> {
        guard let database else {
            return .failure(CatalogDatabaseError(message: "The photo catalog isn't ready yet — try again in a moment."))
        }
        let plan = preview.plan
        let task = enqueueWrite { () -> Result<FolderRelocationResult, Error> in
            do { return .success(try await database.relocateFolder(plan: plan)) } catch { return .failure(error) }
        }
        let outcome = await task.value
        if case .success = outcome { await finishFolderRelocation(plan) }
        return outcome
    }

    /// After a successful write: forget the old folder's saved access and caches, keep the watch on a moved watched folder, reload.
    func finishFolderRelocation(_ plan: FolderRelocationPlan) async {
        let oldRoot = plan.oldRoot
        // The old folder's own saved permission (and any under it) names a place that is gone; the new root's was saved when it was chosen.
        // A bookmark of a PARENT folder is not under the old root and stays.
        folderBookmarks = folderBookmarks.filter { !RelocateFolderRules.isUnder($0.key, root: oldRoot) }
        activeFolders = activeFolders.filter { !RelocateFolderRules.isUnder($0, root: oldRoot) }
        let oldWatched = watchedFolderPaths.filter { RelocateFolderRules.isUnder($0, root: oldRoot) }.sorted()
        for path in oldWatched { setWatchingFolder(path, false) } // stops the old watcher and saves the shorter list
        if !oldWatched.isEmpty {
            watchedFolderPaths.formUnion(RelocateFolderRules.rewrittenWatchedPaths(oldWatched, oldRoot: oldRoot, newRoot: plan.newRoot))
            preferences.watchedFolderPaths = Array(watchedFolderPaths)
        }
        forgetPathCaches(under: oldRoot)
        await refresh()
        requestThumbnailsAgain(under: plan.newRoot)
        if !oldWatched.isEmpty { startWatchedFolders() }
        // Offline-edit rows were re-keyed in the write; the snapshots are rebuilt from the new paths.
        _ = await refreshSmartPreviewSnapshot()
        await refreshSidecarSnapshots()
        await refreshMissingFolders()
    }

    /// Recomputes `missingFolderPaths` off the main actor. A folder on a drive that is not connected is never statted and never marked.
    func refreshMissingFolders(mounts mountProvider: @escaping @Sendable () -> [ProbeVolume.Mount] = { ProbeVolume.currentMounts() }) async {
        missingFoldersGeneration += 1
        let generation = missingFoldersGeneration
        let paths = collections.filter(\.isFolder).compactMap(\.folderPath)
        let missing = await Task.detached(priority: .utility) { () -> Set<String> in
            let mounts = mountProvider()
            return RelocateFolderRules.missingFolderPaths(
                paths,
                volumeMounted: { SidecarFolderAccess.volumeIsMounted(forFolder: $0, mounts: mounts) },
                folderExists: { path in
                    var isDirectory: ObjCBool = false
                    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
                })
        }.value
        guard generation == missingFoldersGeneration else { return } // a newer run started meanwhile and owns the answer
        if missing != missingFolderPaths { missingFolderPaths = missing }
    }

    func isFolderMissing(_ path: String?) -> Bool { path.map { missingFolderPaths.contains($0) } ?? false }
}

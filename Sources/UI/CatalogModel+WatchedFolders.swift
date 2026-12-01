import Foundation

/// Runs the `FolderWatcher`s of the folders the user marked "Watch for New Photos" and imports what they report through the same path the
/// drop import uses (`registerDroppedPhotos`: only the new files, one serialized catalog write, no folder rescan). Nothing here moves, renames
/// or deletes a file. Persistence: folder PATHS in `AppPreferences.watchedFolderPaths` (a collection id would not survive a catalog restore;
/// the folder-mirrored collection is found again by path).
@MainActor
final class WatchedFolderCenter {
    var watchers: [String: FolderWatcher] = [:]
    /// Files reported but not yet imported, by folder path. Kept (never dropped) while a file tool is busy.
    var queue: [String: [URL]] = [:]
    var retryTask: Task<Void, Never>?
    var isDraining = false
    /// Seconds between busy re-checks (a by-eye convention).
    var retryDelay: TimeInterval = 3
    var debounce: TimeInterval = 2

    func stopAll() {
        retryTask?.cancel()
        retryTask = nil
        for watcher in watchers.values { watcher.stop() }
        watchers.removeAll()
    }
}

extension CatalogModel {
    /// True when `folderPath` can be watched: a folder-mirrored collection whose access the catalog already holds.
    func canWatchFolder(_ folderPath: String) -> Bool {
        collections.contains { $0.isFolder && $0.folderPath == folderPath } && isFolderCovered(URL(fileURLWithPath: folderPath))
    }

    func isWatchingFolder(_ folderPath: String) -> Bool { watchedFolderPaths.contains(folderPath) }

    /// The context-menu toggle.
    func setWatchingFolder(_ folderPath: String, _ watching: Bool) {
        if watching {
            guard canWatchFolder(folderPath) else { return }
            watchedFolderPaths.insert(folderPath)
        } else {
            watchedFolderPaths.remove(folderPath)
        }
        preferences.watchedFolderPaths = Array(watchedFolderPaths)
        if watching {
            startWatcher(for: folderPath)
        } else {
            watchedFolders.watchers[folderPath]?.stop()
            watchedFolders.watchers[folderPath] = nil
            watchedFolders.queue[folderPath] = nil
        }
    }

    /// Starts a watcher for every saved folder that is reachable right now. Called once the catalog has opened and loaded; a folder that is
    /// offline or no longer covered is skipped silently (it stays saved, so it resumes when it is back at the next launch).
    func startWatchedFolders() {
        for path in watchedFolderPaths { startWatcher(for: path) }
    }

    func stopWatchedFolders() { watchedFolders.stopAll() }

    private func startWatcher(for folderPath: String) {
        guard watchedFolders.watchers[folderPath] == nil, canWatchFolder(folderPath) else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderPath, isDirectory: &isDirectory), isDirectory.boolValue else { return }
        let watcher = FolderWatcher(
            folder: URL(fileURLWithPath: folderPath),
            debounce: watchedFolders.debounce,
            onReady: { [weak self] urls in
                Task { @MainActor in self?.watchedFilesArrived(urls, in: folderPath) }
            },
            onGone: { [weak self] in
                Task { @MainActor in
                    self?.watchedFolders.watchers[folderPath] = nil
                    self?.watchedFolders.queue[folderPath] = nil
                }
            })
        if watcher.start() { watchedFolders.watchers[folderPath] = watcher }
    }

    /// The tools that move or rewrite files, or hold the catalog, are not running. Imports wait for this; they are never dropped.
    var watchedImportMayRun: Bool {
        !(fileToolBusy || isImporting || isRenameInProgress || mergeBusy || backupBusy)
    }

    func watchedFilesArrived(_ urls: [URL], in folderPath: String) {
        guard watchedFolderPaths.contains(folderPath) else { return }
        watchedFolders.queue[folderPath, default: []].append(contentsOf: urls)
        drainWatchedQueue()
    }

    func drainWatchedQueue() {
        let center = watchedFolders
        guard !center.isDraining, !center.queue.isEmpty else { return }
        guard watchedImportMayRun, database != nil else {
            guard center.retryTask == nil else { return }
            center.retryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((self?.watchedFolders.retryDelay ?? 3) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.watchedFolders.retryTask = nil
                self?.drainWatchedQueue()
            }
            return
        }
        center.isDraining = true
        let batches = center.queue
        center.queue = [:]
        Task { [weak self] in
            guard let self else { return }
            var added: [(name: String, count: Int)] = []
            var failures: [String] = []
            for (path, urls) in batches.sorted(by: { $0.key < $1.key }) {
                let folder = URL(fileURLWithPath: path)
                // Skip anything that vanished or was renamed away since it was reported.
                let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
                guard !existing.isEmpty, watchedFolderPaths.contains(path) else { continue }
                do {
                    let (result, _) = try await registerDroppedPhotos(existing, under: folder, access: nil)
                    added.append((folder.lastPathComponent, result.inserted))
                } catch {
                    failures.append("\u{201C}\(folder.lastPathComponent)\u{201D}: \(error.localizedDescription)")
                }
            }
            watchedFolders.isDraining = false
            if let text = WatchedFolderToastText.message(added) {
                post(Feedback(kind: .done, title: Self.feedbackTitle, message: text))
            }
            if !failures.isEmpty {
                post(.error(Self.feedbackTitle, "New photos in a watched folder could not be added.\n" + failures.joined(separator: "\n")))
            }
            drainWatchedQueue()
        }
    }
}

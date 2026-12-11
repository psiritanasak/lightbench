import Foundation

/// Runs the `FolderWatcher`s of the folders the user marked "Watch for New Photos" and imports what they report (`registerWatchedPhotos`: only
/// the new files, through the D94 write chain, no folder rescan). Nothing here moves, renames or deletes a file. Persistence: folder PATHS in
/// `AppPreferences.watchedFolderPaths` (a collection id would not survive a catalog restore; the folder-mirrored collection is found again by
/// path). "Saved" (`watchedFolderPaths`) and "active" (`activeWatchedFolderPaths`) are separate: a saved folder whose volume is offline or whose
/// access is gone is not active; it is retried every `inactiveRetryDelay` seconds and resumes when it is back.
@MainActor
final class WatchedFolderCenter {
    struct Running {
        let token: UUID
        let watcher: FolderWatcher
    }
    var watchers: [String: Running] = [:]
    /// Paths with a start attempt in flight (the attempt runs off the main thread).
    var starting: Set<String> = []
    /// Files reported but not yet imported, by folder path. Kept (never dropped) while a file tool is busy.
    var queue: [String: [URL]] = [:]
    /// Files whose folder was away (volume unmounted) when their import came up, by folder path; moved back to `queue` when a watcher for the
    /// folder is running again. Bounded per folder (`maxAwayFiles`); cleared when the folder is no longer watched.
    var away: [String: [URL]] = [:]
    static let maxAwayFiles = 500
    /// Token of the watcher whose start attempt is in flight, by path: its first report can arrive before the main actor has installed it.
    var startingTokens: [String: UUID] = [:]
    var retryTask: Task<Void, Never>?
    var inactiveRetryTask: Task<Void, Never>?
    var isDraining = false
    /// Paths already told about ("can't watch right now"), so the warning shows once per session.
    var warned: Set<String> = []
    /// Seconds between busy re-checks (a by-eye convention).
    var retryDelay: TimeInterval = 3
    /// Seconds between attempts to resume a saved folder that is not active (by eye).
    var inactiveRetryDelay: TimeInterval = 30
    var debounce: TimeInterval = 2
}

extension CatalogModel {
    /// True when `folderPath` can be watched: a folder-mirrored collection whose access the catalog already holds.
    func canWatchFolder(_ folderPath: String) -> Bool {
        collections.contains { $0.isFolder && $0.folderPath == folderPath } && isFolderCovered(URL(fileURLWithPath: folderPath))
    }

    func isWatchingFolder(_ folderPath: String) -> Bool { watchedFolderPaths.contains(folderPath) }

    /// Saved but not running (offline volume, access lost): the menu says so.
    func isWatchInactive(_ folderPath: String) -> Bool {
        watchedFolderPaths.contains(folderPath) && !activeWatchedFolderPaths.contains(folderPath)
    }

    /// The context-menu toggle. Turning ON is refused (nothing saved) unless `canWatchFolder`.
    func setWatchingFolder(_ folderPath: String, _ watching: Bool) {
        if watching {
            guard canWatchFolder(folderPath) else { return }
            watchedFolderPaths.insert(folderPath)
        } else {
            watchedFolderPaths.remove(folderPath)
        }
        preferences.watchedFolderPaths = Array(watchedFolderPaths)
        if watching {
            watchedFolders.warned.remove(folderPath)
            startWatcher(for: folderPath)
        } else {
            watchedFolders.watchers[folderPath]?.watcher.stop()
            watchedFolders.watchers[folderPath] = nil
            watchedFolders.queue[folderPath] = nil
            watchedFolders.away[folderPath] = nil
            activeWatchedFolderPaths.remove(folderPath)
        }
    }

    /// Starts a watcher for every saved folder not already running. Called once the catalog has opened and loaded, and by the retry timer.
    func startWatchedFolders() {
        for path in watchedFolderPaths { startWatcher(for: path) }
    }

    /// Non-blocking: the existence check, `open` and first listing run on a background thread; only publishing happens on the main actor.
    private func startWatcher(for folderPath: String) {
        let center = watchedFolders
        guard center.watchers[folderPath] == nil, !center.starting.contains(folderPath) else { return }
        guard canWatchFolder(folderPath) else { attemptFailed(folderPath); return }
        center.starting.insert(folderPath)
        let token = UUID()
        center.startingTokens[folderPath] = token
        let debounce = center.debounce
        Task.detached { [weak self] in
            var isDirectory: ObjCBool = false
            var watcher: FolderWatcher?
            if FileManager.default.fileExists(atPath: folderPath, isDirectory: &isDirectory), isDirectory.boolValue {
                let candidate = FolderWatcher(
                    folder: URL(fileURLWithPath: folderPath),
                    debounce: debounce,
                    onReady: { urls in
                        Task { @MainActor in self?.watchedFilesArrived(urls, in: folderPath, token: token) }
                    },
                    onGone: {
                        Task { @MainActor in self?.watcherEnded(folderPath, token: token) }
                    })
                if candidate.start() { watcher = candidate }
            }
            await MainActor.run {
                guard let self else { watcher?.stop(); return }
                self.watchedFolders.starting.remove(folderPath)
                self.watchedFolders.startingTokens[folderPath] = nil
                if let watcher, self.watchedFolderPaths.contains(folderPath), self.watchedFolders.watchers[folderPath] == nil {
                    self.watchedFolders.watchers[folderPath] = WatchedFolderCenter.Running(token: token, watcher: watcher)
                    self.activeWatchedFolderPaths.insert(folderPath)
                    // The folder is back: offer the files kept while it was away.
                    self.restoreAwayFiles(for: folderPath)
                } else if let watcher {
                    watcher.stop()   // switched off while the attempt ran
                } else {
                    self.attemptFailed(folderPath)
                }
            }
        }
    }

    /// Moves the files kept while `folderPath` was away back to the import queue and drains it.
    func restoreAwayFiles(for folderPath: String) {
        guard let kept = watchedFolders.away.removeValue(forKey: folderPath), !kept.isEmpty else { return }
        watchedFolders.queue[folderPath, default: []].append(contentsOf: kept)
        drainWatchedQueue()
    }

    /// A saved folder could not be watched: say so once (a warning toast), and try again later.
    private func attemptFailed(_ folderPath: String) {
        guard watchedFolderPaths.contains(folderPath) else { return }
        activeWatchedFolderPaths.remove(folderPath)
        let center = watchedFolders
        if center.warned.insert(folderPath).inserted {
            let name = URL(fileURLWithPath: folderPath).lastPathComponent
            post(Feedback(kind: .warning, title: Self.feedbackTitle,
                          message: "Can\u{2019}t watch \u{201C}\(name)\u{201D} right now. It will resume when the folder is available."))
        }
        guard center.inactiveRetryTask == nil else { return }
        center.inactiveRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.watchedFolders.inactiveRetryDelay ?? 30) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.watchedFolders.inactiveRetryTask = nil
            self.startWatchedFolders()
        }
    }

    /// The watcher saw its folder vanish. Only the watcher this token belongs to is removed (a newer one for the same path stays).
    func watcherEnded(_ folderPath: String, token: UUID) {
        guard watchedFolders.watchers[folderPath]?.token == token else { return }
        watchedFolders.watchers[folderPath] = nil
        // The queue is kept: the drain moves files of an absent folder to `away` instead of dropping them.
        activeWatchedFolderPaths.remove(folderPath)
        if watchedFolderPaths.contains(folderPath) { attemptFailed(folderPath) }
        drainWatchedQueue()
    }

    /// The tools that move or rewrite files, or hold the catalog, are not running. Imports wait for this; they are never dropped.
    var watchedImportMayRun: Bool {
        !(fileToolBusy || isImporting || isRenameInProgress || mergeBusy || backupBusy)
    }

    /// A watcher reported finished files (`token` nil: a test call). A report from a watcher that is no longer the current one is ignored.
    func watchedFilesArrived(_ urls: [URL], in folderPath: String, token: UUID? = nil) {
        guard watchedFolderPaths.contains(folderPath) else { return }
        if let token, watchedFolders.watchers[folderPath]?.token != token, watchedFolders.startingTokens[folderPath] != token { return }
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
            var droppedAway = 0
            var failures: [String] = []
            for (path, urls) in batches.sorted(by: { $0.key < $1.key }) {
                let folder = URL(fileURLWithPath: path)
                guard watchedFolderPaths.contains(path) else { continue }
                var isDirectory: ObjCBool = false
                if !(FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue) {
                    // Folder away (unmounted volume): keep the files for when it returns, bounded and without duplicates.
                    var kept = watchedFolders.away[path] ?? []
                    var have = Set(kept.map(\.path))
                    for url in urls where have.insert(url.path).inserted {   // a duplicate (also within this batch) is neither kept twice nor counted as dropped
                        if kept.count < WatchedFolderCenter.maxAwayFiles { kept.append(url) } else { droppedAway += 1 }
                    }
                    watchedFolders.away[path] = kept
                    continue
                }
                // The folder is here: files parked earlier (it was missing at an earlier check but its watcher never ended) join this batch.
                var urls = urls
                if let parked = watchedFolders.away.removeValue(forKey: path) {
                    let have = Set(urls.map(\.path))
                    urls = parked.filter { !have.contains($0.path) } + urls
                }
                // A file that vanished since it was reported has nothing to import (and is not offered again).
                let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
                guard watchedFolderPaths.contains(path) else { continue }
                guard !existing.isEmpty else { watchedFolders.watchers[path]?.watcher.finish(urls, success: true); continue }
                do {
                    let result = try await registerWatchedPhotos(existing, under: folder)
                    added.append((folder.lastPathComponent, result.inserted))
                    watchedFolders.watchers[path]?.watcher.finish(urls, success: true)
                } catch {
                    watchedFolders.watchers[path]?.watcher.finish(urls, success: false)
                    failures.append("\u{201C}\(folder.lastPathComponent)\u{201D}: \(error.localizedDescription)")
                }
            }
            watchedFolders.isDraining = false
            if droppedAway > 0 {
                post(Feedback(kind: .incomplete, title: Self.feedbackTitle,
                              message: "\(droppedAway) new photo\(droppedAway == 1 ? "" : "s") could not be kept while a watched folder was unavailable (limit \(WatchedFolderCenter.maxAwayFiles)). Import the folder again to add them."))
            }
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

import Foundation

// MARK: - Pure rules

/// Which directory entries a watched folder may import. Everything the app itself writes beside photos (sidecars, XMP, hidden temp files such as
/// `.photoapp-rename-…`), Finder droppings and hidden files are ignored; the rest must be a supported image type (`PhotoImporter` rules).
enum WatchedFileFilter {
    static func isCandidate(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        if name.hasPrefix(".") { return false }   // hidden: .DS_Store, ._AppleDouble, .photoapp-* temp files
        if lower.hasSuffix(".photoapp.json") { return false }
        if lower.hasSuffix(".xmp") || lower.hasSuffix(".part") || lower.hasSuffix(".crdownload") || lower.hasSuffix(".tmp") { return false }
        return PhotoImporter.isSupportedImage(url)
    }
}

/// "Is this file still being written?" — a file is ready only when two successive looks (one debounce apart) saw the same size and mtime.
enum WatchedFileStability {
    struct Snapshot: Equatable, Sendable {
        var size: Int64
        var modified: Date
    }
    enum Decision: Equatable { case ready, wait, gone }

    static func decide(previous: Snapshot?, current: Snapshot?) -> Decision {
        guard let current else { return .gone }
        guard let previous else { return .wait }
        // An empty file is a placeholder (a copy that just started), never ready.
        return previous == current && current.size > 0 ? .ready : .wait
    }
}

/// The text of the "new photos" toast.
enum WatchedFolderToastText {
    /// `added`: (folder name, photos actually added), zero counts ignored. nil when nothing was added.
    static func message(_ added: [(name: String, count: Int)]) -> String? {
        let parts = added.filter { $0.count > 0 }
        guard !parts.isEmpty else { return nil }
        func photos(_ n: Int) -> String { "\(n) new photo\(n == 1 ? "" : "s")" }
        if parts.count == 1, let one = parts.first { return "Added \(photos(one.count)) to \u{201C}\(one.name)\u{201D}" }
        let total = parts.reduce(0) { $0 + $1.count }
        let detail = parts.map { "\($0.count) to \u{201C}\($0.name)\u{201D}" }.joined(separator: ", ")
        return "Added \(photos(total)) (\(detail))"
    }
}

/// The watched folder paths as stored: schema-tolerant (anything that is not an array of non-empty strings reads as none), de-duplicated, sorted.
enum WatchedFolderSet {
    static func normalized(_ paths: [String]) -> [String] {
        Array(Set(paths.filter { !$0.isEmpty })).sorted()
    }
}

// MARK: - Watcher

/// Watches ONE folder (non-recursive: a kqueue vnode source reports only the folder's own entries; a subfolder is a separate folder) and
/// reports new, finished image files once. Files already there when the watcher starts are the baseline and never reported. It only reads
/// directory listings and file attributes; it never touches a file.
///
/// A folder event schedules a scan `debounce` later (2 s in the app: a by-eye convention, not measured). A scan reports a candidate only after
/// two looks saw the same size and mtime (`WatchedFileStability`); a file still changing, or newly seen, schedules another scan. The folder
/// disappearing (volume ejected, folder deleted) stops the watcher and calls `onGone` once.
final class FolderWatcher: @unchecked Sendable {
    let folder: URL
    private let debounce: TimeInterval
    private let onReady: @Sendable ([URL]) -> Void
    private let onGone: @Sendable () -> Void
    private let queue = DispatchQueue(label: "photoapp.folder-watcher")
    // All below touched only on `queue`.
    private var source: DispatchSourceFileSystemObject?
    private var scanScheduled = false
    private var known: Set<String> = []
    private var pending: [String: WatchedFileStability.Snapshot] = [:]
    private var stopped = false

    init(folder: URL, debounce: TimeInterval = 2, onReady: @escaping @Sendable ([URL]) -> Void, onGone: @escaping @Sendable () -> Void = {}) {
        self.folder = folder
        self.debounce = debounce
        self.onReady = onReady
        self.onGone = onGone
    }

    deinit { source?.cancel() }

    /// Starts watching. Returns false (nothing started) when the folder cannot be opened.
    @discardableResult
    func start() -> Bool {
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return false }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke, .extend], queue: queue)
        queue.sync {
            known = Set(Self.listing(of: folder).map(\.path))
            source = src
        }
        src.setEventHandler { [weak self] in self?.folderChanged() }
        src.setCancelHandler { close(fd) }
        src.resume()
        return true
    }

    func stop() {
        queue.sync {
            stopped = true
            source?.cancel()
            source = nil
        }
    }

    private static func listing(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
    }

    private func folderChanged() {
        guard !stopped else { return }
        scheduleScan()
    }

    private func scheduleScan() {
        guard !scanScheduled, !stopped else { return }
        scanScheduled = true
        queue.asyncAfter(deadline: .now() + debounce) { [weak self] in self?.scan() }
    }

    private func scan() {
        scanScheduled = false
        guard !stopped else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            stopped = true
            source?.cancel()
            source = nil
            onGone()
            return
        }
        var ready: [URL] = []
        var stillWaiting = false
        let present = Self.listing(of: folder)
        for url in present where WatchedFileFilter.isCandidate(url) && !known.contains(url.path) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let current = (attrs?[.size] as? NSNumber).flatMap { size in
                (attrs?[.modificationDate] as? Date).map { WatchedFileStability.Snapshot(size: size.int64Value, modified: $0) }
            }
            switch WatchedFileStability.decide(previous: pending[url.path], current: current) {
            case .ready:
                pending[url.path] = nil
                known.insert(url.path)
                ready.append(url)
            case .wait:
                if let current { pending[url.path] = current }
                stillWaiting = true
            case .gone:
                pending[url.path] = nil
            }
        }
        // Forget pending files that vanished (a temp name renamed away).
        let presentPaths = Set(present.map(\.path))
        pending = pending.filter { presentPaths.contains($0.key) }
        if !ready.isEmpty { onReady(ready.sorted { $0.path < $1.path }) }
        if stillWaiting { scheduleScan() }
    }
}

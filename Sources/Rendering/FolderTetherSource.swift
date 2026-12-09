import Foundation

/// Tether through a FOLDER: many cameras' own software (and Wi-Fi / FTP transfer tools) writes each new shot into a folder. This source is a
/// `FolderWatcher` over that folder (files already there are a baseline, a file is reported once its size and date stop changing) that
/// reports each finished photo as a `TetherRemoteFile` whose download is a plain copy. The watched folder is only ever read: files in it
/// are never moved, renamed or deleted.
final class FolderTetherSource: TetherSource, @unchecked Sendable {
    let folder: URL
    private let debounce: TimeInterval
    private let lock = NSLock()
    private var watcher: FolderWatcher?
    private var urlsByID: [String: URL] = [:]

    init(folder: URL, debounce: TimeInterval = 2) {
        self.folder = folder
        self.debounce = debounce
    }

    func start(onEvent: @escaping @Sendable (TetherEvent) -> Void) async -> TetherStartResult {
        // Opening and listing the folder blocks (a card or network volume can be slow): never on the main thread.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: self.startBlocking(onEvent: onEvent)) }
        }
    }

    private func startBlocking(onEvent: @escaping @Sendable (TetherEvent) -> Void) -> TetherStartResult {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failed("The folder \u{201C}\(folder.lastPathComponent)\u{201D} could not be found.")
        }
        let candidate = FolderWatcher(
            folder: folder, debounce: debounce,
            onReady: { [weak self] urls in
                guard let self else { return }
                for url in urls {
                    // Only regular files: a symlink would be copied as a symlink and its size check would compare link sizes.
                    guard Self.isRegularFile(url) else { self.markHandled(url); continue }
                    onEvent(.newFile(self.remoteFile(for: url)))
                }
            },
            onGone: { onEvent(.ended("The folder \u{201C}\(self.folder.lastPathComponent)\u{201D} is no longer available.")) }
        )
        guard candidate.start() else { return .failed("The folder \u{201C}\(folder.lastPathComponent)\u{201D} could not be watched.") }
        lock.lock(); watcher = candidate; lock.unlock()
        return .started
    }

    func stop() {
        lock.lock()
        let current = watcher
        watcher = nil
        lock.unlock()
        current?.stop()
    }

    func finished(_ file: TetherRemoteFile, success: Bool) {
        lock.lock()
        let url = urlsByID.removeValue(forKey: file.id)
        let current = watcher
        lock.unlock()
        if let url { current?.finish([url], success: success) }
    }

    static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }

    /// A reported file this source will never offer (not a regular file): the watcher is told it is handled so it is not offered again.
    private func markHandled(_ url: URL) {
        lock.lock(); let current = watcher; lock.unlock()
        current?.finish([url], success: true)
    }

    private func remoteFile(for url: URL) -> TetherRemoteFile {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? Int64) ?? 0
        lock.lock(); urlsByID[url.path] = url; lock.unlock()
        return TetherRemoteFile(
            id: url.path, name: url.lastPathComponent, size: size, captureDate: nil,
            download: { staging in try FileManager.default.copyItem(at: url, to: staging) }
        )
    }
}

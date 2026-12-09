import Foundation
@preconcurrency import ImageCaptureCore

/// Tether to a camera over USB through ImageCaptureCore.
///
/// UNVERIFIED ON HARDWARE. This was written from Apple's headers and documentation on a machine with no camera attached: it compiles, but
/// nothing in it has ever talked to a real device. What is assumed, and must be checked with a camera before anyone relies on it:
///  - `ICDeviceBrowser` finds the camera in this app's sandbox (a USB entitlement may be needed; `com.apple.security.device.usb` was added
///    to `PhotoApp.entitlements` as a GUESS, never tested with and without);
///  - after the session opens, `cameraDevice(_:didAdd:)` first lists the camera's EXISTING files (the baseline, ignored here) and, once
///    `deviceDidBecomeReady(withCompleteContentCatalog:)` has fired, reports each NEWLY captured file (the live-capture event);
///  - `requestDownloadFile` with a downloads directory and a save-as name writes exactly that file, and its completion fires once;
///  - many cameras must be in a PTP / "PC" USB mode, and a camera that Photos or the Image Capture app has already claimed may not open.
///
/// The camera is only ever READ. No call that deletes, formats or writes to the device is referenced (a test pins that the deletion API names
/// and the "delete after download" option do not appear in this file), and the download option that would overwrite a file is never set.
final class CameraTetherSource: NSObject, TetherSource, ICDeviceBrowserDelegate, ICCameraDeviceDelegate, ICCameraDeviceDownloadDelegate,
                                @unchecked Sendable {
    private let lock = NSLock()
    private var browser: ICDeviceBrowser?
    private var camera: ICCameraDevice?
    private var onEvent: (@Sendable (TetherEvent) -> Void)?
    /// False until the camera says its content catalog is complete; items added before that are the baseline.
    private var catalogComplete = false
    private var knownItemKeys: Set<String> = []
    /// In-flight downloads (continuations) and where each is being written. Entries outlive `stop()` so a download the camera finishes
    /// late can still be cleaned up (`PendingDownloads`).
    private let downloads = PendingDownloads()
    private var stopped = false

    // MARK: TetherSource

    /// ICDeviceBrowser delivers its callbacks through the run loop of the thread it was created on, so it is created and started on the MAIN
    /// actor (a cooperative-pool thread has no run loop). UNVERIFIED ON HARDWARE: this threading was reasoned from the documentation.
    func start(onEvent: @escaping @Sendable (TetherEvent) -> Void) async -> TetherStartResult {
        await MainActor.run { startSync(onEvent) }
    }

    private func startSync(_ onEvent: @escaping @Sendable (TetherEvent) -> Void) -> TetherStartResult {
        lock.lock()
        self.onEvent = onEvent
        stopped = false
        lock.unlock()
        downloads.reset()
        let browser = ICDeviceBrowser()
        browser.delegate = self
        // Cameras attached directly (USB), not network devices.
        let mask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        if let combined = ICDeviceTypeMask(rawValue: mask) { browser.browsedDeviceTypeMask = combined }
        lock.lock(); self.browser = browser; lock.unlock()
        browser.start()
        return .started
    }

    func stop() {
        lock.lock()
        stopped = true
        let browser = self.browser
        let camera = self.camera
        self.browser = nil
        self.camera = nil
        self.onEvent = nil
        lock.unlock()
        let waiting = downloads.stopAll()
        // UNVERIFIED ON HARDWARE: asks the camera to abandon a download in flight (cancelDownload is documented as "if supported"). The staged
        // file's entry is KEPT: if the camera ignores this and finishes writing later, `didDownloadFile` removes the orphan.
        if !waiting.isEmpty { camera?.cancelDownload() }
        browser?.stop()
        camera?.delegate = nil
        camera?.requestCloseSession()
        for continuation in waiting { continuation.resume(throwing: CameraTetherError.stopped) }
    }

    private func emit(_ event: TetherEvent) {
        lock.lock(); let handler = onEvent; lock.unlock()
        handler?(event)
    }

    // MARK: ICDeviceBrowserDelegate

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let device = device as? ICCameraDevice else { return }
        lock.lock()
        let alreadyHaveOne = camera != nil
        if !alreadyHaveOne { camera = device }
        lock.unlock()
        // One camera per session: the first one found.
        guard !alreadyHaveOne else { return }
        device.delegate = self
        device.requestOpenSession()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        lock.lock(); let isOurs = camera === device; lock.unlock()
        if isOurs { cameraWentAway("The camera was disconnected.") }
    }

    // MARK: ICDeviceDelegate

    func didRemove(_ device: ICDevice) {
        cameraWentAway("The camera was disconnected.")
    }

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error {
            cameraWentAway("The camera could not be opened: \(error.localizedDescription)")
            return
        }
        emit(.device(device.name ?? "Camera"))
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        lock.lock(); let wasStopped = stopped; lock.unlock()
        if !wasStopped { cameraWentAway("The camera's session closed.") }
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        lock.lock(); catalogComplete = true; lock.unlock()
    }

    private func cameraWentAway(_ reason: String) {
        lock.lock()
        let had = camera != nil
        camera = nil
        catalogComplete = false
        lock.unlock()
        if had { emit(.device(nil)); emit(.ended(reason)) }
    }

    // MARK: ICCameraDeviceDelegate

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        lock.lock()
        let live = catalogComplete
        lock.unlock()
        for case let file as ICCameraFile in items {
            let key = Self.key(for: file)
            lock.lock()
            let isNew = knownItemKeys.insert(key).inserted
            lock.unlock()
            // Before the catalog is complete these are files already on the card: the baseline, never downloaded.
            guard live, isNew, let name = file.name, TetherIngest.isPhotoName(name) else { continue }
            emit(.newFile(remoteFile(file, name: name, camera: camera)))
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didCompleteDeleteFilesWithError error: Error?) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}

    private static func key(for file: ICCameraFile) -> String {
        "\(file.name ?? "")|\(file.fileSize)|\(file.creationDate?.timeIntervalSince1970 ?? 0)"
    }

    // MARK: Download

    private func remoteFile(_ file: ICCameraFile, name: String, camera: ICCameraDevice) -> TetherRemoteFile {
        TetherRemoteFile(
            id: Self.key(for: file), name: name, size: Int64(file.fileSize), captureDate: file.creationDate,
            download: { [weak self] staging in
                guard let self else { throw CameraTetherError.stopped }
                try await self.download(file, from: camera, to: staging)
            }
        )
    }

    /// Asks the camera for `file`, saved as `staging` (directory + name given separately: ImageCaptureCore takes both). Never overwrites.
    private func download(_ file: ICCameraFile, from camera: ICCameraDevice, to staging: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // The stopped check and the registration are ONE critical section inside `PendingDownloads`: a Stop that lands in between can
            // never leave a registered continuation nobody resumes. A Stop that lands after the registration but before the request is
            // sent still reaches a closing session (UNVERIFIED on hardware); the kept staging entry lets `complete` remove a file the
            // camera writes late.
            guard downloads.begin(ObjectIdentifier(file), staging: staging, continuation: continuation) else {
                continuation.resume(throwing: CameraTetherError.stopped)
                return
            }
            let options: [ICDownloadOption: Any] = [
                .downloadsDirectoryURL: staging.deletingLastPathComponent(),
                .saveAsFilename: staging.lastPathComponent,
                .overwrite: false,
            ]
            camera.requestDownloadFile(
                file, options: options, downloadDelegate: self,
                didDownloadSelector: #selector(didDownloadFile(_:error:options:contextInfo:)), contextInfo: nil
            )
        }
    }

    @objc func didDownloadFile(_ file: ICCameraFile, error: Error?, options: [String: Any], contextInfo: UnsafeMutableRawPointer?) {
        let continuation = downloads.complete(ObjectIdentifier(file))
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }

    func didReceiveDownloadProgress(for file: ICCameraFile, downloadedBytes: off_t, maxBytes: off_t) {}
}

/// The bookkeeping of downloads in flight. `stopAll` hands back the waiting continuations but KEEPS each download's staging entry until the
/// camera reports that download finished: `complete` then removes the staged file when nobody is waiting any more (the session was stopped and
/// the camera ignored the cancel and wrote the file anyway), so a late write never stays in the destination as a hidden temp file.
final class PendingDownloads: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [ObjectIdentifier: CheckedContinuation<Void, Error>] = [:]
    private var stagingByKey: [ObjectIdentifier: URL] = [:]
    private var isStopped = false

    /// A new session: downloads may be registered again.
    func reset() { lock.withLock { isStopped = false } }

    func hasEntry(_ key: ObjectIdentifier) -> Bool { lock.withLock { stagingByKey[key] != nil } }

    /// Registers a download; false (nothing registered) when the session has been stopped, so the caller must not send the request.
    func begin(_ key: ObjectIdentifier, staging: URL, continuation: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if isStopped { return false }
        continuations[key] = continuation
        stagingByKey[key] = staging
        return true
    }

    /// The continuations to resume with the stop error; staging entries stay.
    func stopAll() -> [CheckedContinuation<Void, Error>] {
        lock.lock(); defer { lock.unlock() }
        isStopped = true
        let waiting = Array(continuations.values)
        continuations = [:]
        return waiting
    }

    /// The download finished (or failed). Returns the waiting continuation, if any; with none, removes the orphaned staged file.
    func complete(_ key: ObjectIdentifier) -> CheckedContinuation<Void, Error>? {
        lock.lock()
        let continuation = continuations.removeValue(forKey: key)
        let staged = stagingByKey.removeValue(forKey: key)
        lock.unlock()
        if continuation == nil, let staged { try? FileManager.default.removeItem(at: staged) }
        return continuation
    }
}

enum CameraTetherError: LocalizedError, Equatable {
    case stopped
    var errorDescription: String? { "The tether session was stopped." }
}

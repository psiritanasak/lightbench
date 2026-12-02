import Foundation

/// Whether a photo's ORIGINAL file can be read right now. Smart Previews (offline editing) and every engine that would write
/// something made from the original (Export, Enhance, Merge) decide from this; a result is a snapshot, never a promise.
enum OriginalAvailability: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// The path is on a volume that is not mounted (`/Volumes/<name>` is absent).
        case volumeOffline
        /// The volume answers but the file is not there (moved, renamed or deleted).
        case fileMissing
        /// The file system did not answer in time (a dead network mount): treated as offline, never waited for.
        case timedOut
        /// The file is there but this process may not read it.
        case notReadable
    }

    case reachable
    case unreachable(Reason)

    var isReachable: Bool { self == .reachable }

    /// True for the two answers that mean "the drive is not there": the only ones a Smart Preview may stand in for.
    var isDriveOffline: Bool {
        switch self {
        case .unreachable(.volumeOffline), .unreachable(.timedOut): return true
        case .reachable, .unreachable(.fileMissing), .unreachable(.notReadable): return false
        }
    }

    /// One sentence a refusal or a status line can show. `name` is the photo's file name.
    func message(forFileNamed name: String) -> String {
        switch self {
        case .reachable: return "\"\(name)\" is available."
        case .unreachable(.volumeOffline): return "\"\(name)\" is offline: the drive it is stored on is not connected."
        case .unreachable(.fileMissing): return "\"\(name)\" is not at its recorded location any more."
        case .unreachable(.timedOut): return "\"\(name)\" could not be reached: its drive did not respond."
        case .unreachable(.notReadable): return "\"\(name)\" cannot be read: this app does not have access to it."
        }
    }
}

/// The off-main probe. Injected everywhere so tests (and a UI that already knows a volume is gone) never touch a real mount.
protocol OriginalAvailabilityProbe: Sendable {
    func availability(ofFileAtPath path: String) async -> OriginalAvailability
    /// The same question with a caller-chosen patience (the retry after a first `.timedOut`). Defaults to the plain call.
    func availability(ofFileAtPath path: String, timeout: TimeInterval) async -> OriginalAvailability
}

extension OriginalAvailabilityProbe {
    func availability(ofFileAtPath path: String, timeout: TimeInterval) async -> OriginalAvailability {
        await availability(ofFileAtPath: path)
    }
}

/// Which probe-throttling bucket a path belongs to, decided from the kernel's mount table WITHOUT touching the path's own file
/// system (no stat, no symlink resolution: a probe's whole point is not to wait on a dead mount).
///
/// Only the startup volume is exempt from the per-volume limit: the longest-prefix mount for the path (case-insensitive, as the
/// default macOS volume is) is "/" or "/System/Volumes/Data" AND it is a local file system (MNT_LOCAL), AND the path does not begin
/// with a directory macOS uses for external or automounted storage (`/Volumes`, `/Network`, `/net`, `/home`), which can be reached
/// through the startup volume's own tree. Everything else (an external disk, a network mount, an unknown path, an empty table) is
/// throttled under its mount point, or under its first directory when the mount is the startup volume itself.
/// Limit: a symlink whose NAME looks internal but points into /Volumes is classified by its name (resolving it would touch the
/// file system); it is treated as internal and not throttled.
enum ProbeVolume {
    struct Mount: Equatable { var mountPoint: String; var isLocal: Bool }

    struct Classification: Equatable {
        var key: String
        var isExempt: Bool
    }

    static let externalRoots: Set<String> = ["volumes", "network", "net", "home"]
    static let exemptMountPoints: Set<String> = ["/", "/System/Volumes/Data"]

    /// The kernel's current mount table: a snapshot from `getmntinfo_r_np` (the caller owns and frees the buffer, so concurrent probes
    /// never share libc's static one; MNT_NOWAIT does not touch the mounted file systems).
    static func currentMounts() -> [Mount] {
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        defer { if let table { free(table) } }
        guard count > 0, let table else { return [] }
        return (0..<Int(count)).map { index in
            let entry = table[index]
            let point = withUnsafePointer(to: entry.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            return Mount(mountPoint: point, isLocal: entry.f_flags & UInt32(MNT_LOCAL) != 0)
        }
    }

    static func classify(path: String, mounts: [Mount] = currentMounts()) -> Classification {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let lowered = path.lowercased()
        var best: Mount?
        for mount in mounts {
            let point = mount.mountPoint.lowercased()
            let matches = point == "/" || lowered == point || lowered.hasPrefix(point + "/")
            if matches, best == nil || point.count > (best?.mountPoint.count ?? 0) { best = mount }
        }
        let first = components.first?.lowercased() ?? ""
        if let best, exemptMountPoints.contains(best.mountPoint), best.isLocal, !externalRoots.contains(first) {
            return Classification(key: "/", isExempt: true)
        }
        if let best, !exemptMountPoints.contains(best.mountPoint) { return Classification(key: best.mountPoint.lowercased(), isExempt: false) }
        if components.count > 1, first == "volumes" { return Classification(key: "/volumes/" + components[1].lowercased(), isExempt: false) }
        return Classification(key: "/" + first, isExempt: false)
    }
}

/// Tracks the blocking probes currently running per volume, so a dead mount can only ever pin a few threads.
final class AvailabilityProbeTracker: @unchecked Sendable {
    static let shared = AvailabilityProbeTracker()

    private let lock = NSLock()
    private var running: [String: Int] = [:]

    /// True (and counted) if fewer than `limit` probes are running for `volume`.
    func tryBegin(volume: String, limit: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let count = running[volume, default: 0]
        guard count < limit else { return false }
        running[volume] = count + 1
        return true
    }

    func end(volume: String) {
        lock.lock()
        defer { lock.unlock() }
        let count = running[volume, default: 0] - 1
        if count <= 0 { running[volume] = nil } else { running[volume] = count }
    }
}

/// Asks the file system for a file's state without ever making the CALLER wait on a dead mount.
///
/// What is true: the blocking `stat` calls run on dedicated threads (not the Dispatch global pool and not the Swift
/// concurrency pool), and the timeout is a `Task.sleep`, which holds no thread, so it fires whatever the probes are doing. A probe
/// that hangs on a dead network mount pins ITS OWN thread until the operating system call returns (possibly never). To keep that
/// bounded, at most `perVolumeLimit` probes run per volume root at once; while that many are stuck, further calls for that volume
/// answer `.unreachable(.timedOut)` immediately without starting a thread. The local startup volume (decided from the kernel mount
/// table, `ProbeVolume`) is not limited; every other mount, including network mounts and automounts under the startup volume, is. After a stuck call returns, its slot frees.
struct FileSystemOriginalAvailabilityProbe: OriginalAvailabilityProbe {
    /// A by-eye convention: long enough for a sleeping disk to spin up, short enough that a batch does not stall.
    var timeout: TimeInterval
    /// A by-eye cap on concurrent blocking probes per volume.
    var perVolumeLimit: Int
    var tracker: AvailabilityProbeTracker
    /// The mount table used to classify a path (injected by tests).
    var mountTable: @Sendable () -> [ProbeVolume.Mount] = { ProbeVolume.currentMounts() }
    /// The blocking classification (injected by tests; may hang).
    var blockingProbe: @Sendable (String) -> OriginalAvailability

    init(
        timeout: TimeInterval = 2.0, perVolumeLimit: Int = 4, tracker: AvailabilityProbeTracker = .shared,
        blockingProbe: @escaping @Sendable (String) -> OriginalAvailability = { FileSystemOriginalAvailabilityProbe.probeNow($0) }
    ) {
        self.timeout = timeout
        self.perVolumeLimit = perVolumeLimit
        self.tracker = tracker
        self.blockingProbe = blockingProbe
    }

    /// The volume root a path lives on for throttling: `/Volumes/<name>`, else the startup volume `/`.
    static func volumeKey(forPath path: String) -> String {
        let components = URL(fileURLWithPath: path).pathComponents
        if components.count > 2, components[1] == "Volumes" { return "/Volumes/" + components[2] }
        return "/"
    }

    func availability(ofFileAtPath path: String) async -> OriginalAvailability {
        await availability(ofFileAtPath: path, timeout: timeout)
    }

    func availability(ofFileAtPath path: String, timeout: TimeInterval) async -> OriginalAvailability {
        let classification = ProbeVolume.classify(path: path, mounts: mountTable())
        let volume = classification.key
        // Only the local startup volume is never throttled (see `ProbeVolume`): a saturated answer there would put a reachable photo on
        // its Smart Preview. Every other mount is counted, including network and automounted paths that sit under the startup volume.
        let counted = !classification.isExempt
        guard !counted || tracker.tryBegin(volume: volume, limit: perVolumeLimit) else { return .unreachable(.timedOut) }
        let tracker = self.tracker
        let probe = self.blockingProbe
        return await withCheckedContinuation { continuation in
            let once = OnceResumer(continuation)
            let thread = Thread {
                let answer = probe(path)
                if counted { tracker.end(volume: volume) }
                once.resume(answer)
            }
            thread.name = "PhotoApp.availability-probe"
            thread.qualityOfService = .utility
            thread.start()
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                once.resume(.unreachable(.timedOut))
            }
        }
    }

    /// Synchronous classification (may block on a dead mount: call it only from a background queue).
    static func probeNow(_ path: String, fileManager: FileManager = .default) -> OriginalAvailability {
        let components = URL(fileURLWithPath: path).pathComponents
        if components.count > 2, components[1] == "Volumes" {
            let volume = "/Volumes/" + components[2]
            if !fileManager.fileExists(atPath: volume) { return .unreachable(.volumeOffline) }
        }
        guard fileManager.fileExists(atPath: path) else { return .unreachable(.fileMissing) }
        guard fileManager.isReadableFile(atPath: path) else { return .unreachable(.notReadable) }
        return .reachable
    }

    /// Resumes a continuation exactly once whichever of the two racing paths finishes first.
    private final class OnceResumer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<OriginalAvailability, Never>?

        init(_ continuation: CheckedContinuation<OriginalAvailability, Never>) { self.continuation = continuation }

        func resume(_ value: OriginalAvailability) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }
}

/// A probe with fixed answers, for tests and for callers that already know.
struct FixedOriginalAvailabilityProbe: OriginalAvailabilityProbe {
    var answer: OriginalAvailability
    var perPath: [String: OriginalAvailability] = [:]

    func availability(ofFileAtPath path: String) async -> OriginalAvailability { perPath[path] ?? answer }
}

/// A refusal from an engine that would write something made from the original.
struct OriginalOfflineError: LocalizedError, Equatable {
    let name: String
    let availability: OriginalAvailability

    var errorDescription: String? {
        availability.message(forFileNamed: name) + " Nothing was written. Reconnect it to export, enhance or merge it (a Smart Preview is never exported)."
    }
}

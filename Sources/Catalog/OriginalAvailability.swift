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
}

/// Asks the file system on a background queue and gives up after `timeout`: a call that hangs on a dead mount ties up one
/// background thread (it cannot be cancelled) but never the caller, which gets `.unreachable(.timedOut)`.
struct FileSystemOriginalAvailabilityProbe: OriginalAvailabilityProbe {
    /// A by-eye convention: long enough for a sleeping disk to spin up, short enough that a batch does not stall.
    var timeout: TimeInterval = 2.0

    func availability(ofFileAtPath path: String) async -> OriginalAvailability {
        let timeout = self.timeout
        return await withCheckedContinuation { continuation in
            let once = OnceResumer(continuation)
            DispatchQueue.global(qos: .utility).async { once.resume(Self.probeNow(path)) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { once.resume(.unreachable(.timedOut)) }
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

    /// Resumes a continuation exactly once whichever of the two racing blocks finishes first.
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

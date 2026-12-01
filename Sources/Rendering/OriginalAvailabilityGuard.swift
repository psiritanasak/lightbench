import Foundation

/// The gate in front of every engine that would write a file MADE FROM an original (Export, Enhance, HDR / panorama Merge).
/// A photo whose drive is not connected (or does not answer) is refused with `OriginalOfflineError` before anything is decoded
/// or written; a Smart Preview is never exported in its place. It runs BEFORE the `SourceIntegrity` check, which would otherwise
/// read an unreachable file.
///
/// Only `.volumeOffline` and `.timedOut` are refused here. A file that is missing on a mounted volume, or present but
/// unreadable, still reaches the engine's own existing refusal (`unreadableSource`, whose tests and wording predate this gate),
/// so the user still sees a refusal and nothing is written.
enum OriginalAvailabilityGuard {
    static func isOffline(_ availability: OriginalAvailability) -> Bool {
        switch availability {
        case .unreachable(.volumeOffline), .unreachable(.timedOut): return true
        case .reachable, .unreachable(.fileMissing), .unreachable(.notReadable): return false
        }
    }

    /// Async form for the async engines (the probe runs off the calling thread and gives up after its own timeout).
    static func require(path: String, probe: any OriginalAvailabilityProbe) async throws {
        let availability = await probe.availability(ofFileAtPath: path)
        if isOffline(availability) { throw OriginalOfflineError(name: URL(fileURLWithPath: path).lastPathComponent, availability: availability) }
    }

    /// Synchronous form for `PhotoExporter.exportOriginal` (a synchronous copy that already does file-system I/O on a background
    /// task). `check` is injectable for tests.
    static func requireNow(
        path: String, check: (String) -> OriginalAvailability = { FileSystemOriginalAvailabilityProbe.probeNow($0) }
    ) throws {
        let availability = check(path)
        if isOffline(availability) { throw OriginalOfflineError(name: URL(fileURLWithPath: path).lastPathComponent, availability: availability) }
    }
}

import Foundation

/// The gate in front of every engine that would write a file MADE FROM an original (Export, Enhance, HDR / panorama Merge).
/// A photo whose drive is not connected (or does not answer) is refused with `OriginalOfflineError` before anything is decoded
/// or written; a Smart Preview is never exported in its place. It runs BEFORE the `SourceIntegrity` check, which would otherwise
/// read an unreachable file.
///
/// Only `.volumeOffline` and `.timedOut` are refused here. A file that is missing on a mounted volume, or present but
/// unreadable, still reaches the engine's own existing refusal (`unreadableSource`, whose tests and wording predate this gate),
/// so the user still sees a refusal and nothing is written.
///
/// A first `.timedOut` is NOT final: a spun-down external drive can take longer than the probe's own short timeout to wake. The
/// check is retried once with `retryTimeout` before refusing. (When the probe has already `perVolumeLimit` stuck calls for a
/// volume it answers `.timedOut` at once; that only happens after earlier probes were stuck, and the retry then answers the same.)
/// Every caller that decides "offline" for editing (the `EditorSource` caller) should use `resolve` so it gets the same patience.
enum OriginalAvailabilityGuard {
    /// By-eye: long enough for a sleeping USB disk to spin up, short enough that a truly dead mount refuses within seconds.
    static let retryTimeout: TimeInterval = 10

    static func isOffline(_ availability: OriginalAvailability) -> Bool {
        availability.isDriveOffline
    }

    /// The availability of `path`, retrying a first `.timedOut` once with the longer timeout.
    static func resolve(path: String, probe: any OriginalAvailabilityProbe, retryTimeout: TimeInterval = OriginalAvailabilityGuard.retryTimeout) async -> OriginalAvailability {
        let first = await probe.availability(ofFileAtPath: path)
        guard first == .unreachable(.timedOut) else { return first }
        return await probe.availability(ofFileAtPath: path, timeout: retryTimeout)
    }

    /// Async form for the async engines (the probe runs off the calling thread and gives up after its own timeouts).
    static func require(
        path: String, probe: any OriginalAvailabilityProbe, retryTimeout: TimeInterval = OriginalAvailabilityGuard.retryTimeout
    ) async throws {
        let availability = await resolve(path: path, probe: probe, retryTimeout: retryTimeout)
        if isOffline(availability) { throw OriginalOfflineError(name: URL(fileURLWithPath: path).lastPathComponent, availability: availability) }
    }
}

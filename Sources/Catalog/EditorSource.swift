import Foundation

/// Where the Editor should get a photo's pixels from. Pure; the caller supplies the facts (the availability snapshot comes
/// from an off-main `OriginalAvailabilityProbe`, `previewFileIntact` from `SmartPreviewStore`).
///
/// Caller contract: obtain the availability with `OriginalAvailabilityGuard.resolve(path:probe:)`, not a single bare probe call.
/// A first `.timedOut` (a spun-down external drive) is retried once with a longer timeout there; passing the raw first answer
/// would put a photo on its Smart Preview just because its drive was slow to wake.
enum EditorSource: Equatable, Sendable {
    /// Open the real file (the original is reachable).
    case original
    /// The original is offline: edit against this cached preview. Edits go to the pending spool, not the sidecar.
    case smartPreview(SmartPreviewRecord)
    /// Nothing to show: say why.
    case unavailable(message: String)

    /// Rules, in order:
    /// 1. original reachable -> `.original` (a preview is never preferred over a reachable original);
    /// 2. the drive is offline (`.volumeOffline` / `.timedOut` only) and a preview row of the CURRENT format whose file is intact -> `.smartPreview`;
    /// 3. otherwise `.unavailable`, with the reason (file missing or unreadable on a present drive / no preview / old format /
    ///    damaged file).
    static func resolve(
        photo: Photo, preview: SmartPreviewRecord?, previewFileIntact: Bool, availability: OriginalAvailability
    ) -> EditorSource {
        if availability.isReachable { return .original }
        let base = availability.message(forFileNamed: photo.filename)
        // A Smart Preview stands in only for an absent DRIVE. A file that is missing on a mounted drive, or unreadable, is a
        // different problem (locate / permissions) and editing a preview would hide it.
        guard availability.isDriveOffline else {
            return .unavailable(message: base + " Locate the file or fix its access to edit it.")
        }
        guard let preview else {
            return .unavailable(message: base + " It has no Smart Preview, so it cannot be edited until it is reconnected.")
        }
        guard preview.isCurrentFormat else {
            return .unavailable(message: base + " Its Smart Preview is from an older version of the app and cannot be used.")
        }
        guard previewFileIntact else {
            return .unavailable(message: base + " Its Smart Preview file is missing or damaged.")
        }
        return .smartPreview(preview)
    }
}

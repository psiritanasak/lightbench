import Foundation

/// The pure decision of the offline-edit reconcile state machine: given the facts of one spooled edit set, what may happen to its
/// sidecar. No I/O, no clock; `PendingEditFlusher` gathers the facts and carries the decision out.
///
/// Safety model (the D28 / D81 rule applied to the spool): a sidecar this app did not load or write is never overwritten. The
/// spool records `baseSidecarFingerprint`, the fingerprint of the sidecar the offline edits started from, which is exactly the
/// proof "this app loaded that file". The flush writes only when the file on disk is still that file (or still absent when it
/// was absent). Anything else is a CONFLICT: both sides are kept and the user decides. There is no merge.
enum PendingEditReconcile {
    /// What the flusher can see right now.
    struct Facts: Equatable, Sendable {
        /// The original photo file is reachable (the volume is back).
        var originalAvailable: Bool
        /// A security scope for the sidecar's folder is open (obtained WITHOUT prompting).
        var folderAccessGranted: Bool
        var disk: PendingEditFingerprint.Disk
        /// `pending_edit.baseSidecarFingerprint`.
        var base: String?
        /// The spooled payload decodes as an edit file.
        var payloadValid: Bool
        /// `PendingEditFingerprint.of(payload bytes)`.
        var payloadFingerprint: String
    }

    enum ConflictReason: String, Equatable, Sendable {
        /// The sidecar changed since the offline edits started (another machine, another app, an older restore).
        case diskChanged
        /// A sidecar existed when the offline edits started and is gone now.
        case diskRemoved
        /// A sidecar exists but is not a readable edit file.
        case diskUnreadable
        /// This app never recorded what the sidecar was, and one exists now: it cannot prove it loaded it.
        case baseUnknown

        var message: String {
            switch self {
            case .diskChanged: return "The edit file on disk changed while this photo was offline."
            case .diskRemoved: return "The edit file on disk was removed while this photo was offline."
            case .diskUnreadable: return "The edit file on disk cannot be read."
            case .baseUnknown: return "An edit file exists on disk that this app did not load before the offline edits."
            }
        }
    }

    enum Decision: Equatable, Sendable {
        /// Do nothing yet (the original is still offline): status stays `.queued`.
        case waitForOriginal
        /// The original is back but there is no folder permission: status `.needsReconnect`, edits stay queued.
        case needsReconnect
        /// Write the spooled bytes over the sidecar (safe), then drop the spool entry.
        case write
        /// The sidecar on disk already holds exactly the spooled bytes (an earlier flush finished writing but not cleaning up):
        /// drop the spool entry WITHOUT writing again.
        case alreadyApplied
        case conflict(ConflictReason)
        /// The spooled payload itself is unusable; kept, flagged `.failed`.
        case damaged
    }

    static func decide(_ facts: Facts) -> Decision {
        guard facts.payloadValid else { return .damaged }
        guard facts.originalAvailable else { return .waitForOriginal }
        guard facts.folderAccessGranted else { return .needsReconnect }
        // Exactly-once: the file already is the payload.
        if case .present(let fingerprint) = facts.disk, fingerprint == facts.payloadFingerprint { return .alreadyApplied }
        switch facts.disk {
        case .undecodable:
            return .conflict(.diskUnreadable)
        case .missing:
            guard let base = facts.base else { return .write } // nothing exists, so nothing can be overwritten
            return base == PendingEditFingerprint.none ? .write : .conflict(.diskRemoved)
        case .present(let fingerprint):
            guard let base = facts.base else { return .conflict(.baseUnknown) }
            return base == fingerprint ? .write : .conflict(.diskChanged)
        }
    }

    /// The user's answer to a conflict.
    enum Resolution: Equatable, Sendable {
        /// Overwrite the disk sidecar with the offline edits (the disk's bytes are first copied into the spool's Conflicts folder).
        case keepOffline
        /// Discard the offline edits; the disk sidecar stays as it is.
        case keepDisk
    }
}

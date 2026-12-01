import CryptoKit
import Foundation
import GRDB

/// Where an offline edit stands (`pending_edit.status`).
enum PendingEditStatus: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    /// Waiting: the original (or its folder) is not reachable yet, or a flush has not run.
    case queued
    /// The original is back but this app has no usable folder permission for the sidecar's folder (and a background pass
    /// never asks): the user has to reconnect the folder.
    case needsReconnect
    /// The sidecar on disk is not what the offline edits started from: BOTH are kept until the user chooses.
    case conflict
    /// The write was attempted and failed (or the spooled edit is damaged); kept, retried by the next pass.
    case failed
}

/// One spooled edit set (`Migration021SmartPreviews`'s `pending_edit` row). The JSON itself is the file `payloadFile` in the spool
/// folder; this row says whose it is, what it was based on and where it stands.
struct PendingEdit: Codable, Equatable, Sendable {
    /// `Photo.editKey`: the path of a master, path + version key of a virtual copy.
    var editKey: String
    var photoId: Int64?
    var payloadFile: String
    /// `PendingEditFingerprint` of the sidecar on disk when the offline editing began (`PendingEditFingerprint.none` = there was
    /// none); nil = never known.
    var baseSidecarFingerprint: String?
    var updatedAt: Date
    var status: PendingEditStatus = .queued
    var statusDetail: String?
}

extension PendingEdit: FetchableRecord, PersistableRecord, TableRecord {
    static let databaseTableName = "pending_edit"
}

/// Fingerprints of sidecar bytes. Whole-file SHA-256 (a sidecar is small, unlike a photo), so "unchanged" is exact.
enum PendingEditFingerprint {
    /// The fingerprint of "there is no sidecar".
    static let none = "none"
    /// The fingerprint recorded for a sidecar that exists but could not be read.
    static let unreadable = "unreadable"

    static func of(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// What a sidecar's bytes look like on disk right now.
    enum Disk: Equatable, Sendable {
        case missing
        /// Exists but cannot be read or does not decode as an edit file (never overwritten without the user's say).
        case undecodable(fingerprint: String)
        case present(fingerprint: String)

        var fingerprint: String {
            switch self {
            case .missing: return PendingEditFingerprint.none
            case .undecodable(let value), .present(let value): return value
            }
        }
    }
}

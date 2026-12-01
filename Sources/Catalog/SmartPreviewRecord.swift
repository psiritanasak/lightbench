import CryptoKit
import Foundation
import GRDB

/// What kind of preview file is built. Only `.standard` is built in this version; `.highQuality` is a reserved case (a larger
/// long edge) so a later option does not need a format change.
enum SmartPreviewQuality: String, Codable, Sendable, CaseIterable {
    case standard
    case highQuality

    /// By-eye convention (user decision 2026-12-01): 2560 px long edge, 3840 reserved for the larger option.
    var longEdge: Int {
        switch self {
        case .standard: return 2560
        case .highQuality: return 3840
        }
    }

    /// HEIC lossy quality, a by-eye convention (user decision: about 0.85).
    var compressionQuality: Double { 0.85 }
}

/// The cached-preview description of one photograph (`Migration021SmartPreviews`). The preview FILE lives under
/// Application Support (`SmartPreviewStore`); this row says which file, how it was made and what it was made from.
struct SmartPreviewRecord: Codable, Equatable, Sendable {
    var photoId: Int64
    var cacheKey: String
    /// The ORIGINAL file's size and modification time when the preview was built.
    var fileSize: Int64
    var mtime: Double
    var pixelWidth: Int
    var pixelHeight: Int
    var longEdge: Int
    var formatVersion: Int
    /// A RAW's Core Image decoder version at build time; `SmartPreviewBuilder.nonRawDecoderTag` for anything else.
    var decoderVersion: String
    var colorSpace: String
    /// Size of the preview file in bytes.
    var bytes: Int64
    /// True when the file's pixels are already turned upright (no orientation tag is applied again when it is shown).
    var orientationBaked: Bool = true
    var builtAt: Date

    /// Bumped when anything about how a preview is made changes (resolution, format, colour handling): every older preview
    /// then has a different cache key and is rebuilt.
    static let currentFormatVersion = 1

    /// The id a photo's preview row is stored under: its master's id for a virtual copy (copies share the file, so one preview).
    static func ownerID(of photo: Photo) -> Int64? { photo.masterId ?? photo.id }

    /// SHA-256 over path | size | mtime | format version | decoder version, lowercase hex. Never a hash of the file's bytes
    /// (a RAW card is read once, by the decoder). The mtime is rounded to whole milliseconds so a round trip through a database
    /// or another API cannot change the key.
    static func cacheKey(path: String, fileSize: Int64, mtime: Double, formatVersion: Int, decoderVersion: String) -> String {
        let milliseconds = Int64((mtime * 1000).rounded())
        let text = [path, String(fileSize), String(milliseconds), String(formatVersion), decoderVersion].joined(separator: "|")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// True while the original still looks as it did when this preview was built (a different size or mtime makes it stale).
    func matchesOriginal(fileSize currentSize: Int64, mtime currentMTime: Double) -> Bool {
        fileSize == currentSize && abs(mtime - currentMTime) < 0.001
    }

    /// Usable as a stand-in: made by this build's format. (Whether the file is still intact is the store's question.)
    var isCurrentFormat: Bool { formatVersion == Self.currentFormatVersion }
}

extension SmartPreviewRecord: FetchableRecord, PersistableRecord, TableRecord {
    static let databaseTableName = "smart_preview"
}

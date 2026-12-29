import Foundation

/// What "Recently Deleted" remembers about a photo that Move to Trash took out of the Library (table `deleted_photo`, Migration 018).
/// A SNAPSHOT of the rows, not a hidden photo row. Nothing here touches a file: restoring puts catalog rows back, never a file.
struct DeletedPhotoSnapshot: Codable, Equatable, Sendable {
    /// The JSON layout version stored next to the snapshot (`deleted_photo.schemaVersion`).
    static let currentSchemaVersion = 1

    struct CollectionRef: Codable, Equatable, Sendable {
        var id: Int64
        var name: String
        /// A folder-mirrored collection is also found again by its folder path (a re-import creates a NEW collection row for the same folder).
        var folderPath: String? = nil
    }

    /// A person a face pointed to: found again by id, else by name key (a merge or a delete between trashing and restoring).
    struct PersonRef: Codable, Equatable, Sendable {
        var id: Int64
        var nameKey: String?
    }

    /// One detected face with the person it was assigned to and the people it was told it is NOT.
    struct FaceRef: Codable, Equatable, Sendable {
        var face: Face
        var person: PersonRef?
        var excludedPeople: [PersonRef] = []
    }

    /// One photo row (the master, or a virtual copy) with the things that hang off it by name.
    struct Row: Codable, Equatable, Sendable {
        var photo: Photo
        /// Keyword NAMES (the keyword rows are shared and are re-found or re-created by name).
        var keywords: [String]
        var collections: [CollectionRef]
        /// Its faces and its "scanned for faces" record. nil in a snapshot written before this existed (nothing is restored then, and
        /// the scanner simply finds the faces again).
        var faces: [FaceRef]? = nil
        var faceScan: FaceScanRecord? = nil

        // The `Face` / `FaceScanRecord` types are decoded as they are: a NEW non-optional field on either would make every stored
        // snapshot that has faces undecodable at RESTORE time (the whole entry, photo included). The list skips faces, so it would not notice
        // the break: the entry would show as ready and Restore would answer "no longer in the list". Give such a field a
        // decodeIfPresent-based path here first.
        enum CodingKeys: String, CodingKey { case photo, keywords, collections, faces, faceScan }

        init(photo: Photo, keywords: [String], collections: [CollectionRef], faces: [FaceRef]? = nil, faceScan: FaceScanRecord? = nil) {
            self.photo = photo; self.keywords = keywords; self.collections = collections; self.faces = faces; self.faceScan = faceScan
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            photo = try c.decode(Photo.self, forKey: .photo)
            keywords = try c.decode([String].self, forKey: .keywords)
            collections = try c.decode([CollectionRef].self, forKey: .collections)
            // The LIST needs no faces (a restore re-reads the entry by id), and a face is ~10 KB of print + crop: skip them there.
            if decoder.userInfo[DeletedPhotoSnapshot.skipFacesKey] as? Bool == true { return }
            faces = try c.decodeIfPresent([FaceRef].self, forKey: .faces)
            faceScan = try c.decodeIfPresent(FaceScanRecord.self, forKey: .faceScan)
        }
    }

    /// Decoder `userInfo` flag: leave `Row.faces` / `faceScan` nil (the Recently Deleted list never shows them).
    static let skipFacesKey = CodingUserInfoKey(rawValue: "deletedPhotoSnapshot.skipFaces")! // swiftlint:disable:this force_unwrapping

    struct StackRef: Codable, Equatable, Sendable {
        var stackId: Int64
        var isManual: Bool
        var wasCover: Bool
        var addedManually: Bool
        /// Every member (master ids) of the stack when the photo left.
        var memberIDs: [Int64]
    }

    /// The master first, then its virtual copies; or a single virtual copy trashed on its own.
    var rows: [Row]
    /// The photograph's Library info (master only).
    var info: PhotoInfo?
    var stack: StackRef?
    /// The edit files (original paths) that went to the Trash together with the photo; empty/absent when none (or an older snapshot).
    var editFilePaths: [String]? = nil

    /// How a table that references `photo` is treated by Recently Deleted. EVERY table with a foreign key to `photo` must be listed
    /// (a test enumerates them with `PRAGMA foreign_key_list` and fails when one is missing), so a future table forces a decision.
    enum Handling: Sendable {
        /// Captured in the snapshot and put back by a restore.
        case snapshotted
        /// Not captured: the existing scanners rebuild it after a restore (fingerprints, metadata, faces).
        case rebuiltByScanners
        /// Not captured, on purpose (documented limit).
        case notRestored
    }

    static let foreignKeyHandling: [String: Handling] = [
        "photo": .snapshotted, // masterId: a master's copies travel inside its snapshot
        "collection_photo": .snapshotted,
        "photo_keyword": .snapshotted,
        "photo_info": .snapshotted,
        "photo_stack": .snapshotted, // coverPhotoId
        "photo_stack_member": .snapshotted,
        "photo_stack_exclusion": .notRestored, // an "unstack" memory; the photo simply may be auto-stacked again
        "photo_fingerprint": .rebuiltByScanners,
        "photo_metadata": .rebuiltByScanners,
        "face": .snapshotted, // with its person (id + name key) and its exclusions; a snapshot from before this has none and is rescanned
        "face_scan": .snapshotted, // so a restored photo is not scanned again unless its file or the revisions changed
        "smart_preview": .rebuiltByScanners // derived cache, rebuilt on demand; its file may remain until a cleanup
    ]

    var copyCount: Int { rows.first?.photo.isVirtualCopy == true ? 0 : max(rows.count - 1, 0) }
}

/// Why a Recently Deleted entry cannot be restored right now, judged from the catalog alone.
enum DeletedPhotoBlocker: Equatable, Sendable {
    /// Another master row already owns the original path.
    case pathInUse
    /// A virtual copy's master is no longer in the Library.
    case masterMissing
}

/// One entry of the Recently Deleted list.
struct DeletedPhotoEntry: Equatable, Identifiable, Sendable {
    let id: Int64
    let originalPath: String
    let trashedPath: String?
    let deletedAt: Date
    let snapshot: DeletedPhotoSnapshot
    let blocker: DeletedPhotoBlocker?

    var name: String { (originalPath as NSString).lastPathComponent }
    var folder: String { (originalPath as NSString).deletingLastPathComponent }
    /// Virtual copies that come back with the photo (0 for an entry that IS one copy).
    var copyCount: Int { snapshot.copyCount }
    var editFilePaths: [String] { snapshot.editFilePaths ?? [] }
    var isVirtualCopyEntry: Bool { snapshot.rows.first?.photo.isVirtualCopy == true }
}

/// What a restore did.
struct DeletedPhotoRestoreReport: Equatable, Sendable {
    var restoredCopies = 0
    /// Names of collections the photo was in that no longer exist (it is not put back into those).
    var missingCollections: [String] = []
    var stackRestored = false
    var facesRestored = 0
    /// Faces whose person no longer exists (not by id, not by name): put back unassigned and unconfirmed.
    var facesLeftUnassigned = 0
}

/// An entry whose snapshot cannot be read (a newer layout, or damaged JSON): listed so it can be removed, never restored.
struct UnreadableDeletedPhoto: Equatable, Identifiable, Sendable {
    let id: Int64
    let originalPath: String
    let deletedAt: Date
    var name: String { (originalPath as NSString).lastPathComponent }
}

enum DeletedPhotoRestoreOutcome: Equatable, Sendable {
    case restored(DeletedPhotoRestoreReport)
    case notFound
    /// The file is not at its original path (it may still be in the Trash).
    case fileMissing
    case pathInUse
    case masterMissing
    /// The photo file is back but an edit file that went to the Trash with it is not.
    case editFileMissing
    /// A photo row with one of the original ids exists already (should not happen: ids are never reused).
    case idInUse
}

/// What the sheet says about an entry.
enum RecentlyDeletedStatus: Equatable, Sendable {
    case ready, readyCopy, mayBeInTrash, pathInUse, masterMissing, editFileMissing

    static func of(blocker: DeletedPhotoBlocker?, fileExists: Bool, editFilesExist: Bool = true, isCopy: Bool = false) -> RecentlyDeletedStatus {
        switch blocker {
        case .pathInUse: return .pathInUse
        case .masterMissing: return .masterMissing
        case nil:
            guard fileExists else { return .mayBeInTrash }
            guard editFilesExist else { return .editFileMissing }
            return isCopy ? .readyCopy : .ready
        }
    }

    var canRestore: Bool { self == .ready || self == .readyCopy }

    var message: String {
        switch self {
        case .ready: return "File is back at its original location: ready to restore"
        case .readyCopy: return "The virtual copy's edit file is back: ready to restore"
        case .mayBeInTrash: return "May still be in the Trash — use Put Back in Finder first, together with its edit file and XMP sidecar"
        case .pathInUse: return "Original location is used by another catalogued photo"
        case .masterMissing: return "The photo this virtual copy belongs to is not in the Library"
        case .editFileMissing: return "The photo is back but its edit file is still in the Trash — Put Back the edit file too"
        }
    }
}

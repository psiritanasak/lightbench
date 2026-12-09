import Foundation

// MARK: - The source seam

/// A file a tether source reports as newly available. `download` copies it to `staging` (a file URL that does not exist yet, hidden, in the
/// destination folder) and throws on failure; it must only READ the source: nothing in the tether code deletes, moves or changes anything
/// on a camera or in the watched folder (a test pins that no delete API of ImageCaptureCore is referenced).
struct TetherRemoteFile: Sendable {
    /// Stable identity inside one session (a camera item's id, a folder path), used to report each file once.
    let id: String
    /// The name the camera / camera software gave it (`DSC_0001.NEF`). Its extension is kept; its base feeds `{name}`.
    let name: String
    /// Bytes the source says the file has; 0 = unknown (the ingest then only requires a non-empty file).
    let size: Int64
    /// When it was captured, if the source knows (the ingest prefers the EXIF date read from the downloaded file).
    let captureDate: Date?
    let download: @Sendable (_ staging: URL) async throws -> Void
}

/// What a source tells the model. Delivered on any thread.
enum TetherEvent: Sendable {
    /// A source that has a device (a camera) says which one is connected (nil when it was lost).
    case device(String?)
    case newFile(TetherRemoteFile)
    /// The source cannot continue (folder gone, camera unplugged, session closed). The model stops the session and says why.
    case ended(String)
}

enum TetherStartResult: Equatable, Sendable {
    case started
    case failed(String)
}

/// Something that reports new photos while a tether session runs: a folder written by a camera's own software
/// (`FolderTetherSource`, tested) or a camera over USB (`CameraTetherSource`, ImageCaptureCore, UNVERIFIED on hardware).
/// Files that already exist when `start` is called are a baseline and are never reported.
protocol TetherSource: AnyObject, Sendable {
    /// Begins reporting. `async` so a source can do its blocking work (opening and listing a folder, finding a device) off the main thread.
    func start(onEvent: @escaping @Sendable (TetherEvent) -> Void) async -> TetherStartResult
    /// Stops reporting; safe to call twice and from any thread.
    func stop()
    /// A file's ingest finished (success or not), so a source that tracks reported files can forget or keep them.
    func finished(_ file: TetherRemoteFile, success: Bool)
}

extension TetherSource {
    func finished(_ file: TetherRemoteFile, success: Bool) {}
}

// MARK: - Options

struct TetherOptions: Equatable, Sendable {
    enum SourceKind: String, CaseIterable, Sendable {
        case folder, camera
        var title: String {
            switch self {
            case .folder: return "A folder the camera software saves into"
            case .camera: return "A camera connected by USB (not checked on hardware)"
            }
        }
    }

    /// What happens to the Library when a photo arrives.
    enum Newest: String, CaseIterable, Sendable {
        case select, openInEditor, nothing
        var title: String {
            switch self {
            case .select: return "Select it in the Library"
            case .openInEditor: return "Open it in the Editor"
            case .nothing: return "Just add it"
            }
        }
    }

    var source: SourceKind = .folder
    var subfolders: ImportCopyOptions.Subfolders = .none
    /// A `NamingTemplate`; `{name}` keeps the camera's base name. `{seq}` counts photos in this session (a RAW+JPG pair shares one number).
    var renameTemplate: String = "{name}"
    var newest: Newest = .select
}

// MARK: - Naming (pure)

/// Names a photo that arrives alone: `{seq}` counts distinct source base names in the order they arrive, so a RAW+JPG pair the camera writes
/// as `DSC_0001.NEF` + `DSC_0001.JPG` gets one number and keeps one shared base name.
struct TetherNamer: Equatable, Sendable {
    private(set) var indexByBase: [String: Int] = [:]

    static func key(_ base: String) -> String { base.precomposedStringWithCanonicalMapping.lowercased() }

    mutating func baseName(
        for fileName: String, template: CompiledNamingTemplate, captureDate: Date
    ) -> Result<String, NamingError> {
        let url = URL(fileURLWithPath: fileName)
        let base = url.deletingPathExtension().lastPathComponent
        let key = Self.key(base)
        let index = indexByBase[key] ?? indexByBase.count
        let context = NamingContext(baseName: base, fileExtension: url.pathExtension, sequenceIndex: index, captureDate: captureDate)
        let result = template.renderBaseName(context: context)
        if case .success = result { indexByBase[key] = index }
        return result
    }
}

// MARK: - Session text (pure)

enum TetherSummary {
    static func photos(_ n: Int) -> String { "\(n) photo\(n == 1 ? "" : "s")" }

    static func statusLine(
        running: Bool, device: String?, kind: TetherOptions.SourceKind, received: Int, failed: Int, last: String?, waiting: Int
    ) -> String {
        guard running else {
            if received == 0 && failed == 0 { return "Not running." }
            return "Stopped. \(photos(received)) added." + (failed > 0 ? " \(failed) failed." : "")
        }
        var parts: [String] = []
        if kind == .camera {
            parts.append(device.map { "Connected: \($0)." } ?? "Waiting for a camera…")
        } else {
            parts.append("Watching the folder.")
        }
        parts.append(received == 0 ? "No photos yet." : "\(photos(received)) added" + (last.map { ", latest \u{201C}\($0)\u{201D}" } ?? "") + ".")
        if waiting > 0 { parts.append("\(waiting) waiting for another task to finish.") }
        if failed > 0 { parts.append("\(failed) failed.") }
        return parts.joined(separator: " ")
    }
}

import Foundation

/// How several loose photos dropped from Finder are grouped for an import: de-duplicated by path, then grouped by the folder each one sits
/// in (the folder the user is asked to grant, once each, and whose collection the photos join). Pure: no UI, no database, no file access.
/// Paths are standardised LEXICALLY only (`.` / `..` / trailing slash); symlinks are not resolved and case is not folded, because Finder
/// delivers canonical absolute paths. Compare the folders by `.path`, not by URL equality, when mixing them with URLs built elsewhere.
struct DropImportPlan: Equatable, Sendable {
    struct Folder: Equatable, Sendable {
        /// The folder the photos sit in.
        var url: URL
        /// Its dropped photos, in the order they were dropped.
        var photos: [URL]
    }

    /// One entry per distinct parent folder, sorted by path so the prompts and the result are stable.
    private(set) var folders: [Folder]

    /// Photos in the plan after the de-duplication.
    var total: Int { folders.reduce(0) { $0 + $1.photos.count } }

    /// The one folder every photo sits in (nil when they come from several): the Library then shows that folder's collection.
    var singleFolder: URL? { folders.count == 1 ? folders[0].url : nil }

    init(photos: [URL]) {
        var seen = Set<String>()
        var byFolder: [String: Folder] = [:]
        for photo in photos where photo.isFileURL {
            let standardized = photo.standardizedFileURL
            guard seen.insert(standardized.path).inserted else { continue }
            // A directory URL (trailing slash), built from the path so every spelling of the same folder compares equal.
            let parentPath = standardized.deletingLastPathComponent().path
            let parent = URL(fileURLWithPath: parentPath, isDirectory: true)
            byFolder[parentPath, default: Folder(url: parent, photos: [])].photos.append(standardized)
        }
        folders = byFolder.values.sorted { $0.url.path < $1.url.path }
    }
}

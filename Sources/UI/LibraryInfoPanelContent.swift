import Foundation

/// What the Library's right-hand info panel shows for the focused photo (slice A6). Pure: built from rows the model already holds, so
/// every case (no photo, metadata not read yet, missing file) is testable without a view.
struct LibraryInfoPanelContent: Equatable {
    enum MetadataState: Equatable {
        /// The background scan has not stored this photo's EXIF yet (a "Reading…" line, never a blank that looks like "no EXIF").
        case reading
        case ready
        /// The file is missing on disk, so no metadata can be read.
        case unavailable
    }

    var fileName: String
    var folderPath: String
    var isMissing: Bool
    var rating: Int
    var flag: FlagStatus
    var label: ColorLabel
    var keywords: [String]
    var title: String
    var caption: String
    var metadataState: MetadataState
    /// Each nil when the photo has no such data.
    var captureLine: String?
    var cameraLine: String?
    var exposureLine: String?
    var dimensionsLine: String?
    var fileSizeLine: String?

    /// For a missing file the last-known EXIF lines are kept (the state is `.unavailable`). The file size is the import-time `Photo.fileSize`.
    /// Nil when nothing is focused (the panel then shows its empty text).
    static func make(photo: Photo?, metadata: PhotoMetadata?, info: PhotoInfo?, keywords: [String], isMissing: Bool) -> LibraryInfoPanelContent? {
        guard let photo else { return nil }
        let url = URL(fileURLWithPath: photo.path)
        let state: MetadataState = isMissing ? .unavailable : (metadata == nil ? .reading : .ready)
        let fields = metadata.map { m in
            PhotoMetadataReader.Fields(captureDate: m.captureDate, iso: m.iso, cameraMake: m.cameraMake, cameraModel: m.cameraModel,
                                       lens: m.lens, focalLength: m.focalLength, aperture: m.aperture, shutter: m.shutter,
                                       pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight, orientation: m.orientation)
        }
        return LibraryInfoPanelContent(
            fileName: photo.versionName.map { "\(photo.filename) (\($0))" } ?? photo.filename,
            folderPath: url.deletingLastPathComponent().path,
            isMissing: isMissing,
            rating: min(max(photo.rating, 0), 5),
            flag: photo.flagStatus,
            label: photo.colorLabel,
            keywords: keywords,
            title: info?.title ?? "",
            caption: info?.caption ?? "",
            metadataState: state,
            captureLine: fields.flatMap { captureText($0.captureDate) },
            cameraLine: fields.flatMap { ExifStripText.cameraLine($0) },
            exposureLine: fields.flatMap { ExifStripText.exposureLine($0) },
            dimensionsLine: fields.flatMap { dimensionsText(width: $0.pixelWidth, height: $0.pixelHeight, orientation: $0.orientation) },
            fileSizeLine: photo.fileSize.flatMap { $0 > 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil }
        )
    }

    /// The capture time's digits are the camera's wall clock stored as UTC, so format in UTC (never the Mac's zone).
    static func captureText(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, abs(seconds) < 1e11 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: Date(timeIntervalSince1970: seconds))
        guard let y = c.year, let mo = c.month, let d = c.day, let h = c.hour, let mi = c.minute else { return nil }
        return String(format: "%04d-%02d-%02d %02d:%02d", y, mo, d, h, mi)
    }

    /// "6016 × 4016 · 24.2 MP", swapped for the displayed orientation (EXIF 5...8 turn the picture a quarter turn).
    static func dimensionsText(width: Int?, height: Int?, orientation: Int?) -> String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        let turned = (5...8).contains(orientation ?? 1)
        let w = turned ? height : width, h = turned ? width : height
        let megapixels = Double(w) * Double(h) / 1_000_000
        return "\(w) × \(h) · " + String(format: "%.1f MP", megapixels)
    }
}

/// The panel's editable rating, flag and label. They write the FOCUSED photo's own row only (a virtual copy is its own row, a stack's
/// cover is the focused cell's photo), like the grid keys, and obey the SAME gates as the cell menu: the panel asks
/// `PhotoActionMenu.isEnabled` about a one-photo target, so no second gate list exists to drift.
enum LibraryInfoPanelEditing {
    /// The target of the panel's controls: exactly the one photo the panel shows.
    /// `isShown`: the photo is a cell of what the grid shows (a photo hidden by the filters, or inside a collapsed stack, is not).
    static func target(isShown: Bool) -> PhotoActionTarget {
        PhotoActionTarget(count: 1, visibleCount: isShown ? 1 : 0)
    }

    /// True when `editKey` is one of the grid's cells, the same lookup the grid's photo keys make on the focused photo.
    static func isShown(editKey: String?, in cells: [StackGridItem]) -> Bool {
        guard let editKey else { return false }
        return cells.contains { $0.photo.editKey == editKey }
    }

    /// False while a sheet, a background tool or Trash runs (or outside the Library), or when the photo is not shown by the grid:
    /// the controls are shown disabled.
    static func isEnabled(context: PhotoActionContext, isShown: Bool) -> Bool {
        let target = target(isShown: isShown)
        return PhotoActionMenu.isEnabled(.ratingMenu, target: target, context: context)
            && PhotoActionMenu.isEnabled(.flagMenu, target: target, context: context)
            && PhotoActionMenu.isEnabled(.labelMenu, target: target, context: context)
    }

    /// Pick / Reject buttons: pressing the photo's current state clears it back to unflagged (the Editor bar's rule).
    static func flag(pressing pressed: FlagStatus, current: FlagStatus) -> FlagStatus {
        current == pressed ? .none : pressed
    }

    /// Label dots: pressing the current label clears it (the grid's `6`-`9` rule).
    static func label(pressing pressed: ColorLabel, current: ColorLabel) -> ColorLabel {
        current.toggled(to: pressed)
    }
}

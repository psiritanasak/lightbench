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

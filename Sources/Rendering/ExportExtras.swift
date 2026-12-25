import CoreGraphics
import Foundation

/// What an export produces: the photo RENDERED with its edits into a chosen format (everything the Export sheet offers),
/// or the ORIGINAL file copied byte for byte. A separate setting, deliberately NOT an `ExportFormat` case: many places
/// loop over the formats (`ExportFormat.availableCases`: the ones this machine can write) expecting a format an image can be
/// encoded to.
enum ExportKind: String, CaseIterable, Identifiable, Sendable, Codable {
    case rendered, original

    var id: String { rawValue }
    var label: String {
        switch self {
        case .rendered: return "Rendered"
        case .original: return "Original"
        }
    }
}

/// The file an original-file export wrote.
struct OriginalExportResult: Equatable, Sendable {
    var url: URL
    /// The source looked cut off (an incomplete download or card error). It was copied byte for byte anyway: the point of
    /// this mode is the file as it is, and the summary says so.
    var sourceWasTruncated: Bool
}

/// What `PhotoExporter.exportReporting` wrote and anything worth telling the user.
struct ExportOutcome: Equatable, Sendable {
    var url: URL
    /// A file-size limit was set and even the lowest quality stayed above it (the smallest result was written).
    var overLimit: Bool
}

/// Picks the highest JPEG/HEIC quality whose encoded file fits a byte limit. Pure: the encoder is a closure, so the search
/// is tested without any image. The size is NOT strictly monotonic in quality, so every probe that fits is remembered and
/// the best (highest quality) fit wins, never merely the last one.
enum FileSizeLimiter {
    struct Result: Sendable {
        var data: Data
        var quality: CGFloat
        /// False when even `minimumQuality` produced more than the limit (`data` is then the smallest seen).
        var metLimit: Bool
    }

    static let minimumQuality: CGFloat = 0.1
    /// Binary-search probes after the two end points (the range 0.1...1 narrows to about 0.007).
    static let probes = 7

    /// Nil only when an encode failed outright (the encoder returned nil for the first probes).
    static func search(limitBytes: Int, maxQuality: CGFloat, encode: (CGFloat) -> Data?) -> Result? {
        let top = min(max(maxQuality, minimumQuality), 1)
        guard let topData = encode(top) else { return nil }
        if topData.count <= limitBytes { return Result(data: topData, quality: top, metLimit: true) }
        guard let bottomData = encode(minimumQuality) else { return nil }
        if bottomData.count > limitBytes {
            // Impossible: the smallest of the two ends (the floor is almost always it).
            return bottomData.count <= topData.count
                ? Result(data: bottomData, quality: minimumQuality, metLimit: false)
                : Result(data: topData, quality: top, metLimit: false)
        }
        var best = Result(data: bottomData, quality: minimumQuality, metLimit: true)
        var fits = minimumQuality // highest quality known to fit
        var tooBig = top           // lowest quality known not to fit
        for _ in 0..<probes {
            let mid = (fits + tooBig) / 2
            guard let data = encode(mid) else { break }
            if data.count <= limitBytes {
                fits = mid
                if mid > best.quality { best = Result(data: data, quality: mid, metLimit: true) }
            } else {
                tooBig = mid
            }
        }
        return best
    }
}

/// The batch summary text, pure so its wording is tested.
enum ExportSummary {
    static func text(
        succeeded: Int, failed: Int, firstFailureMessage: String?,
        overLimit: Int = 0, original: Bool = false, truncated: Int = 0, duplicatesSkipped: Int = 0,
        cancelled: Int = 0
    ) -> String {
        var part = original
            ? "Copied \(succeeded) original file\(succeeded == 1 ? "" : "s")."
            : "Exported \(succeeded) photo\(succeeded == 1 ? "" : "s")."
        if overLimit > 0 {
            part += overLimit == 1
                ? " 1 photo is over the size limit (smallest quality used)."
                : " \(overLimit) photos are over the size limit (smallest quality used)."
        }
        if truncated > 0 {
            part += " \(truncated) looked cut off (incomplete or damaged) and was copied as it is."
        }
        if duplicatesSkipped > 0 {
            part += " \(duplicatesSkipped) virtual cop\(duplicatesSkipped == 1 ? "y shared a file" : "ies shared a file") and was not copied again."
        }
        if failed > 0 { part += " \(failed) failed." }
        if cancelled > 0 {
            if original {
                part += " Stopped: \(cancelled) file\(cancelled == 1 ? "" : "s") not copied."
            } else {
                part += " Stopped: \(cancelled) photo\(cancelled == 1 ? "" : "s") not exported."
            }
        }
        if failed > 0, let firstFailureMessage { part += " First error: \(firstFailureMessage)" }
        return part
    }

    /// The result of a batch: any failed photo makes it an alert (`.incomplete`, with Show in Finder when some files were written); a clean
    /// run with a note (over the size limit, cut-off source, shared virtual-copy file) is a `.warning` toast; otherwise `.done`.
    /// `cancelled` (photos the user stopped the run before) counts as a caveat: a stopped run with no failures is a `.warning` toast that
    /// states the count; with any failure it is `.incomplete`. The message is `text(...)`.
    static func feedback(
        succeeded: Int, failed: Int, firstFailureMessage: String?,
        overLimit: Int = 0, original: Bool = false, truncated: Int = 0, duplicatesSkipped: Int = 0,
        cancelled: Int = 0,
        written: [URL]
    ) -> Feedback {
        Feedback(
            kind: FeedbackClassifier.batch(
                written: succeeded, notWritten: failed, caveats: overLimit + truncated + duplicatesSkipped + cancelled
            ),
            title: "Export",
            message: text(
                succeeded: succeeded, failed: failed, firstFailureMessage: firstFailureMessage,
                overLimit: overLimit, original: original, truncated: truncated, duplicatesSkipped: duplicatesSkipped,
                cancelled: cancelled
            ),
            action: written.isEmpty ? nil : .revealInFinder(written)
        )
    }
}

/// What the Export sheet shows and enables for each `ExportKind` (pure, so the rules are tested, not only SwiftUI).
enum ExportSheetRules {
    /// Original files are copied untouched, so GPS and every other tag go with them: the sheet must say so.
    static let originalNotice = "Originals are copied unchanged, including location (GPS) and all metadata. Format, dynamic range, quality, colour space, sharpening, metadata, keywords, watermark and resize do not apply. Only the photo file is copied (not its edits or XMP file). A RAW+JPG pair is copied as two separate files."

    /// Every control that changes the rendered picture or its metadata. Only the file name applies to an original.
    static func renderControlsEnabled(kind: ExportKind) -> Bool { kind == .rendered }

    /// Shown under the quality slider for AVIF: the encoder is slow (about 2 s for a 24-megapixel photo, measured) and cannot do 100%.
    static let avifNotice = "AVIF encodes slowly (about 2 seconds for a 24-megapixel photo). 100% is written as 98%: the system encoder cannot do 100%."

    /// Shown under the quality slider for WebP: the encoder takes a few seconds per 24-megapixel photo (spike numbers and their caveats: D111 in
    /// IMPROVEMENTS.md), transparency is kept, quality 100% is still lossy, and the size limit is not offered.
    static let webpNotice = "WebP encodes slowly (a few seconds for a 24-megapixel photo) and keeps transparency. 100% quality is still lossy. A file-size limit is not available for WebP."

    /// The note under the quality slider for a format that needs one (nil for the others).
    static func qualityNotice(for format: ExportFormat) -> String? {
        switch format {
        case .avif: return avifNotice
        case .webp: return webpNotice
        case .jpeg, .png, .tiff, .heic: return nil
        }
    }

    /// The size limit is a JPEG/HEIC rendered-export option (AVIF and WebP encodes are too slow for the quality search).
    /// Not offered for an HDR file: the quality search re-encodes 8-bit images (`PhotoExporter.writeLimited`).
    static func sizeLimitAvailable(_ settings: ExportSettings) -> Bool {
        settings.kind == .rendered && settings.format.supportsSizeLimit && !settings.usesHDR && !settings.usesGainMap
    }

    /// The Dynamic range choices offered for these settings: SDR always; HDR (PQ / HLG) for a HEIC where the 10-bit probe passes; the gain map
    /// for a HEIC or JPEG where its own probe (`GainMapSupport`, per format) passes. Probes are autoclosures: evaluated only for the formats
    /// that could use them. Rendered export only (an empty list otherwise).
    static func dynamicRangeOptions(_ settings: ExportSettings, hdrWritable: @autoclosure () -> Bool, gainMapWritable: (ExportFormat) -> Bool, gainMapProbeAnswered: Bool = true) -> [ExportDynamicRange] {
        guard settings.kind == .rendered else { return [] }
        var options: [ExportDynamicRange] = [.sdr]
        if settings.format == .heic, hdrWritable() { options += [.hdrPQ, .hdrHLG] }
        // Until the probe has answered, a REMEMBERED gain-map choice stays offered (it is active: the notice and the size-limit state already
        // follow it); once answered, a failing probe has reset the setting and the choice goes away.
        let pendingRemembered = !gainMapProbeAnswered && settings.usesGainMap
        if GainMapExport.supportedFormats.contains(settings.format), pendingRemembered || (gainMapProbeAnswered && gainMapWritable(settings.format)) { options.append(.gainMap) }
        return options
    }

    /// The HDR ceiling choices offered for these settings: only while an HDR file or a gain map is what will be written, limited to what the
    /// encoding can carry (HLG clips above about 4.9x, so it stops at +2 stops).
    static func hdrCeilingOptions(_ settings: ExportSettings) -> [Double] {
        guard settings.usesHDR || settings.usesGainMap else { return [] }
        return ExportDynamicRange.ceilingStopOptions(for: settings.dynamicRange)
    }

    /// Shown under the HDR ceiling picker.
    static let hdrCeilingNote = "How far above white highlights may go. Higher looks more vivid on a bright HDR display; displays with less headroom clip it sooner."

    /// Shown under the Dynamic range picker while the gain-map choice is active.
    static let gainMapNotice = "An ordinary SDR picture plus an HDR gain map. Apps that support HDR, such as Apple Photos, should show highlights above white on HDR displays; other apps should show the SDR picture. 8-bit; the file is larger by the gain map. A file-size limit is not available."

    /// Shown under the Dynamic range picker while an HDR choice is active.
    static let hdrNotice = "Apps that support HDR, such as Apple Photos, should show highlights above white on HDR displays. Other apps may show it dimmer or clipped. 10-bit. A file-size limit is not available."

    /// Replaces the Color space picker while HDR is on: the file is always Rec.2100.
    static let hdrColorSpaceNote = "HDR uses Rec.2100 (BT.2020 colours, PQ or HLG)"

    /// Whether the Color space picker is shown (an HDR file has a fixed one).
    static func colorSpacePickerVisible(_ settings: ExportSettings) -> Bool { !settings.usesHDR }


    /// What the Metadata row says in Original mode (the picker is hidden: no policy applies, the file keeps everything).
    static let originalMetadataLabel = "Metadata: all (original file)"

    /// The destination-folder panel's message and button.
    static func folderPanel(count: Int, kind: ExportKind) -> (message: String, prompt: String) {
        switch kind {
        case .rendered: return ("Choose a folder to export \(count) photo\(count == 1 ? "" : "s") into.", "Export")
        case .original: return ("Choose a folder to copy \(count) original\(count == 1 ? "" : "s") into.", "Copy")
        }
    }

    /// The text the size-limit field should show once editing ends: the value that is really used. A number that
    /// is not a positive integer keeps the current limit (500 when none yet).
    static func effectiveSizeLimitText(typed: String, current: Int?) -> String {
        if let kb = Int(typed.trimmingCharacters(in: .whitespaces)), kb > 0, let used = ExportSettings.sanitizedFileSizeKB(kb) {
            return String(used)
        }
        return String(current ?? 500)
    }

    /// The resize the sheet's Resize toggle and long-edge field stand for. `startExport` writes exactly this into the settings, and the
    /// preset pop-up compares and saves with it, because the toggle and the field are sheet-local until then.
    static func resize(useCustom: Bool, longEdgeText: String) -> ExportResize {
        // An invalid or empty field falls back to 2048 rather than a silent no-op-sized export.
        // Whole pixels: the field is re-shown rounded (`localControls`), so a fraction would not survive a preset round trip.
        let parsed: CGFloat = Double(longEdgeText).flatMap { $0.isFinite ? CGFloat($0).rounded() : nil } ?? 2048
        return useCustom ? ExportResize.maxLongEdge(parsed).sanitized : .original
    }

    /// What the sheet-local controls (Resize toggle, long-edge text, size-limit text) must show for these settings. A nil text means "keep
    /// whatever is typed" (nothing to show: no limit / no custom resize). Used when the sheet appears AND after a preset is applied, so the
    /// two can never disagree.
    struct LocalControls: Equatable {
        var useCustomResize: Bool
        var longEdgeText: String?
        var sizeLimitText: String?
    }

    static func localControls(for settings: ExportSettings) -> LocalControls {
        var controls = LocalControls(useCustomResize: false, longEdgeText: nil, sizeLimitText: settings.maxFileSizeKB.map(String.init))
        if case .maxLongEdge(let edge) = settings.resize.sanitized {
            controls.useCustomResize = true
            controls.longEdgeText = String(Int(edge.rounded()))
        }
        return controls
    }

    static func title(count: Int, kind: ExportKind) -> String {
        switch kind {
        case .rendered: return "Export \(count) Photo\(count == 1 ? "" : "s")"
        case .original: return "Copy \(count) Original\(count == 1 ? "" : "s")"
        }
    }
}

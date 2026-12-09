import XCTest
import CoreImage
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoApp

/// AVIF export, offered only where the OS can write it (`AVIFSupport`). The pure tests run everywhere; the file tests skip on a
/// machine whose ImageIO cannot encode AVIF (macOS 14). Numbers below were MEASURED on macOS 27 (2026-12-09): the three export
/// colour spaces keep their profile, transparency flattens to (126, 1, 1, 255) exactly like JPEG/HEIC, EXIF / GPS / IPTC keywords
/// + caption / TIFF / XMP (`dc:subject`) all survive, and a 24 MP noisy image encoded in about 2 s (JPEG 0.09 s, HEIC 0.19 s).
final class AVIFExportTests: XCTestCase {
    private var dir: URL!
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AVIFExportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func requireAVIF() throws {
        guard AVIFSupport.isWritable else { throw XCTSkip("this machine's ImageIO cannot write AVIF") }
    }

    private func gradient(width: CGFloat = 400, height: CGFloat = 300) throws -> CIImage {
        let filter = try XCTUnwrap(CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: width, y: height),
            "inputColor0": CIColor(red: 0.8, green: 0.1, blue: 0.1), "inputColor1": CIColor(red: 0.1, green: 0.3, blue: 0.9)]))
        return try XCTUnwrap(filter.outputImage).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    // MARK: Pure (every machine)

    func testTheProbeNeedsTheTypeAndAWorkingRoundTrip() {
        XCTAssertFalse(AVIFSupport.probe(identifiers: ["public.heic"], roundTrip: { XCTFail("not asked when the type is missing"); return true }))
        XCTAssertFalse(AVIFSupport.probe(identifiers: ["public.avif"], roundTrip: { false }), "listed but cannot encode")
        XCTAssertTrue(AVIFSupport.probe(identifiers: ["public.avif"], roundTrip: { true }))
    }

    func testTheFormatListHidesAVIFWhereItCannotBeWritten() {
        XCTAssertEqual(ExportFormat.availableCases(avifWritable: false, webpWritable: true), [.jpeg, .png, .tiff, .heic, .webp])
        XCTAssertEqual(ExportFormat.availableCases(avifWritable: true, webpWritable: true), [.jpeg, .png, .tiff, .heic, .avif, .webp])
    }

    func testAVIFIsNeverSizeLimited() {
        var settings = ExportSettings(format: .avif)
        settings.maxFileSizeKB = 500
        XCTAssertNil(settings.sizeLimitBytes)
        XCTAssertFalse(ExportSheetRules.sizeLimitAvailable(settings), "the limit row is not offered for AVIF")
        settings.format = .heic
        XCTAssertNotNil(settings.sizeLimitBytes)
        XCTAssertTrue(ExportSheetRules.sizeLimitAvailable(settings))
    }

    /// The picker must list `availableCases`, never `allCases` (which includes AVIF on a machine that cannot write it).
    func testTheFormatPickerUsesTheAvailableList() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("Sources/UI/ExportOptionsView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("ForEach(ExportFormat.availableCases)"))
        XCTAssertFalse(view.contains("ForEach(ExportFormat.allCases)"))
    }

    // MARK: Files (machines that can write AVIF)

    func testAVIFIsAnAVIFFileOfTheRightSizeAndColour() throws {
        try requireAVIF()
        let color = try XCTUnwrap(CIColor(red: 0.2, green: 0.5, blue: 0.7, colorSpace: srgb))
        let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
        let url = dir.appendingPathComponent("flat.avif")
        try PhotoExporter.write(image, format: .avif, quality: 0.9, to: url)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.avif")
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 64)
        XCTAssertEqual(decoded.height, 48)
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(CIImage(cgImage: decoded), toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 32, y: 24, width: 1, height: 1),
                           format: .RGBA8, colorSpace: srgb)
        for (value, expected) in zip(pixel.prefix(3), [51, 128, 179]) { XCTAssertEqual(Int(value), expected, accuracy: 6) }
    }

    func testAVIFFlattensTransparencyLikeJPEG() throws {
        try requireAVIF()
        let color = try XCTUnwrap(CIColor(red: 1, green: 0, blue: 0, alpha: 0.5, colorSpace: srgb))
        let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        func readBack(_ format: ExportFormat) throws -> [Int] {
            let url = dir.appendingPathComponent("alpha.\(format.fileExtension)")
            try PhotoExporter.write(image, format: format, quality: 1, to: url)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            var pixel = [UInt8](repeating: 0, count: 4)
            CIContext().render(CIImage(cgImage: decoded), toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 16, y: 16, width: 1, height: 1),
                               format: .RGBA8, colorSpace: srgb)
            if format == .avif {
                // The written file must not carry an alpha plane (readers show it differently): it decodes as an opaque image.
                let opaque: [CGImageAlphaInfo] = [.none, .noneSkipFirst, .noneSkipLast]
                XCTAssertTrue(opaque.contains(decoded.alphaInfo), "AVIF decodes with no alpha (got \(decoded.alphaInfo.rawValue))")
            }
            return pixel.map(Int.init)
        }
        let jpeg = try readBack(.jpeg), avif = try readBack(.avif)
        XCTAssertEqual(avif[3], 255)
        for channel in 0..<3 { XCTAssertEqual(avif[channel], jpeg[channel], accuracy: 6, "channel \(channel): JPEG \(jpeg) AVIF \(avif)") }
        XCTAssertLessThan(avif[0], 160, "flattened over black, not left bright red (\(avif))")
    }

    func testAVIFQualityChangesTheFileSize() throws {
        try requireAVIF()
        let image = try gradient()
        var sizes: [Int] = []
        for quality in [0.2, 1.0] as [CGFloat] {
            let url = dir.appendingPathComponent("q\(quality).avif")
            try PhotoExporter.write(image, format: .avif, quality: quality, to: url)
            sizes.append(try Data(contentsOf: url).count)
        }
        XCTAssertLessThan(sizes[0], sizes[1], "quality 0.2 must give a smaller file than 1.0: \(sizes)")
    }

    /// The system encoder refuses quality exactly 1.0; the slider goes to 100%, so the writer clamps (and the sheet says so).
    func testQualityOneIsClampedNotRefused() throws {
        try requireAVIF()
        let image = try gradient()
        let top = dir.appendingPathComponent("top.avif"), clamped = dir.appendingPathComponent("clamped.avif")
        try PhotoExporter.write(image, format: .avif, quality: 1.0, to: top)
        try PhotoExporter.write(image, format: .avif, quality: AVIFSupport.maximumQuality, to: clamped)
        XCTAssertEqual(try Data(contentsOf: top).count, try Data(contentsOf: clamped).count, "100% is exactly the clamped quality")
        XCTAssertTrue(ExportSheetRules.avifNotice.contains("98%"))
    }

    func testAVIFTagsTheOutputColourSpace() throws {
        try requireAVIF()
        let expected: [(ExportColorSpace, String)] = [(.sRGB, "sRGB"), (.displayP3, "Display P3"), (.adobeRGB, "Adobe RGB")]
        for (space, profileFragment) in expected {
            let url = dir.appendingPathComponent("cs-\(space.rawValue).avif")
            try PhotoExporter.write(try gradient(), format: .avif, quality: 0.8, colorSpace: space, to: url)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
            let profile = props["ProfileName"] as? String ?? ""
            XCTAssertTrue(profile.contains(profileFragment), "\(space): profile \"\(profile)\"")
        }
    }

    /// The metadata policy is applied to the image's own properties before the writer, so it works for AVIF like for every format:
    /// `.all` keeps EXIF + GPS + IPTC keywords/caption + XMP `dc:subject`; `.withoutLocation` drops the GPS; `.none` drops the rest.
    func testAVIFCarriesTheMetadataPolicy() throws {
        try requireAVIF()
        let original: [String: Any] = [
            kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifLensModel as String: "TestLens"],
            kCGImagePropertyGPSDictionary as String: [
                kCGImagePropertyGPSLatitude as String: 13.7, kCGImagePropertyGPSLatitudeRef as String: "N",
                kCGImagePropertyGPSLongitude as String: 100.5, kCGImagePropertyGPSLongitudeRef as String: "E"],
            kCGImagePropertyIPTCDictionary as String: [kCGImagePropertyIPTCKeywords as String: ["alpha", "beta"]],
        ]
        func written(_ policy: ExportMetadataPolicy) throws -> (props: [String: Any], xmpTags: Set<String>) {
            let image = try gradient().settingProperties(ExportMetadata.properties(from: original, policy: policy))
            let url = dir.appendingPathComponent("meta-\(policy.rawValue).avif")
            try PhotoExporter.write(image, format: .avif, quality: 0.8, to: url)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
            var names = Set<String>()
            if let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil), let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] {
                for tag in tags {
                    if let prefix = CGImageMetadataTagCopyPrefix(tag) as String?, let name = CGImageMetadataTagCopyName(tag) as String? { names.insert("\(prefix):\(name)") }
                }
            }
            return (props, names)
        }
        let all = try written(.all)
        XCTAssertNotNil(all.props[kCGImagePropertyGPSDictionary as String], "all: GPS kept")
        XCTAssertNotNil(all.props[kCGImagePropertyExifDictionary as String], "all: EXIF kept")
        XCTAssertTrue(all.xmpTags.contains("dc:subject"), "all: keywords reach XMP (\(all.xmpTags.sorted()))")
        let noLocation = try written(.withoutLocation)
        XCTAssertNil(noLocation.props[kCGImagePropertyGPSDictionary as String], "without location: no GPS dictionary")
        XCTAssertFalse(noLocation.xmpTags.contains("exif:GPSLatitude"), "without location: no GPS in XMP (\(noLocation.xmpTags.sorted()))")
        XCTAssertNotNil(noLocation.props[kCGImagePropertyExifDictionary as String])
        let none = try written(.none)
        XCTAssertNil(none.props[kCGImagePropertyGPSDictionary as String])
        XCTAssertNil(none.props[kCGImagePropertyExifDictionary as String], "none: EXIF dropped")
        XCTAssertNil(none.props[kCGImagePropertyIPTCDictionary as String], "none: IPTC dropped")
    }
}

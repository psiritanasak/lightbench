import XCTest
import CoreImage
import ImageIO
@testable import PhotoApp

/// WebP export through the linked libwebp encoder (`WebPEncoder`): ImageIO can read WebP but not write it (D111 in IMPROVEMENTS.md,
/// which also holds the spike's speed and size numbers with their caveats). These tests pin behaviour, not speed.
final class WebPExportTests: XCTestCase {
    private var dir: URL!
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("WebPExportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func gradient(width: CGFloat = 400, height: CGFloat = 300) throws -> CIImage {
        let filter = try XCTUnwrap(CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: width, y: height),
            "inputColor0": CIColor(red: 0.8, green: 0.1, blue: 0.1), "inputColor1": CIColor(red: 0.1, green: 0.3, blue: 0.9)]))
        return try XCTUnwrap(filter.outputImage).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private func pixel(_ url: URL, x: Int, y: Int) throws -> [Int] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var rgba = [UInt8](repeating: 0, count: 4)
        CIContext().render(CIImage(cgImage: decoded), toBitmap: &rgba, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                           format: .RGBA8, colorSpace: srgb)
        return rgba.map(Int.init)
    }

    // MARK: Pure

    func testTheProbeNeedsARealEncode() {
        XCTAssertFalse(WebPSupport.probe(encode: { nil }))
        XCTAssertFalse(WebPSupport.probe(encode: { Data([1, 2, 3]) }), "bytes ImageIO cannot read")
        XCTAssertTrue(WebPSupport.isWritable, "the linked encoder works")
    }

    func testTheFormatListHidesWebPOnlyWhenTheEncoderFails() {
        XCTAssertTrue(ExportFormat.availableCases(avifWritable: false, webpWritable: true).contains(.webp))
        XCTAssertFalse(ExportFormat.availableCases(avifWritable: false, webpWritable: false).contains(.webp))
    }

    func testWebPIsLossyAndNeverSizeLimited() {
        XCTAssertTrue(ExportFormat.webp.isLossy)
        XCTAssertFalse(ExportFormat.webp.supportsSizeLimit)
        XCTAssertEqual(ExportFormat.webp.fileExtension, "webp")
        XCTAssertEqual(ExportFormat.webp.label, "WebP")
        var settings = ExportSettings(format: .webp)
        settings.maxFileSizeKB = 500
        XCTAssertNil(settings.sizeLimitBytes, "a stored limit is ignored for WebP (an encode takes seconds)")
        XCTAssertFalse(ExportSheetRules.sizeLimitAvailable(settings))
    }

    func testARememberedWebPFormatResetsOnlyWhenTheEncoderIsGone() throws {
        let suite = "WebPExportTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ExportSettingsStore(defaults: defaults)
        var settings = ExportSettings(format: .webp)
        settings.quality = 0.6
        store.save(settings)
        XCTAssertEqual(store.load(webpWritable: true).format, .webp)
        let reset = store.load(webpWritable: false)
        XCTAssertEqual(reset.format, ExportSettings().format)
        XCTAssertEqual(reset.quality, 0.6, "only the format field resets")
    }

    func testTheQualityNoticeIsShownForWebPAndAVIFOnly() {
        XCTAssertEqual(ExportSheetRules.qualityNotice(for: .webp), ExportSheetRules.webpNotice)
        XCTAssertEqual(ExportSheetRules.qualityNotice(for: .avif), ExportSheetRules.avifNotice)
        for format in [ExportFormat.jpeg, .png, .tiff, .heic] { XCTAssertNil(ExportSheetRules.qualityNotice(for: format)) }
        XCTAssertTrue(ExportSheetRules.webpNotice.contains("not available"), "the notice says the size limit is not offered")
    }

    func testUnpremultiplyRestoresStraightColour() {
        var px: [UInt8] = [128, 0, 0, 128, 10, 20, 30, 255, 5, 5, 5, 0]
        WebPEncoder.unpremultiply(&px)
        XCTAssertEqual(px, [255, 0, 0, 128, 10, 20, 30, 255, 0, 0, 0, 0])
    }

    /// A little-endian and a big-endian TIFF block with ExifIFD dimensions 1 x 1 are patched to a real size; garbage is left alone.
    func testPixelDimensionsArePatchedInBothByteOrders() {
        func block(little: Bool) -> Data {
            func u16(_ v: Int) -> [UInt8] { little ? [UInt8(v & 255), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 255)] }
            func u32(_ v: Int) -> [UInt8] { little ? [UInt8(v & 255), UInt8((v >> 8) & 255), UInt8((v >> 16) & 255), UInt8(v >> 24)] : [UInt8(v >> 24), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
            var b: [UInt8] = (little ? [0x49, 0x49] : [0x4D, 0x4D]) + u16(42) + u32(8)
            b += u16(1) + u16(0x8769) + u16(4) + u32(1) + u32(26) + u32(0)            // IFD0 at 8 (+ next-IFD word): ExifIFD pointer -> 26
            b += u16(2) + u16(0xA002) + u16(3) + u32(1) + u16(1) + [0, 0]                // ExifIFD at 26: X (SHORT 1)
            b += u16(0xA003) + u16(4) + u32(1) + u32(1) + u32(0)                          // Y (LONG 1)
            return Data(b)
        }
        for little in [true, false] {
            let patched = WebPMetadata.patchingPixelDimensions(inTIFF: block(little: little), width: 6000, height: 70_000)
            var found: [Int: Int] = [:]
            let bytes = [UInt8](patched)
            func u16(_ at: Int) -> Int { little ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
            func u32(_ at: Int) -> Int { little ? (0..<4).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } : (0..<4).reduce(0) { $0 << 8 | Int(bytes[at + $1]) } }
            for entry in [28, 40] { found[u16(entry)] = u32(entry + 8); XCTAssertEqual(u16(entry + 2), 4, "stored as LONG") }
            XCTAssertEqual(found[0xA002], 6000, "little endian: \(little)")
            XCTAssertEqual(found[0xA003], 70_000, "little endian: \(little)")
        }
        let junk = Data([1, 2, 3, 4, 5, 6, 7, 8, 9])
        XCTAssertEqual(WebPMetadata.patchingPixelDimensions(inTIFF: junk, width: 1, height: 1), junk)
    }

    func testTheLicenceIsListedInTheBundledNotices() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let notices = try String(contentsOf: root.appendingPathComponent("ThirdPartyNotices.md"), encoding: .utf8)
        XCTAssertTrue(notices.contains("libwebp"))
        XCTAssertTrue(notices.contains("Redistribution and use in source and binary forms"))
        let about = try String(contentsOf: root.appendingPathComponent("Sources/UI/AboutAndHelp.swift"), encoding: .utf8)
        XCTAssertTrue(about.contains("libwebp (BSD-3-Clause)"))
    }

    func testJPEGSegmentWalkerFindsExifAndXMP() {
        var jpeg: [UInt8] = [0xFF, 0xD8]
        func app1(_ payload: [UInt8]) { jpeg += [0xFF, 0xE1, UInt8((payload.count + 2) >> 8), UInt8((payload.count + 2) & 0xFF)] + payload }
        app1(Array("Exif\0\0".utf8) + [0x4D, 0x4D, 0, 42])
        app1(Array("http://ns.adobe.com/xap/1.0/\0".utf8) + Array("<x/>".utf8))
        jpeg += [0xFF, 0xDA, 0, 2]
        let chunks = WebPMetadata.segments(inJPEG: Data(jpeg))
        XCTAssertEqual(chunks.exif, Data([0x4D, 0x4D, 0, 42]), "the Exif prefix is not part of the WebP chunk")
        XCTAssertEqual(chunks.xmp, Data("<x/>".utf8))
        XCTAssertEqual(WebPMetadata.segments(inJPEG: Data([1, 2, 3])), WebPMetadata.Chunks())
    }

    // MARK: Files

    func testWebPIsAWebPFileOfTheRightSizeAndColour() throws {
        let color = try XCTUnwrap(CIColor(red: 0.2, green: 0.5, blue: 0.7, colorSpace: srgb))
        let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
        let url = dir.appendingPathComponent("flat.webp")
        try PhotoExporter.write(image, format: .webp, quality: 0.9, to: url)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WEBP")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "org.webmproject.webp")
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 64)
        XCTAssertEqual(decoded.height, 48)
        for (value, expected) in zip(try pixel(url, x: 32, y: 24).prefix(3), [51, 128, 179]) { XCTAssertEqual(value, expected, accuracy: 6) }
    }

    func testWebPKeepsTransparency() throws {
        let color = try XCTUnwrap(CIColor(red: 1, green: 0, blue: 0, alpha: 0.5, colorSpace: srgb))
        let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        let url = dir.appendingPathComponent("alpha.webp")
        try PhotoExporter.write(image, format: .webp, quality: 1, to: url)
        let rgba = try pixel(url, x: 16, y: 16)
        // PNG (lossless, alpha kept) read back the same way is the reference for what "kept" looks like.
        let pngURL = dir.appendingPathComponent("alpha.png")
        try PhotoExporter.write(image, format: .png, quality: 1, to: pngURL)
        let reference = try pixel(pngURL, x: 16, y: 16)
        XCTAssertEqual(rgba[3], reference[3], accuracy: 3, "alpha survives (WebP \(rgba), PNG \(reference))")
        for channel in 0..<3 { XCTAssertEqual(rgba[channel], reference[channel], accuracy: 6, "channel \(channel): WebP \(rgba), PNG \(reference)") }
        XCTAssertLessThan(rgba[3], 200, "not flattened to opaque")
    }

    func testAnOpaqueImageWritesNoAlpha() throws {
        let url = dir.appendingPathComponent("opaque.webp")
        try PhotoExporter.write(try gradient(), format: .webp, quality: 0.8, to: url)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let opaque: [CGImageAlphaInfo] = [.none, .noneSkipFirst, .noneSkipLast]
        XCTAssertTrue(opaque.contains(decoded.alphaInfo), "alpha info \(decoded.alphaInfo.rawValue)")
    }

    func testWebPQualityChangesTheFileSize() throws {
        let image = try gradient()
        var sizes: [Int] = []
        for quality in [0.2, 1.0] as [CGFloat] {
            let url = dir.appendingPathComponent("q\(quality).webp")
            try PhotoExporter.write(image, format: .webp, quality: quality, to: url)
            sizes.append(try Data(contentsOf: url).count)
        }
        XCTAssertLessThan(sizes[0], sizes[1], "\(sizes)")
    }

    func testWebPTagsEveryOutputColourSpace() throws {
        for space in ExportColorSpace.allCases {
            let url = dir.appendingPathComponent("cs-\(space.rawValue).webp")
            try PhotoExporter.write(try gradient(), format: .webp, quality: 0.8, colorSpace: space, to: url)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
            let profile = props["ProfileName"] as? String ?? ""
            let fragment = space == .displayP3 ? "Display P3" : space == .adobeRGB ? "Adobe RGB" : "sRGB"
            XCTAssertTrue(profile.contains(fragment), "\(space): \"\(profile)\"")
        }
    }

    func testWebPCarriesTheMetadataPolicy() throws {
        let original: [String: Any] = [
            kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifLensModel as String: "TestLens"],
            kCGImagePropertyGPSDictionary as String: [
                kCGImagePropertyGPSLatitude as String: 13.7, kCGImagePropertyGPSLatitudeRef as String: "N",
                kCGImagePropertyGPSLongitude as String: 100.5, kCGImagePropertyGPSLongitudeRef as String: "E"],
            kCGImagePropertyIPTCDictionary as String: [kCGImagePropertyIPTCKeywords as String: ["alpha", "beta"]],
        ]
        func written(_ policy: ExportMetadataPolicy) throws -> (props: [String: Any], xmpTags: Set<String>, chunks: [String]) {
            let image = try gradient().settingProperties(ExportMetadata.properties(from: original, policy: policy))
            let url = dir.appendingPathComponent("meta-\(policy.rawValue).webp")
            try PhotoExporter.write(image, format: .webp, quality: 0.8, to: url)
            let data = try Data(contentsOf: url)
            let chunks = ["EXIF", "XMP ", "ICCP"].filter { data.range(of: Data($0.utf8)) != nil }
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
            var names = Set<String>()
            if let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil), let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] {
                for tag in tags {
                    if let prefix = CGImageMetadataTagCopyPrefix(tag) as String?, let name = CGImageMetadataTagCopyName(tag) as String? { names.insert("\(prefix):\(name)") }
                }
            }
            return (props, names, chunks)
        }
        let all = try written(.all)
        XCTAssertNotNil(all.props[kCGImagePropertyGPSDictionary as String], "all: GPS kept (\(all.chunks))")
        XCTAssertNotNil(all.props[kCGImagePropertyExifDictionary as String], "all: EXIF kept")
        let exif = all.props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        XCTAssertEqual(exif?[kCGImagePropertyExifLensModel as String] as? String, "TestLens")
        XCTAssertEqual(exif?[kCGImagePropertyExifPixelXDimension as String] as? Int, 400, "the carrier's 1 x 1 size must not leak")
        XCTAssertTrue(all.xmpTags.contains("dc:subject"), "all: keywords reach XMP (\(all.xmpTags.sorted()))")
        let noLocation = try written(.withoutLocation)
        XCTAssertNil(noLocation.props[kCGImagePropertyGPSDictionary as String], "without location: no GPS dictionary")
        XCTAssertFalse(noLocation.xmpTags.contains("exif:GPSLatitude"))
        XCTAssertNotNil(noLocation.props[kCGImagePropertyExifDictionary as String])
        let none = try written(.none)
        XCTAssertNil(none.props[kCGImagePropertyGPSDictionary as String])
        XCTAssertNil(none.props[kCGImagePropertyExifDictionary as String], "none: EXIF dropped")
        XCTAssertFalse(none.chunks.contains("EXIF") || none.chunks.contains("XMP "), "none: no metadata chunks (\(none.chunks))")
    }

    func testASideTooLargeForWebPIsRefusedWithAClearError() throws {
        let image = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: WebPSupport.maximumDimension + 1, height: 8))
        XCTAssertThrowsError(try PhotoExporter.write(image, format: .webp, quality: 0.8, to: dir.appendingPathComponent("big.webp"))) { error in
            guard case PhotoExportError.tooLargeForFormat(_, .webp, let limit)? = error as? PhotoExportError else { return XCTFail("\(error)") }
            XCTAssertEqual(limit, 16_383)
            XCTAssertTrue((error as? LocalizedError)?.errorDescription?.contains("WebP") ?? false)
        }
    }

    func testErrorsNameThePhotoNotTheTempFile() throws {
        let image = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: WebPSupport.maximumDimension + 1, height: 8))
        let temp = dir.appendingPathComponent("UUID-TEMP.webp")
        XCTAssertThrowsError(try PhotoExporter.write(image, format: .webp, quality: 0.8, to: temp, errorPath: "/photos/IMG_1.jpg")) { error in
            let text = (error as? LocalizedError)?.errorDescription ?? ""
            XCTAssertTrue(text.contains("/photos/IMG_1.jpg"), text)
            XCTAssertFalse(text.contains("UUID-TEMP"), text)
        }
        let failure = PhotoExportError.encoderFailed("/photos/IMG_1.jpg", .webp).errorDescription ?? ""
        XCTAssertTrue(failure.contains("/photos/IMG_1.jpg") && failure.contains("WebP"))
        XCTAssertFalse(failure.contains("size limit"), "an encoder failure is not a size-limit failure")
    }

    func testTheNamingUsesTheWebPExtension() throws {
        let photo = Photo(path: "/tmp/IMG_0001.jpg", filename: "IMG_0001.jpg", importedAt: Date(timeIntervalSince1970: 0))
        let name = try PhotoExporter.destinationBaseName(for: photo, sourceURL: URL(fileURLWithPath: photo.path), format: .webp, template: "{name}", sequenceIndex: 0)
        XCTAssertEqual(name, "IMG_0001")
        XCTAssertEqual(ExportFormat.webp.fileExtension, "webp")
    }

    /// An empty image is an encoder failure naming the photo (not the old size-limit wording, WebP has no size limit).
    func testAnEmptyImageIsAnEncoderFailureNamingThePhoto() {
        let empty = CIImage.empty()
        XCTAssertThrowsError(try PhotoExporter.renderWebP(empty, colorSpace: .sRGB, pathForError: "/photos/a.jpg")) { error in
            guard case PhotoExportError.encoderFailed(let path, let format) = error else { return XCTFail("wrong error: \(error)") }
            XCTAssertEqual(path, "/photos/a.jpg")
            XCTAssertEqual(format, .webp)
            XCTAssertFalse((error as? LocalizedError)?.errorDescription?.contains("file size limit") ?? true)
        }
    }
}

import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

/// Metadata, naming and commit of gain-map files written through the REAL `PhotoExporter.export` (mirrors the 10-bit tests in `HDRExportTests`).
final class GainMapMetadataTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("GainMapMetadataTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func makeSource(bright: Bool = false) throws -> Photo {
        let base = CIImage(color: bright ? CIColor(red: 0.9, green: 0.8, blue: 0.7) : CIColor(red: 0.6, green: 0.3, blue: 0.2)).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 32))
        let cg = try XCTUnwrap(CIContext().createCGImage(base, from: base.extent))
        let url = dir.appendingPathComponent("src.jpg")
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "TestMake"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2024:05:06 07:08:09"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 13.7, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 100.5, kCGImagePropertyGPSLongitudeRef: "E"],
        ]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return Photo(id: 1, path: url.path, filename: "src.jpg", fileSize: nil, importedAt: Date())
    }

    private func export(_ photo: Photo, format: ExportFormat, policy: ExportMetadataPolicy, range: ExportDynamicRange = .gainMap,
                        keywords: [String] = [], info: PhotoInfo = PhotoInfo(), includeInfo: Bool = false, edit: EditState = .identity) async throws -> URL {
        var settings = ExportSettings(format: format, namingTemplate: "gm-\(policy.rawValue)", metadata: policy)
        settings.dynamicRange = range
        settings.includeInfo = includeInfo
        return try await PhotoExporter.export(photo, editState: edit, to: dir, settings: settings, keywords: keywords, info: info)
    }

    private func props(_ url: URL) throws -> [String: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
    }

    private func requireGainMap(_ format: ExportFormat) throws {
        guard #available(macOS 15, *) else { throw XCTSkip("gain maps need macOS 15") }
        // On macOS 15+ a failing probe is a FAILURE here, not a skip (a broken writer would otherwise make every test below skip silently).
        let writable = GainMapSupport.isWritable(for: format)
        XCTAssertTrue(writable, "\(format): the gain-map probe must pass on macOS 15+")
        // One real failure (here and in the round-trip test), not a cascade of encoder errors from every test below.
        guard writable else { throw XCTSkip("\(format): probe failed, already reported above") }
    }

    func testMetadataPoliciesApplyAndNaming() async throws {
        let photo = try makeSource()
        for format in GainMapExport.supportedFormats {
            try requireGainMap(format)
            let all = try await export(photo, format: format, policy: .all)
            XCTAssertEqual(all.pathExtension, format.fileExtension)
            XCTAssertEqual(all.deletingPathExtension().lastPathComponent, "gm-all", "naming template applied, no suffix")
            XCTAssertNotNil(try props(all)[kCGImagePropertyGPSDictionary as String], "\(format): All keeps the location")
            let noLoc = try props(try await export(photo, format: format, policy: .withoutLocation))
            XCTAssertNil(noLoc[kCGImagePropertyGPSDictionary as String], "\(format): without location removes GPS")
            XCTAssertNotNil((noLoc[kCGImagePropertyExifDictionary as String] as? [String: Any])?[kCGImagePropertyExifDateTimeOriginal as String], "\(format)")
            let none = try props(try await export(photo, format: format, policy: .none))
            XCTAssertNil(none[kCGImagePropertyGPSDictionary as String], "\(format)")
            XCTAssertNil((none[kCGImagePropertyExifDictionary as String] as? [String: Any])?[kCGImagePropertyExifDateTimeOriginal as String], "\(format): none allowlist")
            XCTAssertNil((none[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[kCGImagePropertyTIFFMake as String], "\(format)")
        }
    }

    /// An edit that pushes highlights above 1 (a bright source at +2 EV) with keywords, info and the `.all` policy: the COMMITTED file carries
    /// the map AND the metadata.
    func testCommittedFileHasTheMapAndTheMetadata() async throws {
        let photo = try makeSource(bright: true)
        var edit = EditState.identity
        edit.exposureEV = 2
        let info = PhotoInfo(title: "T", caption: "A caption", creator: "Jane", copyright: "(c)")
        for format in GainMapExport.supportedFormats {
            try requireGainMap(format)
            let url = try await export(photo, format: format, policy: .all, keywords: ["alpha"], info: info, includeInfo: true, edit: edit)
            guard #available(macOS 15, *) else { return }
            let data = try Data(contentsOf: url)
            XCTAssertNotNil(GainMapExport.gainMapSize(in: data), "\(format): the committed file has a gain map")
            let iptc = try props(url)[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
            XCTAssertEqual(iptc?[kCGImagePropertyIPTCKeywords as String] as? [String], ["alpha"], "\(format)")
            XCTAssertNotNil(try props(url)[kCGImagePropertyGPSDictionary as String], "\(format): .all keeps GPS")
        }
    }

    func testOrientationIsNotStale() async throws {
        let photo = try makeSource()
        for format in GainMapExport.supportedFormats {
            try requireGainMap(format)
            let plain = try await export(photo, format: format, policy: .withoutLocation, range: .sdr)
            let map = try await export(photo, format: format, policy: .withoutLocation)
            XCTAssertEqual(try props(map)[kCGImagePropertyOrientation as String] as? Int, try props(plain)[kCGImagePropertyOrientation as String] as? Int, "\(format): same Orientation tag as the plain export")
        }
    }

    func testKeywordsAndInfoAreEmbedded() async throws {
        let photo = try makeSource()
        let info = PhotoInfo(title: "A title", caption: "A caption", creator: "Jane", copyright: "(c) 2026")
        for format in GainMapExport.supportedFormats {
            try requireGainMap(format)
            let url = try await export(photo, format: format, policy: .withoutLocation, keywords: ["alpha", "beta"], info: info, includeInfo: true)
            let iptc = try props(url)[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
            XCTAssertEqual(iptc?[kCGImagePropertyIPTCKeywords as String] as? [String], ["alpha", "beta"], "\(format)")
            XCTAssertEqual(iptc?[kCGImagePropertyIPTCCaptionAbstract as String] as? String, "A caption", "\(format)")
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let md = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
            let tag = try XCTUnwrap(CGImageMetadataCopyTagWithPath(md, nil, "dc:subject" as CFString), "\(format)")
            let values = (CGImageMetadataTagCopyValue(tag) as? [CGImageMetadataTag])?.compactMap { CGImageMetadataTagCopyValue($0) as? String }
            XCTAssertEqual(values, ["alpha", "beta"], "\(format)")
            let none = try await export(photo, format: format, policy: .none, keywords: ["alpha"], info: info, includeInfo: true)
            XCTAssertNil((try props(none)[kCGImagePropertyIPTCDictionary as String] as? [String: Any])?[kCGImagePropertyIPTCKeywords as String], "\(format): none drops keywords")
        }
    }

    func testCommitNeverOverwrites() async throws {
        let photo = try makeSource()
        for format in GainMapExport.supportedFormats {
            try requireGainMap(format)
            let first = try await export(photo, format: format, policy: .all)
            let second = try await export(photo, format: format, policy: .all)
            XCTAssertNotEqual(first, second, "\(format): a second export gets its own name")
            XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        }
    }
}

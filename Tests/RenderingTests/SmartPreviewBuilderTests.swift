import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

final class SmartPreviewBuilderTests: XCTestCase {
    private var dir: URL!
    private var store: SmartPreviewStore!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sp-builder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = SmartPreviewStore(directory: dir.appendingPathComponent("store"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A left-red / right-blue gradient fixture so orientation is detectable.
    private func writeImage(
        named name: String, type: UTType, width: Int, height: Int, orientation: Int? = nil, colorSpace: CGColorSpace? = nil
    ) throws -> URL {
        let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let url = dir.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func properties(of url: URL) throws -> [String: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
    }

    func testJPEGIsDownscaledToTheLongEdgeAndWrittenAsDisplayP3HEIC() async throws {
        let source = try writeImage(named: "wide.jpg", type: .jpeg, width: 4000, height: 3000)
        let result = try await SmartPreviewBuilder.build(ownerID: 7, path: source.path, store: store)
        let record = result.record
        XCTAssertEqual(record.longEdge, 2560)
        XCTAssertEqual(record.pixelWidth, 2560)
        XCTAssertEqual(record.pixelHeight, 1920)
        XCTAssertEqual(record.photoId, 7)
        XCTAssertEqual(record.colorSpace, "displayP3")
        XCTAssertEqual(record.decoderVersion, SmartPreviewBuilder.nonRawDecoderTag)
        XCTAssertTrue(record.orientationBaked)
        let file = try XCTUnwrap(store.fileURL(forKey: record.cacheKey))
        XCTAssertTrue(store.isIntact(record))
        let props = try properties(of: file)
        XCTAssertEqual(props[kCGImagePropertyPixelWidth as String] as? Int, 2560)
        let source2 = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source2) as String?, UTType.heic.identifier)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source2, 0, nil))
        let name = try XCTUnwrap(image.colorSpace?.name as String?)
        XCTAssertTrue(name.contains("P3"), "colour space was \(name)")
        // Nothing written beside the original.
        let beside = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(beside, ["store", "wide.jpg"])
    }

    func testASmallPhotoIsNotUpscaled() async throws {
        let source = try writeImage(named: "small.jpg", type: .jpeg, width: 800, height: 600)
        let result = try await SmartPreviewBuilder.build(ownerID: 1, path: source.path, store: store)
        XCTAssertEqual(result.record.pixelWidth, 800)
        XCTAssertEqual(result.record.pixelHeight, 600)
    }

    func testHEICSourceBuilds() async throws {
        let source = try writeImage(named: "in.heic", type: .heic, width: 3200, height: 2000)
        let result = try await SmartPreviewBuilder.build(ownerID: 2, path: source.path, store: store)
        XCTAssertEqual(result.record.longEdge, 2560)
        XCTAssertEqual(result.record.pixelHeight, 1600)
    }

    func testExifOrientationIsBakedIn() async throws {
        // Stored 4000x2000 with orientation 6 (rotate 90 CW): displayed 2000x4000, so the preview must be portrait.
        let source = try writeImage(named: "turned.jpg", type: .jpeg, width: 4000, height: 2000, orientation: 6)
        let result = try await SmartPreviewBuilder.build(ownerID: 3, path: source.path, store: store)
        XCTAssertEqual(result.record.pixelWidth, 1280)
        XCTAssertEqual(result.record.pixelHeight, 2560)
        XCTAssertTrue(result.record.orientationBaked)
        let file = try XCTUnwrap(store.fileURL(forKey: result.record.cacheKey))
        let orientation = try properties(of: file)[kCGImagePropertyOrientation as String] as? Int
        XCTAssertTrue(orientation == nil || orientation == 1, "the preview must not carry a turn tag again (got \(String(describing: orientation)))")
    }

    func testTruncatedJPEGIsRefused() async throws {
        let source = try writeImage(named: "cut.jpg", type: .jpeg, width: 1600, height: 1200)
        let data = try Data(contentsOf: source)
        try data.prefix(data.count / 2).write(to: source)
        do {
            _ = try await SmartPreviewBuilder.build(ownerID: 4, path: source.path, store: store)
            XCTFail("expected a refusal")
        } catch let error as SmartPreviewBuildError {
            XCTAssertEqual(error, .incompleteSource("cut.jpg"))
        }
        XCTAssertTrue(store.storedFiles().isEmpty)
    }

    func testMissingFileThrowsUnreadable() async {
        do {
            _ = try await SmartPreviewBuilder.build(ownerID: 5, path: dir.appendingPathComponent("nope.jpg").path, store: store)
            XCTFail("expected a refusal")
        } catch let error as SmartPreviewBuildError {
            XCTAssertEqual(error, .unreadableSource("nope.jpg"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRebuildAfterTheOriginalChangesGivesADifferentKey() async throws {
        let source = try writeImage(named: "a.jpg", type: .jpeg, width: 1000, height: 800)
        let first = try await SmartPreviewBuilder.build(ownerID: 1, path: source.path, store: store)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: source.path)
        let second = try await SmartPreviewBuilder.build(ownerID: 1, path: source.path, store: store)
        XCTAssertNotEqual(first.record.cacheKey, second.record.cacheKey)
        XCTAssertFalse(second.record.matchesOriginal(fileSize: first.record.fileSize, mtime: first.record.mtime))
    }

    // MARK: Highlight clipping

    private func extendedImage(value: Float, width: Int, height: Int, fractionBright: Double) -> CIImage {
        // Left part at `value` (above range), the rest mid grey, in the app's extended-linear working space.
        let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        var pixels = [Float](repeating: 0, count: width * height * 4)
        let brightColumns = Int(Double(width) * fractionBright)
        for y in 0..<height {
            for x in 0..<width {
                let v: Float = x < brightColumns ? value : 0.5
                let i = (y * width + x) * 4
                pixels[i] = v; pixels[i + 1] = v; pixels[i + 2] = v; pixels[i + 3] = 1
            }
        }
        let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: space)
    }

    func testOverRangeFractionCountsPixelsAboveOne() {
        let none = extendedImage(value: 1.0, width: 64, height: 64, fractionBright: 0.5)
        XCTAssertEqual(SmartPreviewBuilder.overRangeFraction(of: none), 0, accuracy: 0.001)
        let half = extendedImage(value: 2.0, width: 64, height: 64, fractionBright: 0.5)
        XCTAssertEqual(SmartPreviewBuilder.overRangeFraction(of: half), 0.5, accuracy: 0.02)
        let all = extendedImage(value: 4.0, width: 64, height: 64, fractionBright: 1.0)
        XCTAssertEqual(SmartPreviewBuilder.overRangeFraction(of: all), 1.0, accuracy: 0.02)
    }

    func testHEICEncodeClipsHeadroomToWhite() throws {
        let image = extendedImage(value: 3.0, width: 64, height: 64, fractionBright: 0.5)
        let encoded = try SmartPreviewBuilder.encode(image, quality: .standard, store: store)
        defer { try? FileManager.default.removeItem(at: encoded.tempURL) }
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(encoded.tempURL as CFURL, nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let rowBytes = context.bytesPerRow
        let leftRed = Int(bytes[10 * rowBytes + 8 * 4])
        let rightRed = Int(bytes[10 * rowBytes + 56 * 4])
        // Both halves exist and the over-range half is at most 255: the headroom is gone, so it is not distinguishable from 1.0.
        XCTAssertGreaterThanOrEqual(leftRed, 250)
        XCTAssertLessThan(rightRed, 200)
    }
}

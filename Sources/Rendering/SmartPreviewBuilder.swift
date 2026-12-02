import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

enum SmartPreviewBuildError: LocalizedError, Equatable {
    case unreadableSource(String)
    case incompleteSource(String)
    case decodeFailed(String)
    case encodeFailed

    var errorDescription: String? {
        switch self {
        case .unreadableSource(let name): return "Couldn't read \"\(name)\", so no Smart Preview was made."
        case .incompleteSource(let name): return "\"\(name)\" looks cut off (an incomplete or damaged file), so no Smart Preview was made."
        case .decodeFailed(let name): return "Couldn't decode \"\(name)\", so no Smart Preview was made."
        case .encodeFailed: return "Couldn't write the Smart Preview."
        }
    }
}

struct SmartPreviewBuildResult: Sendable, Equatable {
    var record: SmartPreviewRecord
    /// Fraction of the preview's pixels with a colour channel ABOVE 1.0 in the app's working space (extended linear sRGB)
    /// BEFORE encoding: those values are lost, the HEIC stores 8 bits per channel with no headroom. For a RAW with highlight
    /// headroom this is real clipping; for a wide-gamut JPEG it also counts saturated colours that are out of sRGB but inside
    /// Display P3, so it overstates there.
    var overRangeFraction: Double
}

/// Builds the cached preview of one photo (`SmartPreviewRecord`). Reads the original, never writes beside it: the only file
/// written is the preview inside `SmartPreviewStore`'s folder. The caller saves the returned record
/// (`CatalogDatabase.saveSmartPreview`); this type does not touch the catalog.
///
/// Pipeline: `RawDecoder.decode` at IDENTITY edit settings (a RAW therefore goes through `RenderGate` exactly like every other
/// RAW decode, at the camera's default decoder version, which is recorded as `decoderVersion`) -> `ProxyBuilder.build`
/// (Lanczos to the long edge, one realised extended-linear half-float buffer, also gated) -> HEIC in Display P3, 8 bit,
/// quality `SmartPreviewQuality.compressionQuality`. EXIF orientation is applied by the decoder, so the pixels are upright
/// and `orientationBaked` is true. A photo smaller than the long edge is not upscaled.
enum SmartPreviewBuilder {
    /// The `decoderVersion` recorded for a non-RAW source (ImageIO decode has no version of its own).
    static let nonRawDecoderTag = "imageio"

    static func build(
        ownerID: Int64, path: String, quality: SmartPreviewQuality = .standard, longEdgeOverride: Int? = nil,
        store: SmartPreviewStore, now: Date = Date()
    ) async throws -> SmartPreviewBuildResult {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date
        else { throw SmartPreviewBuildError.unreadableSource(name) }
        if SourceIntegrity.verdict(forFileAt: url) == .truncated { throw SmartPreviewBuildError.incompleteSource(name) }

        var decoderVersion = nonRawDecoderTag
        if RawDecoder.isRaw(url) {
            decoderVersion = await RawDecoder.currentDefaultDecoderVersion(of: url) ?? "raw-unknown"
        }
        guard let decoded = await RawDecoder.decode(contentsOf: url, editState: .identity) else {
            throw SmartPreviewBuildError.decodeFailed(name)
        }
        let longEdge = max(decoded.extent.width, decoded.extent.height)
        guard longEdge.isFinite, longEdge > 0, !decoded.extent.isInfinite else { throw SmartPreviewBuildError.decodeFailed(name) }
        let scale = min(1, CGFloat(longEdgeOverride ?? quality.longEdge) / longEdge)
        guard let proxy = await ProxyBuilder.build(decoded, scale: scale) else { throw SmartPreviewBuildError.decodeFailed(name) }

        let encoded = try encode(proxy, quality: quality, store: store)
        let key = SmartPreviewRecord.cacheKey(
            path: path, fileSize: size, mtime: modified.timeIntervalSince1970,
            formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: decoderVersion
        )
        let data = try Data(contentsOf: encoded.tempURL)
        defer { try? FileManager.default.removeItem(at: encoded.tempURL) }
        do { try store.write(data, forKey: key) } catch { throw SmartPreviewBuildError.encodeFailed }
        let record = SmartPreviewRecord(
            photoId: ownerID, cacheKey: key, fileSize: size, mtime: modified.timeIntervalSince1970,
            pixelWidth: encoded.width, pixelHeight: encoded.height, longEdge: max(encoded.width, encoded.height),
            formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: decoderVersion, colorSpace: "displayP3",
            bytes: Int64(data.count), orientationBaked: true, builtAt: now
        )
        return SmartPreviewBuildResult(record: record, overRangeFraction: overRangeFraction(of: proxy))
    }

    /// Writes `image` (already at its final size, opaque or not) as an HEIC in Display P3 to a temp file inside `store`'s
    /// folder. Internal for tests, which feed it a synthetic extended-range image.
    static func encode(
        _ image: CIImage, quality: SmartPreviewQuality, store: SmartPreviewStore
    ) throws -> (tempURL: URL, width: Int, height: Int) {
        let extent = image.extent.integral
        guard extent.width >= 1, extent.height >= 1, extent.width < CGFloat(Int32.max) else { throw SmartPreviewBuildError.encodeFailed }
        let fm = FileManager.default
        try? fm.createDirectory(at: store.temporaryDirectory, withIntermediateDirectories: true)
        let temp = store.temporaryDirectory.appendingPathComponent(".building-\(UUID().uuidString).heic")
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        do {
            try PhotoExporter.context.writeHEIFRepresentation(
                of: image.settingAlphaOne(in: extent), to: temp, format: .RGBA8, colorSpace: p3,
                options: [.init(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality.compressionQuality]
            )
        } catch {
            try? fm.removeItem(at: temp)
            throw SmartPreviewBuildError.encodeFailed
        }
        return (temp, Int(extent.width), Int(extent.height))
    }

    /// Fraction (0...1) of pixels with any channel above 1.0: exceed amounts are scaled up and clamped to a 0/1 mask whose
    /// average is read back (alpha is opaque, so the colour-matrix family's implicit premultiply does nothing here).
    static func overRangeFraction(of image: CIImage) -> Double {
        let extent = image.extent
        guard extent.width >= 1, extent.height >= 1, !extent.isInfinite else { return 0 }
        let opaque = image.settingAlphaOne(in: extent)
        let shift = CIFilter.colorMatrix()
        shift.inputImage = opaque
        shift.rVector = CIVector(x: 1, y: 0, z: 0, w: 0)
        shift.gVector = CIVector(x: 0, y: 1, z: 0, w: 0)
        shift.bVector = CIVector(x: 0, y: 0, z: 1, w: 0)
        shift.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        shift.biasVector = CIVector(x: -1, y: -1, z: -1, w: 0)
        guard let shifted = shift.outputImage else { return 0 }
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = shifted
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        guard let excess = clamp.outputImage else { return 0 }
        // mask = clamp(1000 * (r' + g' + b')) copied to every channel, so the average of any channel is the fraction.
        let merge = CIFilter.colorMatrix()
        merge.inputImage = excess
        let row = CIVector(x: 1000, y: 1000, z: 1000, w: 0)
        merge.rVector = row
        merge.gVector = row
        merge.bVector = row
        merge.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        merge.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        guard let summed = merge.outputImage else { return 0 }
        let clamp2 = CIFilter.colorClamp()
        clamp2.inputImage = summed
        clamp2.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        clamp2.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        guard let mask = clamp2.outputImage else { return 0 }
        let average = CIFilter.areaAverage()
        average.inputImage = mask
        average.extent = extent
        guard let one = average.outputImage else { return 0 }
        var pixel = [Float](repeating: 0, count: 4)
        PhotoExporter.context.render(
            one, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        )
        return Double(min(1, max(0, pixel[0])))
    }
}

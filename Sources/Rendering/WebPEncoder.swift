import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import libwebp

/// WebP export. ImageIO cannot WRITE WebP on any macOS (it only reads it; checked on macOS 27; D111 in IMPROVEMENTS.md), so the
/// encoder is Google's libwebp (BSD-3-Clause, linked through the `libwebp` Swift package: see ThirdPartyNotices.md). The
/// pixels come from the same Core Image render the other formats use, so colour management, resize, sharpening and watermark
/// are untouched; only the last step (bytes) differs.
enum WebPSupport {
    /// The format's own hard limit on either side, in pixels (VP8 frame header: 14 bits).
    static let maximumDimension = 16_383

    /// libwebp's `method` (0 fastest ... 6 slowest/smallest). Method 4 is libwebp's own default; the spike timings per method are in D111 in IMPROVEMENTS.md.
    /// Quality 100% is still LOSSY: this writer never uses libwebp's lossless mode.
    static let method: Int32 = 4

    /// True when the linked encoder really produces a file ImageIO reads back (a tiny encode and decode). With the encoder linked
    /// this is always true; it exists so a broken link or a future change turns the option off instead of failing every export.
    static let isWritable: Bool = probe()

    static func probe(encode: () -> Data? = { realEncode() }) -> Bool {
        guard let data = encode(), let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        return image.width == 16 && image.height == 16
    }

    private static func realEncode() -> Data? {
        var pixels = [UInt8](repeating: 200, count: 16 * 16 * 4)
        return try? WebPEncoder.encodeBitmap(&pixels, width: 16, height: 16, bytesPerRow: 64, quality: 0.8)
    }
}

enum WebPEncodeError: Error, Equatable {
    case badDimensions
    case tooLarge
    case encoderFailed(Int32)
    case muxFailed
}

enum WebPEncoder {
    /// Encodes non-premultiplied RGBA8 pixels. `quality` is 0...1 (the Export slider) mapped to libwebp's 0...100. An opaque image
    /// is written without an alpha plane (libwebp drops a fully opaque one by itself); transparency is kept, unlike JPEG/HEIC/AVIF.
    /// Sharp YUV is on (libwebp's option against colour bleed from 4:2:0 subsampling on saturated edges); it costs time, numbers in D111
    /// in IMPROVEMENTS.md. Quality 100% is still lossy.
    static func encodeBitmap(
        _ pixels: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int, quality: CGFloat,
        method: Int32 = WebPSupport.method, sharpYUV: Bool = true
    ) throws -> Data {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { throw WebPEncodeError.badDimensions }
        guard width <= WebPSupport.maximumDimension, height <= WebPSupport.maximumDimension else { throw WebPEncodeError.tooLarge }
        var config = WebPConfig()
        let q = Float(min(max(quality, 0), 1) * 100)
        guard WebPConfigPreset(&config, WEBP_PRESET_DEFAULT, q) != 0 else { throw WebPEncodeError.encoderFailed(0) }
        config.method = method
        config.thread_level = 1
        config.use_sharp_yuv = sharpYUV ? 1 : 0
        guard WebPValidateConfig(&config) != 0 else { throw WebPEncodeError.encoderFailed(0) }

        var picture = WebPPicture()
        guard WebPPictureInit(&picture) != 0 else { throw WebPEncodeError.encoderFailed(0) }
        defer { WebPPictureFree(&picture) }
        picture.width = Int32(width)
        picture.height = Int32(height)
        picture.use_argb = 1
        guard WebPPictureImportRGBA(&picture, pixels, Int32(bytesPerRow)) != 0 else { throw WebPEncodeError.encoderFailed(picture.error_code.rawValue.signedInt) }

        var writer = WebPMemoryWriter()
        WebPMemoryWriterInit(&writer)
        defer { WebPMemoryWriterClear(&writer) }
        let ok: Bool = withUnsafeMutablePointer(to: &writer) { writerPointer in
            picture.writer = WebPMemoryWrite
            picture.custom_ptr = UnsafeMutableRawPointer(writerPointer)
            return WebPEncode(&config, &picture) != 0
        }
        guard ok, let bytes = writer.mem, writer.size > 0 else { throw WebPEncodeError.encoderFailed(picture.error_code.rawValue.signedInt) }
        return Data(bytes: bytes, count: writer.size)
    }

    /// Converts premultiplied RGBA8 to straight alpha in place (what libwebp's RGBA import expects). Opaque pixels are untouched.
    static func unpremultiply(_ pixels: inout [UInt8]) {
        pixels.withUnsafeMutableBufferPointer { buffer in
            var index = 0
            while index + 3 < buffer.count {
                let alpha = Int(buffer[index + 3])
                if alpha != 255 {
                    if alpha == 0 {
                        buffer[index] = 0; buffer[index + 1] = 0; buffer[index + 2] = 0
                    } else {
                        for channel in 0..<3 { buffer[index + channel] = UInt8(min(255, (Int(buffer[index + channel]) * 255 + alpha / 2) / alpha)) }
                    }
                }
                index += 4
            }
        }
    }

    /// Adds the colour profile and metadata as WebP chunks (`ICCP`, `EXIF`, `XMP `) through libwebpmux. Returns `webp` unchanged
    /// when there is nothing to add; nil when the mux step fails.
    static func addingChunks(to webp: Data, icc: Data?, exif: Data?, xmp: Data?) -> Data? {
        let chunks: [(String, Data)] = [("ICCP", icc), ("EXIF", exif), ("XMP ", xmp)].compactMap { name, data in
            guard let data, !data.isEmpty else { return nil }
            return (name, data)
        }
        guard !chunks.isEmpty else { return webp }
        var input = WebPData()
        WebPDataInit(&input)
        return webp.withUnsafeBytes { raw -> Data? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            input.bytes = base
            input.size = webp.count
            guard let mux = WebPMuxCreate(&input, 1) else { return nil } // copy_data = 1: `webp` need not outlive the mux
            defer { WebPMuxDelete(mux) }
            for (name, data) in chunks {
                let ok: Bool = data.withUnsafeBytes { chunkRaw in
                    guard let chunkBase = chunkRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
                    var chunk = WebPData(bytes: chunkBase, size: data.count)
                    return WebPMuxSetChunk(mux, name, &chunk, 1) == WEBP_MUX_OK
                }
                if !ok { return nil }
            }
            var assembled = WebPData()
            WebPDataInit(&assembled)
            defer { WebPDataClear(&assembled) }
            guard WebPMuxAssemble(mux, &assembled) == WEBP_MUX_OK, let bytes = assembled.bytes, assembled.size > 0 else { return nil }
            return Data(bytes: bytes, count: assembled.size)
        }
    }
}

private extension UInt32 {
    var signedInt: Int32 { Int32(truncatingIfNeeded: self) }
}

/// Turns the image's metadata properties (already filtered by the export's metadata policy) into the raw EXIF and XMP chunk
/// payloads a WebP file takes. Limit: only the STANDARD XMP packet (one APP1 segment, at most 64 KB) is copied; the
/// Extended-XMP part JPEG uses beyond 64 KB (further APP1 segments) is not reassembled and is dropped. Whether ImageIO emits one for realistic
/// keyword/caption sizes was not tested. ImageIO has no WebP writer, but it does write JPEG: the properties are written into a tiny JPEG
/// (so ImageIO's own EXIF / XMP generation, including the IPTC keywords mirrored to `dc:subject`, is reused exactly) and the
/// APP1 segments are cut out of it.
enum WebPMetadata {
    struct Chunks: Equatable {
        var exif: Data?
        var xmp: Data?
    }

    static func chunks(from properties: [String: Any], pixelWidth: Int, pixelHeight: Int) -> Chunks {
        var props = properties
        props[kCGImagePropertyPixelWidth as String] = nil
        props[kCGImagePropertyPixelHeight as String] = nil
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = context.makeImage() else { return Chunks() }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return Chunks() }
        CGImageDestinationAddImage(destination, image, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return Chunks() }
        var result = segments(inJPEG: data as Data)
        // ImageIO fills the EXIF pixel-dimension tags from the 1 x 1 carrier; they are patched to the real size. An EXIF block is
        // only kept when the properties carried EXIF, TIFF or GPS data: with none of them ImageIO still writes a bare block (just
        // those dimensions), which would break the promise of `ExportMetadataPolicy.none`.
        let hasEXIFSource = [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary]
            .contains { props[$0 as String] != nil }
        if hasEXIFSource, let exif = result.exif {
            result.exif = patchingPixelDimensions(inTIFF: exif, width: pixelWidth, height: pixelHeight)
        } else {
            result.exif = nil
        }
        return result
    }

    /// Rewrites the EXIF `PixelXDimension` (0xA002) and `PixelYDimension` (0xA003) values in a TIFF block (`II`/`MM`). Only entries
    /// with a count of 1 are touched; the value is stored as a LONG, which fits the 4-byte inline slot whatever its old type was.
    /// A block that does not parse is returned as it is.
    static func patchingPixelDimensions(inTIFF tiff: Data, width: Int, height: Int) -> Data {
        var bytes = [UInt8](tiff)
        guard bytes.count >= 8 else { return tiff }
        let little: Bool
        switch (bytes[0], bytes[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return tiff
        }
        func u16(_ at: Int) -> Int? {
            guard at >= 0, at + 2 <= bytes.count else { return nil }
            return little ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : Int(bytes[at]) << 8 | Int(bytes[at + 1])
        }
        func u32(_ at: Int) -> Int? {
            guard at >= 0, at + 4 <= bytes.count else { return nil }
            let b = bytes[at..<at + 4].map(Int.init)
            return little ? b[0] | b[1] << 8 | b[2] << 16 | b[3] << 24 : b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3]
        }
        func put(_ value: Int, size: Int, at: Int) {
            for i in 0..<size {
                let shift = 8 * (little ? i : size - 1 - i)
                bytes[at + i] = UInt8((value >> shift) & 0xFF)
            }
        }
        /// Calls `visit` with the entry offset of every entry of the IFD at `offset`.
        func entries(of offset: Int, _ visit: (Int, Int) -> Void) {
            guard let count = u16(offset), offset + 2 + count * 12 <= bytes.count else { return }
            for index in 0..<count { let entry = offset + 2 + index * 12; if let tag = u16(entry) { visit(tag, entry) } }
        }
        guard let ifd0 = u32(4) else { return tiff }
        var exifIFD: Int?
        entries(of: ifd0) { tag, entry in if tag == 0x8769 { exifIFD = u32(entry + 8) } }
        guard let exifIFD else { return tiff }
        entries(of: exifIFD) { tag, entry in
            guard tag == 0xA002 || tag == 0xA003, u32(entry + 4) == 1 else { return }
            put(4, size: 2, at: entry + 2) // type LONG
            put(tag == 0xA002 ? width : height, size: 4, at: entry + 8)
        }
        return Data(bytes)
    }

    private static let exifPrefix = Data("Exif\0\0".utf8)
    private static let xmpPrefix = Data("http://ns.adobe.com/xap/1.0/\0".utf8)

    /// Walks the JPEG's marker segments up to the start of scan and returns the first EXIF payload (the TIFF block, without the
    /// `Exif\0\0` prefix, which the WebP chunk does not carry) and the first standard XMP packet (without its namespace header).
    static func segments(inJPEG jpeg: Data) -> Chunks {
        let bytes = [UInt8](jpeg)
        var result = Chunks()
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return result }
        var index = 2
        while index + 4 <= bytes.count, bytes[index] == 0xFF {
            let marker = bytes[index + 1]
            if marker == 0xDA || marker == 0xD9 { break } // scan data / end: no more metadata segments
            if marker == 0xFF { index += 1; continue }    // fill byte
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            let start = index + 4, end = index + 2 + length
            guard length >= 2, end <= bytes.count else { break }
            if marker == 0xE1 {
                let payload = Data(bytes[start..<end])
                if result.exif == nil, payload.starts(with: exifPrefix) {
                    result.exif = payload.dropFirst(exifPrefix.count).isEmpty ? nil : Data(payload.dropFirst(exifPrefix.count))
                } else if result.xmp == nil, payload.starts(with: xmpPrefix) {
                    result.xmp = Data(payload.dropFirst(xmpPrefix.count))
                }
            }
            index = end
        }
        return result
    }
}

import AppKit
import CoreImage
import ImageIO
import Metal
import QuartzCore
import XCTest
@testable import PhotoApp

/// PERMANENT probes for HDR editing/output feasibility. Every test PRINTS its findings with a `PROBE` prefix and asserts only what holds on any
/// machine; anything that needs an HDR display or a newer OS than the deployment target (macOS 14) is guarded and says so.
final class HDRProbeTests: XCTestCase {
    private let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private func makeContext() throws -> (MTLDevice, CIContext) {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "no Metal device")
        let ctx = CIContext(mtlDevice: device, options: [.workingColorSpace: linearSRGB, .workingFormat: CIFormat.RGBAh])
        return (device, ctx)
    }

    private static func half(_ h: UInt16) -> Float {
        let s: Float = (h & 0x8000) != 0 ? -1 : 1
        let e = Int((h >> 10) & 0x1F), m = Float(h & 0x3FF)
        if e == 0 { return s * m / 1024 * powf(2, -14) }
        if e == 31 { return m == 0 ? s * .infinity : .nan }
        return s * (1 + m / 1024) * powf(2, Float(e - 15))
    }

    /// Renders into an `.rgba16Float` texture and returns RGBA floats (row-major, `width`x`height`).
    private func renderToHalfTexture(_ image: CIImage, device: MTLDevice, ctx: CIContext, width: Int, height: Int, colorSpace: CGColorSpace) throws -> [Float] {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .shared
        let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let cb = try XCTUnwrap(queue.makeCommandBuffer())
        ctx.render(image, to: tex, commandBuffer: cb, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
        cb.commit()
        cb.waitUntilCompleted()
        var raw = [UInt16](repeating: 0, count: width * height * 4)
        tex.getBytes(&raw, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return raw.map(Self.half)
    }

    private func constant(_ v: CGFloat) -> CIImage {
        CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: linearSRGB)!).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
    }

    /// Horizontal ramp of grey, linear 0...`peak`, as an extended-linear-sRGB CIImage.
    private func ramp(width: Int, height: Int, peak: Float) -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let v = peak * Float(x) / Float(width - 1)
            let i = (y * width + x) * 4
            px[i] = v; px[i + 1] = v; px[i + 2] = v
        } }
        return CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linearSRGB)
    }

    // MARK: 1 screen probe
    func testSpike1ScreenProbe() throws {
        let screens = NSScreen.screens
        print("PROBE S1 screens: \(screens.count)")
        if screens.isEmpty { print("PROBE S1 no screens visible to the test host (no window server access?); display EDR values not testable here") }
        for (i, s) in screens.enumerated() {
            print("PROBE S1 screen \(i) '\(s.localizedName)' maxEDR=\(s.maximumExtendedDynamicRangeColorComponentValue) maxPotentialEDR=\(s.maximumPotentialExtendedDynamicRangeColorComponentValue) maxReferenceEDR=\(s.maximumReferenceExtendedDynamicRangeColorComponentValue)")
        }
        let layer = CAMetalLayer()
        layer.pixelFormat = .rgba16Float
        layer.wantsExtendedDynamicRangeContent = true
        layer.colorspace = linearP3
        print("PROBE S1 CAMetalLayer wantsEDR=\(layer.wantsExtendedDynamicRangeContent) pixelFormat=\(layer.pixelFormat.rawValue) (rgba16Float=\(MTLPixelFormat.rgba16Float.rawValue)) colorspace=\(layer.colorspace?.name as String? ?? "nil")")
        XCTAssertEqual(layer.pixelFormat, .rgba16Float)
    }

    // MARK: 2 render-through
    func testSpike2RenderThrough() throws {
        let (device, ctx) = try makeContext()
        for v: CGFloat in [0.5, 3.0] {
            for (name, cs) in [("extendedLinearDisplayP3", linearP3), ("extendedLinearSRGB", linearSRGB), ("sRGB", sRGB)] as [(String, CGColorSpace)] {
                let px = try renderToHalfTexture(constant(v), device: device, ctx: ctx, width: 8, height: 8, colorSpace: cs)
                print("PROBE S2 input linear \(v) -> \(name) texture RGBA = \(px[0]) \(px[1]) \(px[2]) \(px[3])")
                // Measured: an sRGB-tagged render into a HALF-FLOAT texture does NOT clamp: it applies the extended sRGB transfer curve (3.0 -> 1.6123).
                if name == "sRGB", v == 3.0 { XCTAssertGreaterThan(px[0], 1.0, "extended sRGB encoding keeps >1 values in a half-float target") }
                if name == "extendedLinearSRGB" { XCTAssertEqual(px[0], Float(v), accuracy: 0.01) }
            }
        }
    }

    // MARK: 3 HEIC10
    private func inspect(_ data: Data, label: String, ctx: CIContext) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { print("PROBE \(label) CGImageSource failed"); return }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        print("PROBE \(label) bytes=\(data.count) type=\(CGImageSourceGetType(src) as String? ?? "?") depth=\(props[kCGImagePropertyDepth] ?? "nil") profile=\(props[kCGImagePropertyProfileName] ?? "nil") cgBitsPerComponent=\(cg?.bitsPerComponent ?? 0) cgSpace=\(cg?.colorSpace?.name as String? ?? "nil") usesITUR2100TF=\(cg?.colorSpace.map { CGColorSpaceUsesITUR_2100TF($0) } ?? false) floatComponents=\(cg.map { $0.bitmapInfo.contains(.floatComponents) } ?? false)")
        if let cg {
            let ci = CIImage(cgImage: cg)
            var px = [Float](repeating: 0, count: 4)
            let w = Int(ci.extent.width)
            var maxV: Float = 0
            for x in stride(from: 0, to: w, by: max(1, w / 64)) + [w - 1] {
                ctx.render(ci, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: ci.extent.minX + CGFloat(x), y: ci.extent.minY, width: 1, height: 1), format: .RGBAf, colorSpace: linearSRGB)
                maxV = max(maxV, px[0])
            }
            print("PROBE \(label) largest decoded linear (extendedLinearSRGB) value over the ramp = \(maxV)")
        }
    }

    func testSpike3HEIC10Export() throws {
        let (_, ctx) = try makeContext()
        let img = ramp(width: 256, height: 16, peak: 4.0)
        for (name, cs) in [("PQ", CGColorSpace(name: CGColorSpace.itur_2100_PQ)), ("HLG", CGColorSpace(name: CGColorSpace.itur_2100_HLG))] {
            guard let cs else { print("PROBE S3 \(name) colour space unavailable"); continue }
            do {
                let data = try ctx.heif10Representation(of: img, colorSpace: cs, options: [:])
                inspect(data, label: "S3 HEIC10 \(name)", ctx: ctx)
                XCTAssertGreaterThan(data.count, 100)
            } catch {
                print("PROBE S3 HEIC10 \(name) threw \(error)")
            }
        }
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3), let data = try? ctx.heifRepresentation(of: img, format: .RGBA8, colorSpace: p3, options: [:]) {
            inspect(data, label: "S3 HEIC8 displayP3 (SDR comparison)", ctx: ctx)
        }
    }

    // MARK: 4 gain map
    private func auxTypes(_ data: Data, label: String) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { print("PROBE \(label) no source"); return }
        var candidates: [(String, CFString)] = [("HDRGainMap", kCGImageAuxiliaryDataTypeHDRGainMap)]
        if #available(macOS 15.0, *) { candidates.append(("ISOGainMap", kCGImageAuxiliaryDataTypeISOGainMap)) }
        var found: [String] = []
        for (n, t) in candidates {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, t) as? [CFString: Any] {
                let desc = info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any]
                found.append("\(n) present (description keys \(desc?.keys.sorted() ?? []), metadata \(info[kCGImageAuxiliaryDataInfoMetadata] != nil))")
            } else { found.append("\(n) absent") }
        }
        print("PROBE \(label) bytes=\(data.count) aux: \(found.joined(separator: "; "))")
    }

    func testSpike4GainMap() throws {
        let (_, ctx) = try makeContext()
        let hdr = ramp(width: 128, height: 16, peak: 4.0)
        let sdr = ramp(width: 128, height: 16, peak: 1.0)
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        print("PROBE S4 OS = \(ProcessInfo.processInfo.operatingSystemVersionString); results are for THIS OS only; macOS 14 behaviour of the .hdrImage option is not testable here")
        do { auxTypes(try XCTUnwrap(ctx.jpegRepresentation(of: sdr, colorSpace: p3, options: [:])), label: "S4 JPEG plain (control)") } catch { print("PROBE S4 control failed \(error)") }
        guard #available(macOS 15.0, *) else {
            print("PROBE S4 CIImageRepresentationOption.hdrImage is macOS 15+: on macOS 14 the gain-map writer API does not exist (compile-time availability, confirmed by the compiler)")
            return
        }
        let opt: [CIImageRepresentationOption: Any] = [.hdrImage: hdr]
        do { auxTypes(try XCTUnwrap(ctx.jpegRepresentation(of: sdr, colorSpace: p3, options: opt)), label: "S4 JPEG+hdrImage") } catch { print("PROBE S4 JPEG+hdrImage failed \(error)") }
        do { auxTypes(try XCTUnwrap(ctx.heifRepresentation(of: sdr, format: .RGBA8, colorSpace: p3, options: opt)), label: "S4 HEIC+hdrImage") } catch { print("PROBE S4 HEIC+hdrImage failed \(error)") }
    }

    // MARK: 5 zero-regression
    func testSpike5ZeroRegressionReadback() throws {
        let (device, ctx) = try makeContext()
        let w = 256, h = 32
        var px = [Float](repeating: 1, count: w * h * 4)
        let patches: [(Float, Float, Float)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0), (0, 1, 1), (1, 0, 1), (0.2, 0.5, 0.8), (0.9, 0.3, 0.1)]
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            if y >= h / 2, x >= w - 64 {
                let p = patches[(x - (w - 64)) / 8]
                px[i] = p.0; px[i + 1] = p.1; px[i + 2] = p.2
            } else {
                let v = Float(x) / Float(w - 1)
                px[i] = v; px[i + 1] = v; px[i + 2] = v
            }
        } }
        let src = CIImage(bitmapData: Data(bytes: px, count: px.count * 4), bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: linearSRGB)
        let current = try renderToHalfTexture(src, device: device, ctx: ctx, width: w, height: h, colorSpace: sRGB)
        let edr = try renderToHalfTexture(src, device: device, ctx: ctx, width: w, height: h, colorSpace: linearP3)
        let edrData = edr.withUnsafeBufferPointer { Data(buffer: $0) }
        let edrImage = CIImage(bitmapData: edrData, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: linearP3)
        let back = try renderToHalfTexture(edrImage, device: device, ctx: ctx, width: w, height: h, colorSpace: sRGB)
        var maxD = [Float](repeating: 0, count: 3), sumD = [Float](repeating: 0, count: 3)
        // A texture read-back is bottom-up relative to bitmap input, so feeding it back in as a bitmap flips it vertically: compare against the flipped row.
        for y in 0..<h { for x in 0..<w { for c in 0..<3 {
            let d = abs(current[(y * w + x) * 4 + c] - back[((h - 1 - y) * w + x) * 4 + c])
            maxD[c] = max(maxD[c], d); sumD[c] += d
        } } }
        let mean = sumD.map { $0 / Float(w * h) }
        print("PROBE S5 sRGB-layer path vs EDR(extendedLinearP3)->sRGB, abs diff on sRGB-encoded 0..1: max R/G/B = \(maxD), mean R/G/B = \(mean)")
        print("PROBE S5 max diff in 8-bit steps = \(maxD.map { $0 * 255 })")
        // Bound = ONE 8-bit display step (1/255). Measured max on this OS 0.00105 (about 2.2 half-float ulps near 1.0, ulp = 2^-11 = 0.000488):
        // about 3.7x of margin for GPU rounding differences, and a real regression of one display level or more fails.
        XCTAssertLessThan(maxD.max() ?? 1, 1.0 / 255.0, "the SDR picture through the extended-linear P3 path must stay within one 8-bit step of the current path")
    }
}

import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

/// Focus stacking on a synthetic scene with KNOWN per-frame focus: a world of small bright/dark blobs split by a wavy boundary into three depth
/// bands; frame k is sharp in band k and blurred (exactly, blobs widen) in the others; frames also carry focus-breathing (scale) and a shift so alignment
/// is exercised. The `PROBE` prints are the measured numbers (the parent quotes them in IMPROVEMENTS.md).
final class FocusStackMergerTests: XCTestCase {
    private static let w = 600, h = 400
    private static let blurPerDepthStep: Float = 2.2
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("focus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    // MARK: Fixture

    private struct Blob { var x: Float; var y: Float; var size: Float; var amp: Float }
    private static let blobs: [Blob] = {
        var s: UInt64 = 0x51ACC0FFEE
        func next() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float((s >> 33) & 0xFFFF) / 65535 }
        // Fine detail (blurred away out of focus) plus coarser structure (survives the blur), like a real scene: registration needs the coarse part.
        let fine = (0..<2600).map { _ in Blob(x: next() * 640 - 20, y: next() * 440 - 20, size: 1.4 + next() * 2.2, amp: (next() - 0.5) * 0.7) }
        let coarse = (0..<260).map { _ in Blob(x: next() * 640 - 20, y: next() * 440 - 20, size: 7 + next() * 12, amp: (next() - 0.5) * 0.5) }
        return fine + coarse
    }()

    /// Depth band (0, 1, 2) of a world point; the boundaries wave with y so a seam is not a straight column.
    private static func depth(_ x: Float, _ y: Float) -> Int {
        let wave = 22 * sin(y / 37)
        return x + wave < 200 ? 0 : (x + wave < 400 ? 1 : 2)
    }

    /// Linear luminance image (row-major) of the scene as seen by frame `focus` (the depth band in focus) through scale `scale` about the centre and shift (dx, dy).
    /// `focus == nil` renders everything sharp (the all-in-focus truth).
    private static func render(focus: Int?, scale: Float, dx: Float, dy: Float) -> [Float] {
        var img = [Float](repeating: 0.4, count: w * h)
        let cx = Float(w) / 2, cy = Float(h) / 2
        for b in blobs {
            let d = depth(b.x, b.y)
            let sigma = focus.map { blurPerDepthStep * Float(abs(d - $0)) } ?? 0
            let size = sqrt(b.size * b.size + 2 * sigma * sigma) * scale
            let amp = b.amp * (b.size * b.size) / (b.size * b.size + 2 * sigma * sigma)
            let px = (b.x - cx) * scale + cx + dx, py = (b.y - cy) * scale + cy + dy
            let r = Int((3 * size).rounded(.up))
            let y0 = max(0, Int(py) - r), y1 = min(h - 1, Int(py) + r), x0 = max(0, Int(px) - r), x1 = min(w - 1, Int(px) + r)
            guard y0 <= y1, x0 <= x1 else { continue }
            for y in y0...y1 {
                for x in x0...x1 {
                    let q = ((Float(x) + 0.5 - px) * (Float(x) + 0.5 - px) + (Float(y) + 0.5 - py) * (Float(y) + 0.5 - py)) / (size * size)
                    if q < 9 { img[y * w + x] += amp * exp(-q) }
                }
            }
        }
        return img
    }

    private static let breathing: [(scale: Float, dx: Float, dy: Float)] = [(0.994, -2.5, 1.5), (1, 0, 0), (1.006, 2, -1.5)]

    /// Writes `lum` (a `width x height` linear luminance image) as `name`: PNG, or (`.jpg`) JPEG with an EXIF capture time `exifSecond` seconds after 10:00:00.
    private func writeFrame(_ lum: [Float], as name: String, width: Int = FocusStackMergerTests.w, height: Int = FocusStackMergerTests.h, exifSecond: Int? = nil) throws -> URL {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let v = min(max(lum[i], 0), 1)
            let tint: [Float] = [1, 0.92, 0.84]
            for c in 0..<3 { rgba[i * 4 + c] = UInt8((HDRMergeMath.srgbEncode(min(v * tint[c], 1)) * 255).rounded()) }
        }
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: Data(rgba) as CFData)!,
                                          decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let url = folder.appendingPathComponent(name)
        let isJPEG = name.hasSuffix(".jpg")
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, (isJPEG ? UTType.jpeg : UTType.png).identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [:]
        if isJPEG {
            properties[kCGImageDestinationLossyCompressionQuality] = 1.0
            if let exifSecond { properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: String(format: "2024:05:01 10:00:%02d", exifSecond)] }
        }
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    private func writeStack(count: Int = 3) throws -> [URL] {
        try (0..<count).map { k in
            let g = Self.breathing[k]
            return try writeFrame(Self.render(focus: k, scale: g.scale, dx: g.dx, dy: g.dy), as: "frame\(k).png")
        }
    }

    private func readLuma(_ url: URL) async throws -> (luma: [Float], width: Int, height: Int) {
        let decodedOptional = await RawDecoder.decode(contentsOf: url, editState: EditState())
        let decoded = try XCTUnwrap(decodedOptional)
        let w = Int(decoded.extent.width), h = Int(decoded.extent.height)
        var buffer = [Float](repeating: 0, count: w * h * 4)
        PhotoExporter.context.render(decoded, toBitmap: &buffer, rowBytes: w * 16, bounds: decoded.extent, format: .RGBAf, colorSpace: linear)
        // The fixture's red channel carries tint 1 (the luminance itself).
        return ((0..<(w * h)).map { buffer[$0 * 4] }, w, h)
    }

    private func meanAbsError(_ a: [Float], _ b: [Float], where include: (Int, Int) -> Bool) -> Float {
        var sum: Float = 0, n = 0
        for y in 0..<Self.h { for x in 0..<Self.w where include(x, y) { sum += abs(a[y * Self.w + x] - b[y * Self.w + x]); n += 1 } }
        return n == 0 ? 0 : sum / Float(n)
    }

    private static func distanceToBoundary(_ x: Int, _ y: Int) -> Float {
        let wave = 22 * sin(Float(y) / 37)
        return min(abs(Float(x) + wave - 200), abs(Float(x) + wave - 400))
    }

    // MARK: Tests

    func testStackRecoversTheAllInFocusSceneAndPicksTheCorrectFrame() async throws {
        let urls = try writeStack()
        let before = try urls.map { try Data(contentsOf: $0) }
        let outcome = try await FocusStackMerger.mergeFocusStack(sourceURLs: urls, into: folder)
        XCTAssertEqual(outcome.mode, .focusStack)
        XCTAssertEqual(outcome.url.lastPathComponent, "frame0-FocusStack.tiff")
        XCTAssertEqual(outcome.referenceName, "frame1.png", "the middle frame is the reference")
        XCTAssertEqual(outcome.alignment.count, 2)
        let out = try await readLuma(outcome.url)
        XCTAssertEqual(out.width, Self.w); XCTAssertEqual(out.height, Self.h)

        let truth = Self.render(focus: nil, scale: 1, dx: 0, dy: 0)
        // Perfectly aligned single frames (reference geometry): what each frame would give with ideal alignment.
        let perfect = (0..<3).map { Self.render(focus: $0, scale: 1, dx: 0, dy: 0) }
        let inner: (Int, Int) -> Bool = { x, y in x > 30 && x < Self.w - 30 && y > 30 && y < Self.h - 30 }
        let stackError = meanAbsError(out.luma, truth, where: inner)
        let referenceError = meanAbsError(perfect[1], truth, where: inner)
        let average = (0..<(Self.w * Self.h)).map { (perfect[0][$0] + perfect[1][$0] + perfect[2][$0]) / 3 }
        let averageError = meanAbsError(average, truth, where: inner)

        // Fraction of textured pixels whose output is closest to the frame that is in focus there (pixels at least 12 px from a depth boundary).
        var textured = 0, correct = 0
        for y in 30..<(Self.h - 30) { for x in 30..<(Self.w - 30) where Self.distanceToBoundary(x, y) > 12 {
            let i = y * Self.w + x
            let vals = perfect.map { $0[i] }
            guard let hi = vals.max(), let lo = vals.min(), hi - lo > 0.06 else { continue }
            textured += 1
            let best = (0..<3).min { abs(out.luma[i] - vals[$0]) < abs(out.luma[i] - vals[$1]) } ?? -1
            if best == Self.depth(Float(x), Float(y)) { correct += 1 }
        } }
        let seam = meanAbsError(out.luma, truth) { x, y in inner(x, y) && Self.distanceToBoundary(x, y) <= 8 }
        let interior = meanAbsError(out.luma, truth) { x, y in inner(x, y) && Self.distanceToBoundary(x, y) > 12 }
        let fraction = Float(correct) / Float(max(textured, 1))
        print("PROBE focus stack: inliers \(outcome.alignment.map(\.inlierCount))/\(outcome.alignment.map(\.matchCount)); MAE vs all-in-focus truth: stack \(stackError), reference frame alone \(referenceError), plain 3-frame average \(averageError); correct-frame fraction \(fraction) of \(textured) textured pixels; MAE seam band (<=8px of a boundary) \(seam) vs interior \(interior)")
        XCTAssertLessThan(stackError, referenceError * 0.5, "stacking must be far closer to the all-in-focus truth than the reference frame alone")
        XCTAssertLessThan(stackError, averageError * 0.6, "and clearly better than averaging the frames")
        XCTAssertGreaterThan(fraction, 0.85)
        XCTAssertLessThan(seam, interior * 4 + 0.01, "no strong artefact at the depth boundaries")
        XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, before, "sources are byte-identical afterwards")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".") }.isEmpty, "no temp file left behind")
    }

    /// Control: frames already in register (no breathing), `align: false`. Separates the weighting from alignment/resampling losses.
    func testTripodStackIsAtLeastAsGoodAsTheAlignedOne() async throws {
        let urls = try (0..<3).map { k in try writeFrame(Self.render(focus: k, scale: 1, dx: 0, dy: 0), as: "t\(k).png") }
        let outcome = try await FocusStackMerger.mergeFocusStack(sourceURLs: urls, align: false, into: folder)
        XCTAssertTrue(outcome.alignment.isEmpty)
        let out = try await readLuma(outcome.url)
        let truth = Self.render(focus: nil, scale: 1, dx: 0, dy: 0)
        let inner: (Int, Int) -> Bool = { x, y in x > 30 && x < Self.w - 30 && y > 30 && y < Self.h - 30 }
        let stackError = meanAbsError(out.luma, truth, where: inner)
        let single = meanAbsError(Self.render(focus: 1, scale: 1, dx: 0, dy: 0), truth, where: inner)
        print("PROBE focus stack, frames in register: MAE vs truth stack \(stackError), middle frame alone \(single)")
        XCTAssertLessThan(stackError, single * 0.5)
        XCTAssertLessThan(stackError, 0.0045)
    }

    private func noTempFiles() throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".") }.isEmpty
    }

    func testTooFewFramesAndAWrongOrientationCountAreRefused() async throws {
        let a = try writeFrame(Self.render(focus: 0, scale: 1, dx: 0, dy: 0), as: "a.png")
        do { _ = try await FocusStackMerger.mergeFocusStack(sourceURLs: [a], into: folder); XCTFail("one frame must be refused") } catch PhotoMergeError.focusStackFrameCount(let n) { XCTAssertEqual(n, 1) }
        do { _ = try await FocusStackMerger.mergeFocusStack(sourceURLs: [a, a], orientations: [.identity], into: folder); XCTFail() } catch PhotoMergeError.orientationCountMismatch {}
        XCTAssertTrue(try noTempFiles())
    }

    func testMoreThanTheMaximumIsRefusedBeforeAnythingIsRead() async throws {
        let a = try writeFrame(Self.render(focus: 0, scale: 1, dx: 0, dy: 0), as: "a.png")
        let many = Array(repeating: a, count: FocusStackMath.maxFrames + 1)
        do { _ = try await FocusStackMerger.mergeFocusStack(sourceURLs: many, into: folder); XCTFail() } catch PhotoMergeError.focusStackFrameCount(let n) { XCTAssertEqual(n, FocusStackMath.maxFrames + 1) }
        XCTAssertTrue(try noTempFiles())
    }

    func testFramesOfDifferentSizesAreRefusedAndNothingIsLeftBehind() async throws {
        let a = try writeFrame(Self.render(focus: 0, scale: 1, dx: 0, dy: 0), as: "a.png")
        let small = try writeFrame([Float](repeating: 0.3, count: 40 * 30), as: "small.png", width: 40, height: 30)
        let before = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        do { _ = try await FocusStackMerger.mergeFocusStack(sourceURLs: [a, a, small], into: folder); XCTFail() } catch PhotoMergeError.sizeMismatch(let name) { XCTAssertEqual(name, "small.png") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), before, "no output and no temp file")
    }

    func testATruncatedSourceIsRefused() async throws {
        let good = try writeFrame(Self.render(focus: 0, scale: 1, dx: 0, dy: 0), as: "good.png")
        let bad = folder.appendingPathComponent("bad.png")
        try Data(try Data(contentsOf: good).prefix(2000)).write(to: bad)
        let before = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        do { _ = try await FocusStackMerger.mergeFocusStack(sourceURLs: [good, bad], into: folder); XCTFail() } catch PhotoMergeError.incompleteSource(let name) { XCTAssertEqual(name, "bad.png") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), before)
    }

    func testAFailedAlignmentLeavesNoTempFile() async throws {
        let flatA = try writeFrame([Float](repeating: 0.3, count: Self.w * Self.h), as: "flatA.png")
        let flatB = try writeFrame([Float](repeating: 0.5, count: Self.w * Self.h), as: "flatB.png")
        let before = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        do { _ = try await FocusStackMerger.mergeFocusStack(sourceURLs: [flatA, flatB], into: folder); XCTFail() } catch PhotoMergeError.alignmentFailed {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), before)
    }

    /// Frames handed over in a scrambled order are put back in capture-time order: the middle one in TIME is the reference, the output is named after the first SELECTED photo.
    func testFramesAreOrderedByCaptureTimeAndTheOutputIsNamedAfterTheFirstSelected() async throws {
        var urls: [URL] = []
        for (k, name) in [(2, "c_last.jpg"), (0, "b_first.jpg"), (1, "a_mid.jpg")] {
            let g = Self.breathing[k]
            urls.append(try writeFrame(Self.render(focus: k, scale: g.scale, dx: g.dx, dy: g.dy), as: name, exifSecond: k * 5))
        }
        let outcome = try await FocusStackMerger.mergeFocusStack(sourceURLs: urls, into: folder)
        XCTAssertEqual(outcome.referenceName, "a_mid.jpg")
        XCTAssertEqual(outcome.url.lastPathComponent, "c_last-FocusStack.tiff")
        XCTAssertEqual(outcome.alignment.count, 2)
        let out = try await readLuma(outcome.url)
        let truth = Self.render(focus: nil, scale: 1, dx: 0, dy: 0)
        let inner: (Int, Int) -> Bool = { x, y in x > 30 && x < Self.w - 30 && y > 30 && y < Self.h - 30 }
        let error = meanAbsError(out.luma, truth, where: inner)
        print("PROBE focus stack, scrambled JPEG frames ordered by capture time: MAE vs truth \(error)")
        XCTAssertLessThan(error, 0.008, "JPEG frames in scrambled order, put back in capture-time order")
    }

    /// Per-frame orientations follow their FILES through the capture-time sort: turning only `c_last.jpg` (listed first, shot last) makes THAT file the odd one out.
    func testOrientationsFollowTheirFilesThroughTheCaptureTimeSort() async throws {
        var urls: [URL] = []
        for (k, name) in [(2, "c_last.jpg"), (0, "b_first.jpg"), (1, "a_mid.jpg")] {
            urls.append(try writeFrame(Self.render(focus: k, scale: 1, dx: 0, dy: 0), as: name, exifSecond: k * 5))
        }
        do {
            _ = try await FocusStackMerger.mergeFocusStack(sourceURLs: urls, align: false, orientations: [PhotoOrientation(quarterTurns: 1), .identity, .identity], into: folder)
            XCTFail("expected a size mismatch")
        } catch PhotoMergeError.sizeMismatch(let name) {
            XCTAssertEqual(name, "c_last.jpg")
        }
    }

    /// With a missing capture time the order falls back to FILE NAME for all frames (not the selection order).
    func testAMissingCaptureTimeOrdersEveryFrameByFileName() async throws {
        var urls: [URL] = []
        for (k, name, second) in [(2, "c.jpg", Optional(5)), (0, "a.jpg", Optional(10)), (1, "b.jpg", nil)] {
            urls.append(try writeFrame(Self.render(focus: k, scale: 1, dx: 0, dy: 0), as: name, exifSecond: second))
        }
        let outcome = try await FocusStackMerger.mergeFocusStack(sourceURLs: urls, align: false, into: folder)
        XCTAssertEqual(outcome.referenceName, "b.jpg", "by name a, b, c: the middle is b.jpg (undated-first-then-by-time would give c.jpg, selection order a.jpg)")
    }

    // MARK: Opt-in scale measurement (24 MP x 12 frames)

    /// Not part of the normal run (minutes and gigabytes): `TEST_RUNNER_FOCUS_STACK_PERF=1` runs it and prints the peak resident size and the time.
    func testTwelveFramesOfTwentyFourMegapixelsPerf() async throws {
        guard ProcessInfo.processInfo.environment["FOCUS_STACK_PERF"] == "1" else { throw XCTSkip("set TEST_RUNNER_FOCUS_STACK_PERF=1") }
        let w = 6000, h = 4000
        var base = [Float](repeating: 0.4, count: (w + 80) * (h + 80))
        var s: UInt64 = 0x9E3779B97F4A7C15
        func next() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float((s >> 33) & 0xFFFF) / 65535 }
        let bw = w + 80
        for _ in 0..<400 {
            let cx = Int(next() * Float(bw)), cy = Int(next() * Float(h + 80)), size = 20 + next() * 40, amp = (next() - 0.5) * 0.6
            let r = Int(size * 3)
            for y in max(0, cy - r)..<min(h + 80, cy + r) { for x in max(0, cx - r)..<min(bw, cx + r) {
                let q = (Float((x - cx) * (x - cx) + (y - cy) * (y - cy))) / (size * size)
                if q < 9 { base[y * bw + x] += amp * exp(-q) }
            } }
        }
        for i in 0..<base.count { base[i] += (next() - 0.5) * 0.05 }
        var urls: [URL] = []
        for k in 0..<FocusStackMath.maxFrames {
            var lum = [Float](repeating: 0, count: w * h)
            let ox = 40 + (k - 6) * 3, oy = 40 + (k - 6) * 2
            for y in 0..<h { for x in 0..<w { lum[y * w + x] = base[(y + oy) * bw + x + ox] } }
            urls.append(try writeFrame(lum, as: "p\(k).jpg", width: w, height: h, exifSecond: k))
        }
        var before = rusage(); getrusage(RUSAGE_SELF, &before)
        let start = Date()
        let outcome = try await FocusStackMerger.mergeFocusStack(sourceURLs: urls, into: folder)
        let seconds = Date().timeIntervalSince(start)
        var after = rusage(); getrusage(RUSAGE_SELF, &after)
        print("PROBE focus stack perf: \(FocusStackMath.maxFrames) frames of \(w)x\(h) in \(seconds) s, peak RSS before \(before.ru_maxrss / 1_048_576) MB, after \(after.ru_maxrss / 1_048_576) MB (the process peak includes building the fixture), inliers \(outcome.alignment.map(\.inlierCount))")
    }
}

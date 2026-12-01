import CoreImage
import XCTest
@testable import PhotoApp

/// `ImageDocumentModel.detectDust()` / `acceptDetectedDust()` through the `dustBitmapProvider` / `dustDetector` seams on
/// small temp PNGs (the real detector runs on a synthetic bitmap with drawn dust).
@MainActor
final class DetectDustModelTests: XCTestCase {
    private final class DeclineAccess: SidecarFolderAccessing {
        func resolvedURL(for folder: URL) -> URL? { nil }
        func resolveOrRequest(for folder: URL, message: String) -> SidecarFolderAccess.Outcome { .declined }
    }

    /// Wraps the real detector and blocks until released.
    private final class Gate: @unchecked Sendable {
        private let gate = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var _calls = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        func detect(_ b: RetouchSourceSearch.Bitmap) -> [DustDetector.Candidate] {
            lock.lock(); _calls += 1; lock.unlock()
            gate.wait()
            return DustDetector.detect(in: b)
        }
        func release() { gate.signal() }
    }

    private var dir: URL!
    private let dustPositions: [(Double, Double)] = [(120, 100), (300, 200), (400, 300)]

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("DetectDustModelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// A 512 x 384 sky gradient with `dustPositions` as soft dark discs of radius 5 and depths 0.30, 0.15, 0.08.
    private func dustBitmap() -> RetouchSourceSearch.Bitmap {
        let w = 512, h = 384
        let depths: [Float] = [0.30, 0.15, 0.08]
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                var v = 0.55 + 0.15 * Float(y) / Float(h) + 0.05 * Float(x) / Float(w)
                for (i, p) in dustPositions.enumerated() {
                    let d = ((Double(x) - p.0) * (Double(x) - p.0) + (Double(y) - p.1) * (Double(y) - p.1)).squareRoot()
                    v *= 1 - depths[i] * Float(min(max((6.5 - d) / 3, 0), 1))
                }
                rgb[(y * w + x) * 3] = v * 0.8; rgb[(y * w + x) * 3 + 1] = v * 0.9; rgb[(y * w + x) * 3 + 2] = v
            }
        }
        return RetouchSourceSearch.Bitmap(width: w, height: h, rgb: rgb)!
    }

    private func writePNG(_ image: CIImage, name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try CIContext().writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: space)
        return url
    }

    private func makeModel(name: String = "a.png") async throws -> ImageDocumentModel {
        let base = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 32))
        let model = ImageDocumentModel(folderAccess: DeclineAccess())
        await model.load(from: try writePNG(base, name: name))
        let bitmap = dustBitmap()
        model.dustBitmapProvider = { _ in bitmap }
        return model
    }

    private func detected(_ model: ImageDocumentModel, sensitivity: Double = 1) async throws {
        model.setDustSensitivity(sensitivity)
        let work = try XCTUnwrap(model.detectDust())
        await work.value
    }

    // MARK: Refusals

    func testWithoutAnImageNothingHappensButAMessage() {
        let model = ImageDocumentModel()
        XCTAssertNil(model.detectDust())
        XCTAssertNotNil(model.retouchMessage)
        XCTAssertFalse(model.isDetectingDust)
        XCTAssertFalse(model.dustDetectionActive)
    }

    func testRefusedWhenGeometryIsNotIdentity() async throws {
        let model = try await makeModel()
        model.editState.straightenAngle = 5
        XCTAssertNil(model.detectDust())
        XCTAssertNotNil(model.retouchMessage)
        XCTAssertFalse(model.dustDetectionActive)
    }

    func testRefusedAtTheSpotCap() async throws {
        let model = try await makeModel()
        model.editState.retouchSpots = (0..<EditState.maxRetouchSpots).map { _ in RetouchSpot() }.withUniqueIDs()
        XCTAssertNil(model.detectDust())
        XCTAssertNotNil(model.retouchMessage)
    }

    // MARK: Detection

    func testDetectionIsTransient() async throws {
        let model = try await makeModel()
        let entries = model.historyEntries.count
        try await detected(model)
        XCTAssertTrue(model.dustDetectionActive)
        XCTAssertEqual(model.detectedDust.count, 3)
        XCTAssertTrue(model.editState.retouchSpots.isEmpty, "candidates are not in EditState")
        XCTAssertEqual(model.historyEntries.count, entries, "and not in history")
        XCTAssertFalse(model.isDetectingDust)
    }

    func testDoubleClickRunsTheDetectorOnce() async throws {
        let model = try await makeModel()
        let gate = Gate()
        model.dustDetector = { gate.detect($0) }
        let first = try XCTUnwrap(model.detectDust())
        XCTAssertTrue(model.isDetectingDust)
        XCTAssertNil(model.detectDust())
        XCTAssertNil(model.autoStraighten(), "Auto Straighten must not start while dust is being detected")
        XCTAssertNil(model.autoCrop(aspectRatio: nil), "nor Auto Crop")
        gate.release()
        await first.value
        XCTAssertEqual(gate.calls, 1)
        XCTAssertFalse(model.isDetectingDust)
    }

    func testDetectionIsRefusedWhileAnotherAnalysisRuns() async throws {
        let model = try await makeModel()
        let detector = DispatchSemaphore(value: 0)
        model.horizonDetector = { _ in detector.wait(); return .none }
        let straighten = try XCTUnwrap(model.autoStraighten())
        XCTAssertNil(model.detectDust())
        detector.signal()
        await straighten.value
    }

    func testResultForAPhotoThatWasSwitchedAwayFromLeavesNothing() async throws {
        let model = try await makeModel()
        let gate = Gate()
        model.dustDetector = { gate.detect($0) }
        let work = try XCTUnwrap(model.detectDust())
        let other = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 40, height: 40))
        await model.load(from: try writePNG(other, name: "b.png"))
        gate.release()
        await work.value
        XCTAssertFalse(model.dustDetectionActive)
        XCTAssertTrue(model.detectedDust.isEmpty)
        XCTAssertFalse(model.isDetectingDust)
    }

    func testResultArrivingWhileALoadIsInFlightIsDropped() async throws {
        let model = try await makeModel()
        let gate = Gate()
        model.dustDetector = { gate.detect($0) }
        let work = try XCTUnwrap(model.detectDust())
        let url = dir.appendingPathComponent("a.png")
        let load = Task { @MainActor in await model.load(from: url) }
        var spins = 0
        while !model.isLoadInFlight && spins < 1000 { await Task.yield(); spins += 1 }
        XCTAssertTrue(model.isLoadInFlight)
        gate.release()
        await work.value
        XCTAssertFalse(model.dustDetectionActive)
        await load.value
        XCTAssertFalse(model.dustDetectionActive)
    }

    func testSensitivityRefiltersSynchronouslyAsASuperset() async throws {
        let model = try await makeModel()
        let gate = Gate()
        model.dustDetector = { gate.detect($0) }
        let work = try XCTUnwrap(model.detectDust())
        gate.release()
        await work.value
        var previous = Set<Double>()
        var counts = [Int]()
        for s in stride(from: 0.0, through: 1.0, by: 0.1) {
            model.setDustSensitivity(s)
            let ids = Set(model.detectedDust.map(\.x))
            XCTAssertTrue(previous.isSubset(of: ids))
            previous = ids
            counts.append(ids.count)
        }
        XCTAssertEqual(gate.calls, 1, "a slider never re-detects")
        XCTAssertLessThan(counts.first ?? 9, counts.last ?? 0)
        model.setDustSensitivity(.nan)
        XCTAssertEqual(model.dustSensitivity, 1)
        model.setDustSensitivity(7)
        XCTAssertEqual(model.dustSensitivity, 1)
    }

    // MARK: Accept / clear

    func testAcceptAddsAllSpotsInOneUndoStep() async throws {
        let model = try await makeModel()
        try await detected(model)
        let entries = model.historyEntries.count
        let added = model.acceptDetectedDust()
        XCTAssertEqual(added, 3)
        XCTAssertEqual(model.editState.retouchSpots.count, 3)
        XCTAssertEqual(model.historyEntries.count, entries + 1)
        XCTAssertEqual(model.historyEntries.last?.summary, "Detect Dust")
        XCTAssertTrue(model.editState.retouchSpots.allSatisfy { $0.mode == .heal && $0.isFinite })
        XCTAssertFalse(model.dustDetectionActive, "accepting clears the detection")
        XCTAssertTrue(model.detectedDust.isEmpty)
        model.undo()
        XCTAssertTrue(model.editState.retouchSpots.isEmpty, "one undo removes every spot")
    }

    func testAcceptWithoutADetectionDoesNothing() async throws {
        let model = try await makeModel()
        let entries = model.historyEntries.count
        XCTAssertEqual(model.acceptDetectedDust(), 0)
        XCTAssertEqual(model.historyEntries.count, entries)
    }

    func testAcceptRespectsTheRemainingCap() async throws {
        let model = try await makeModel()
        // 48 far-away existing spots leave room for two of the three candidates.
        model.editState.retouchSpots = (0..<48).map { i -> RetouchSpot in
            var s = RetouchSpot(); s.x = 0.02; s.y = 0.02 + Double(i) * 0.001; s.radius = 0.002; return s
        }
        try await detected(model)
        XCTAssertEqual(model.detectedDust.count, 3)
        XCTAssertEqual(model.acceptDetectedDust(), 2)
        XCTAssertEqual(model.editState.retouchSpots.count, 50)
        XCTAssertNotNil(model.retouchMessage, "skipped candidates are reported")
    }

    func testClearLeavesHistoryAndSpotsUntouched() async throws {
        let model = try await makeModel()
        try await detected(model)
        let entries = model.historyEntries
        model.clearDetectedDust()
        XCTAssertFalse(model.dustDetectionActive)
        XCTAssertTrue(model.detectedDust.isEmpty)
        XCTAssertEqual(model.historyEntries.count, entries.count)
        XCTAssertTrue(model.editState.retouchSpots.isEmpty)
        XCTAssertEqual(model.acceptDetectedDust(), 0)
    }

    // MARK: Staleness

    func testAddingASpotInvalidatesTheDetection() async throws {
        let model = try await makeModel()
        try await detected(model)
        XCTAssertNotNil(model.addRetouchSpot(atNormalized: (0.9, 0.9), radius: 0.01))
        XCTAssertFalse(model.dustDetectionActive)
        XCTAssertEqual(model.acceptDetectedDust(), 0)
    }

    func testUndoingASpotChangeInvalidatesTheDetection() async throws {
        let model = try await makeModel()
        XCTAssertNotNil(model.addRetouchSpot(atNormalized: (0.9, 0.9), radius: 0.01))
        try await detected(model)
        model.undo()
        XCTAssertFalse(model.dustDetectionActive)
    }

    func testGeometryLeavingIdentityInvalidatesTheDetection() async throws {
        let model = try await makeModel()
        try await detected(model)
        model.editState.straightenAngle = 4
        XCTAssertFalse(model.dustDetectionActive)
        XCTAssertEqual(model.acceptDetectedDust(), 0)
        XCTAssertTrue(model.editState.retouchSpots.isEmpty)
    }

    func testAnUnrelatedSliderEditKeepsTheDetection() async throws {
        let model = try await makeModel()
        try await detected(model)
        model.editState.exposureEV = 0.3
        XCTAssertTrue(model.dustDetectionActive)
        XCTAssertEqual(model.acceptDetectedDust(), 3)
        XCTAssertEqual(model.editState.exposureEV, 0.3)
    }

    func testPhotoChangeClearsTheDetection() async throws {
        let model = try await makeModel()
        try await detected(model)
        let other = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 40, height: 40))
        await model.load(from: try writePNG(other, name: "c.png"))
        XCTAssertFalse(model.dustDetectionActive)
        XCTAssertTrue(model.detectedDust.isEmpty)
    }
}

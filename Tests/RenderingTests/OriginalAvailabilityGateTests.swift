import XCTest
@testable import PhotoApp

final class OriginalAvailabilityGateTests: XCTestCase {
    private var dir: URL!
    private var out: URL!
    private var source: URL!
    private let offline = FixedOriginalAvailabilityProbe(answer: .unreachable(.volumeOffline))
    private let timedOut = FixedOriginalAvailabilityProbe(answer: .unreachable(.timedOut))

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString)", isDirectory: true)
        out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        source = dir.appendingPathComponent("IMG_9.jpg")
        FileManager.default.createFile(atPath: source.path, contents: Data([0xFF, 0xD8, 0xFF, 0xD9]))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var photo: Photo { Photo(id: 1, path: source.path, filename: "IMG_9.jpg", fileSize: 4, importedAt: Date()) }

    private func outputIsEmpty() -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? ["?"]).isEmpty
    }

    private func assertOffline(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard let offline = error as? OriginalOfflineError else { return XCTFail("expected OriginalOfflineError, got \(error)", file: file, line: line) }
        XCTAssertEqual(offline.name, "IMG_9.jpg", file: file, line: line)
        XCTAssertTrue(offline.localizedDescription.contains("Nothing was written"), file: file, line: line)
    }

    func testRenderedExportRefusesAnOfflineOriginal() async {
        do {
            _ = try await PhotoExporter.exportReporting(
                photo, editState: EditState(), to: out, settings: ExportSettings(), availabilityProbe: offline)
            XCTFail("expected a refusal")
        } catch { assertOffline(error) }
        XCTAssertTrue(outputIsEmpty())
    }

    func testOriginalKindExportRefusesThroughTheSameEntryPoint() async {
        var settings = ExportSettings()
        settings.kind = .original
        do {
            _ = try await PhotoExporter.exportReporting(photo, editState: EditState(), to: out, settings: settings, availabilityProbe: timedOut)
            XCTFail("expected a refusal")
        } catch { assertOffline(error) }
        XCTAssertTrue(outputIsEmpty())
    }

    func testGuardedOriginalExportRefusesAnOfflineOriginal() async {
        var settings = ExportSettings()
        settings.kind = .original
        do {
            _ = try await PhotoExporter.exportOriginalGuarded(photo, to: out, settings: settings, sequenceIndex: 0, availabilityProbe: offline)
            XCTFail("expected a refusal")
        } catch { assertOffline(error) }
        XCTAssertTrue(outputIsEmpty())
    }

    func testGuardedOriginalExportStillWorksWhenReachable() async throws {
        var settings = ExportSettings()
        settings.kind = .original
        let reachable = FixedOriginalAvailabilityProbe(answer: .reachable)
        let result = try await PhotoExporter.exportOriginalGuarded(photo, to: out, settings: settings, sequenceIndex: 0, availabilityProbe: reachable)
        XCTAssertEqual(try Data(contentsOf: result.url), try Data(contentsOf: source))
    }

    // MARK: Retry after a first timeout

    private struct SlowDrive: OriginalAvailabilityProbe {
        let patient: OriginalAvailability
        let plainCalls = LockedCounter()
        let patientCalls = LockedCounter()
        func availability(ofFileAtPath path: String) async -> OriginalAvailability {
            plainCalls.increment()
            return .unreachable(.timedOut)
        }
        func availability(ofFileAtPath path: String, timeout: TimeInterval) async -> OriginalAvailability {
            patientCalls.increment()
            return patient
        }
    }

    func testASlowDriveThatAnswersOnTheRetryIsNotRefused() async throws {
        let drive = SlowDrive(patient: .reachable)
        try await OriginalAvailabilityGuard.require(path: source.path, probe: drive, retryTimeout: 0.1)
        XCTAssertEqual(drive.plainCalls.value, 1)
        XCTAssertEqual(drive.patientCalls.value, 1, "retried exactly once")
    }

    func testADriveThatNeverAnswersIsRefusedAfterOneRetry() async {
        let drive = SlowDrive(patient: .unreachable(.timedOut))
        do {
            try await OriginalAvailabilityGuard.require(path: source.path, probe: drive, retryTimeout: 0.1)
            XCTFail("expected a refusal")
        } catch { assertOffline(error) }
        XCTAssertEqual(drive.patientCalls.value, 1)
    }

    func testAFirstAnswerOtherThanTimedOutIsNeverRetried() async {
        let probe = FixedOriginalAvailabilityProbe(answer: .unreachable(.volumeOffline))
        let answer = await OriginalAvailabilityGuard.resolve(path: source.path, probe: probe)
        XCTAssertEqual(answer, .unreachable(.volumeOffline))
    }

    /// The startup volume is never throttled: saturation there would put a reachable internal-disk photo on its preview.
    func testTheStartupVolumeIsExemptFromTheSaturationRule() async {
        let probe = FileSystemOriginalAvailabilityProbe(timeout: 1, perVolumeLimit: 0, tracker: AvailabilityProbeTracker(), blockingProbe: { _ in .reachable })
        let internalDisk = await probe.availability(ofFileAtPath: "/Users/someone/Pictures/a.nef")
        XCTAssertEqual(internalDisk, .reachable)
        let external = await probe.availability(ofFileAtPath: "/Volumes/Ext/a.nef")
        XCTAssertEqual(external, .unreachable(.timedOut), "an external volume still obeys the limit")
    }

    private let syntheticMounts: [ProbeVolume.Mount] = [
        .init(mountPoint: "/", isLocal: true), .init(mountPoint: "/System/Volumes/Data", isLocal: true),
        .init(mountPoint: "/Volumes/Ext", isLocal: true), .init(mountPoint: "/Users/me/NAS", isLocal: false),
    ]

    func testOnlyTheLocalStartupVolumeIsExemptFromThrottling() {
        func exempt(_ path: String) -> Bool { ProbeVolume.classify(path: path, mounts: syntheticMounts).isExempt }
        XCTAssertTrue(exempt("/Users/x/Pictures/a.nef"))
        XCTAssertTrue(exempt("/System/Volumes/Data/Users/x/a.nef"))
        XCTAssertFalse(exempt("/Network/x"), "an automounted network root under the startup volume is throttled")
        XCTAssertFalse(exempt("/volumes/x/a.nef"), "lowercase /volumes is the same directory on a case-insensitive volume")
        XCTAssertFalse(exempt("/Volumes/Ext/a.nef"))
        XCTAssertFalse(exempt("/Users/me/NAS/a.nef"), "a non-local mount under /Users is throttled by its mount point")
        XCTAssertFalse(exempt("/net/host/a.nef"))
        XCTAssertFalse(ProbeVolume.classify(path: "/Users/x/a.nef", mounts: []).isExempt, "an unreadable mount table exempts nothing")
        XCTAssertEqual(ProbeVolume.classify(path: "/VOLUMES/ext/a.nef", mounts: syntheticMounts).key, "/volumes/ext")
        XCTAssertEqual(ProbeVolume.classify(path: "/Users/me/NAS/a.nef", mounts: syntheticMounts).key, "/users/me/nas")
    }

    func testTheRealMountTableHasTheStartupVolumeAsLocal() {
        let mounts = ProbeVolume.currentMounts()
        XCTAssertTrue(mounts.contains { $0.mountPoint == "/" && $0.isLocal })
        XCTAssertTrue(ProbeVolume.classify(path: NSHomeDirectory() + "/a.nef", mounts: mounts).isExempt)
    }

    func testRealProbeHonoursThePerCallTimeout() async {
        let probe = FileSystemOriginalAvailabilityProbe(timeout: 0.05, perVolumeLimit: 4, tracker: AvailabilityProbeTracker(), blockingProbe: { _ in
            Thread.sleep(forTimeInterval: 0.4)
            return .reachable
        })
        let impatient = await probe.availability(ofFileAtPath: "/Volumes/Slow/a.nef")
        XCTAssertEqual(impatient, .unreachable(.timedOut))
        let patient = await probe.availability(ofFileAtPath: "/Volumes/Slow/a.nef", timeout: 5)
        XCTAssertEqual(patient, .reachable)
    }

    /// The edit file sits beside the original: reading it on a dead mount must wait for the time-limited availability check.
    func testExportModelChecksAvailabilityBeforeReadingTheEditFile() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let model = try String(contentsOf: root.appendingPathComponent("Sources/UI/ExportModel.swift"), encoding: .utf8)
        let guardIndex = try XCTUnwrap(model.range(of: "OriginalAvailabilityGuard.require(")?.lowerBound)
        let readIndex = try XCTUnwrap(model.range(of: "PhotoExporter.loadEditState(for: photo)")?.lowerBound)
        XCTAssertLessThan(guardIndex, readIndex)
    }

    func testExportModelRoutesOriginalExportThroughTheGuardedCall() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let model = try String(contentsOf: root.appendingPathComponent("Sources/UI/ExportModel.swift"), encoding: .utf8)
        XCTAssertTrue(model.contains("exportOriginalGuarded("))
        XCTAssertFalse(model.contains("PhotoExporter.exportOriginal("), "the unguarded synchronous copy must not be called from the model")
        let exporter = try String(contentsOf: root.appendingPathComponent("Sources/Rendering/PhotoExporter.swift"), encoding: .utf8)
        let sync = try body(of: "static func exportOriginal(", in: exporter)
        XCTAssertFalse(sync.contains("probeNow"), "the synchronous copy must not probe the file system without a timeout")
    }

    func testEnhanceRefusesAnOfflineOriginal() async {
        do {
            _ = try await PhotoEnhancer.enhance(sourceURL: source, editState: EditState(), into: out, availabilityProbe: offline)
            XCTFail("expected a refusal")
        } catch { assertOffline(error) }
        XCTAssertTrue(outputIsEmpty())
    }

    func testHDRMergeRefusesWhenAnySourceIsOffline() async {
        let second = dir.appendingPathComponent("IMG_10.jpg")
        FileManager.default.createFile(atPath: second.path, contents: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        let probe = FixedOriginalAvailabilityProbe(answer: .reachable, perPath: [second.path: .unreachable(.volumeOffline)])
        do {
            _ = try await PhotoMerger.mergeHDR(sourceURLs: [source, second], into: out, availabilityProbe: probe)
            XCTFail("expected a refusal")
        } catch let error as OriginalOfflineError {
            XCTAssertEqual(error.name, "IMG_10.jpg")
        } catch { XCTFail("unexpected \(error)") }
        XCTAssertTrue(outputIsEmpty())
    }

    func testFocusStackRefusesAnOfflineOriginal() async {
        do {
            _ = try await FocusStackMerger.mergeFocusStack(sourceURLs: [source, source], into: out, availabilityProbe: offline)
            XCTFail("expected a refusal")
        } catch { assertOffline(error) }
        XCTAssertTrue(outputIsEmpty())
    }

    func testPanoramaRefusesAnOfflineOriginal() async {
        do {
            _ = try await PanoramaMerger.mergePanorama(sourceURLs: [source, source], into: out, availabilityProbe: offline)
            XCTFail("expected a refusal")
        } catch { assertOffline(error) }
        XCTAssertTrue(outputIsEmpty())
    }

    func testAMissingFileOnAMountedVolumeKeepsItsExistingRefusal() async {
        let gone = FixedOriginalAvailabilityProbe(answer: .unreachable(.fileMissing))
        do {
            _ = try await PhotoEnhancer.enhance(sourceURL: source, editState: EditState(), into: out, availabilityProbe: gone)
        } catch {
            XCTAssertFalse(error is OriginalOfflineError, "only an offline drive is the new refusal")
        }
    }

    func testOnlyOfflineAnswersAreRefused() {
        XCTAssertTrue(OriginalAvailabilityGuard.isOffline(.unreachable(.volumeOffline)))
        XCTAssertTrue(OriginalAvailabilityGuard.isOffline(.unreachable(.timedOut)))
        XCTAssertFalse(OriginalAvailabilityGuard.isOffline(.reachable))
        XCTAssertFalse(OriginalAvailabilityGuard.isOffline(.unreachable(.fileMissing)))
        XCTAssertFalse(OriginalAvailabilityGuard.isOffline(.unreachable(.notReadable)))
    }

    // MARK: Source pins

    /// The text of one function: from its declaration to the next declaration at the same nesting level.
    private func body(of declaration: String, in text: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let start = try XCTUnwrap(text.range(of: declaration), "missing \(declaration)", file: file, line: line).lowerBound
        let rest = text[start...].dropFirst(declaration.count)
        let ends = ["\n    static func ", "\n    private static func ", "\n    func ", "\n    // MARK", "\n    /// "].compactMap { rest.range(of: $0)?.lowerBound }
        return String(text[start..<(ends.min() ?? text.endIndex)])
    }

    func testEachEngineFunctionChecksAvailabilityBeforeItsIntegrityCheck() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ name: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("Sources/Rendering/\(name).swift"), encoding: .utf8)
        }
        let cases: [(file: String, declaration: String, call: String)] = [
            ("PhotoExporter", "static func exportReporting(", "OriginalAvailabilityGuard.require("),
            ("PhotoExporter", "static func exportOriginalGuarded(", "OriginalAvailabilityGuard.require("),
            ("PhotoEnhancer", "static func enhance(", "OriginalAvailabilityGuard.require("),
            ("PhotoMerger", "static func mergeHDR(", "OriginalAvailabilityGuard.require("),
            ("PanoramaMerger", "static func mergePanorama(", "OriginalAvailabilityGuard.require("),
            ("FocusStackMerger", "static func mergeFocusStack(", "OriginalAvailabilityGuard.require(")
        ]
        for item in cases {
            let function = try body(of: item.declaration, in: try source(item.file))
            let guardIndex = try XCTUnwrap(function.range(of: item.call)?.lowerBound, "\(item.declaration) lacks \(item.call)")
            if let integrity = function.range(of: "SourceIntegrity.verdict")?.lowerBound {
                XCTAssertLessThan(guardIndex, integrity, "\(item.declaration): guard must come before SourceIntegrity")
            }
            if let decode = function.range(of: "RawDecoder.decode")?.lowerBound {
                XCTAssertLessThan(guardIndex, decode, "\(item.declaration): guard must come before any decode")
            }
        }
    }

    func testPreviewAndSpoolEnginesContainNoMoveOrTrashCalls() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for name in ["SmartPreviewBuilder", "SmartPreviewStore", "PendingEditStore", "PendingEditFlusher"] {
            let text = try String(contentsOf: root.appendingPathComponent("Sources/Rendering/\(name).swift"), encoding: .utf8)
            XCTAssertFalse(text.contains(".moveItem("), name)
            XCTAssertFalse(text.contains(".trashItem("), name)
        }
    }
}

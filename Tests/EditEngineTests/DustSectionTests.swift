import XCTest
@testable import PhotoApp

/// The Retouch tab's Detect Dust wording and the source pins for its sidebar rows.
final class DustSectionTests: XCTestCase {
    private func source(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(relative)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testSummaryWording() {
        XCTAssertEqual(DustCandidateSummary.text(candidates: 12, willFit: 9), "12 candidates (9 will fit)")
        XCTAssertEqual(DustCandidateSummary.text(candidates: 1, willFit: 1), "1 candidate (1 will fit)")
        XCTAssertEqual(DustCandidateSummary.text(candidates: 0, willFit: 0), "0 candidates (0 will fit)")
        XCTAssertEqual(DustCandidateSummary.text(candidates: 3, willFit: 50), "3 candidates (3 will fit)", "never more fit than there are")
        XCTAssertEqual(DustCandidateSummary.text(candidates: -2, willFit: -1), "0 candidates (0 will fit)")
    }

    func testCaptionStatesTheLimits() {
        XCTAssertEqual(
            DustCandidateSummary.caption,
            "Finds small dark round marks on smooth areas such as sky. It will miss dust on texture, near edges, or near the frame border.")
    }

    @MainActor func testTheSensitivityRowResetsToTheDetectorsOwnDefault() throws {
        let text = try source("Sources/UI/AdjustTabView.swift")
        XCTAssertTrue(text.contains("range: 0...1, identity: DustDetector.defaultSensitivity, displayMultiplier: 100"),
                      "the Sensitivity row's identity must be the detector's default, not a second literal")
        XCTAssertEqual(DustDetector.Params().sensitivity, DustDetector.defaultSensitivity)
        XCTAssertEqual(ImageDocumentModelDefaults.sensitivity, DustDetector.defaultSensitivity)
    }

    func testTheButtonsAreGatedAndLabelled() throws {
        let text = try source("Sources/UI/AdjustTabView.swift")
        for needle in ["\"Detect Dust\"", "\"Accept All\"", "\"Clear Detected\"", "Detecting\u{2026}",
                       ".disabled(document.currentImage == nil || !identity || atCap || busy || document.featureReason(.detectDust) != nil)",
                       "Accept All Detected Dust", "Clear Detected Dust"] {
            XCTAssertTrue(text.contains(needle), "missing: \(needle)")
        }
    }

    func testCandidatesAreNeverWrittenIntoTheEditState() throws {
        // Transient by construction: the detection storage is not an EditState field.
        let edit = try source("Sources/EditEngine/EditState.swift")
        XCTAssertFalse(edit.lowercased().contains("dust"))
    }
}

@MainActor
private enum ImageDocumentModelDefaults {
    static var sensitivity: Double { ImageDocumentModel().dustSensitivity }
}

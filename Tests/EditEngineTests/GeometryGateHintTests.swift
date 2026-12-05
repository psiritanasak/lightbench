import XCTest
@testable import PhotoApp

/// The geometry-gate hints must name every kind of geometry that closes `EditState.isGeometryAtIdentity`
/// (rotation was missing from two of them once).
final class GeometryGateHintTests: XCTestCase {
    private func source(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(relative)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testEveryGateHintNamesRotation() throws {
        let files = ["Sources/UI/AdjustTabView.swift", "Sources/UI/TargetedAdjustmentButton.swift", "Sources/UI/ImageDocumentModel.swift"]
        var total = 0
        for f in files {
            let text = try source(f)
            total += text.components(separatedBy: "Reset crop, straighten, rotation, perspective, scale and flip").count - 1
            XCTAssertFalse(text.contains("Reset crop, straighten, perspective"), "\(f) has the old list without rotation")
        }
        XCTAssertEqual(total, 5, "AdjustTabView 1 + Targeted 1 + ImageDocumentModel 3")
    }

    /// A rotation alone closes the gate, and the shared hint names it.
    func testRotationAloneClosesTheGate() {
        var s = EditState.identity
        s.rotationQuarterTurns = 3
        XCTAssertFalse(s.isGeometryAtIdentity)
        XCTAssertTrue(TargetedAdjustmentRules.geometryHelp.contains("rotation"))
    }
}

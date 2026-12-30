import XCTest
@testable import PhotoApp

final class CropDoneDestinationTests: XCTestCase {
    func testRuleTable() {
        XCTAssertEqual(EditorTab.cropDoneDestination(cameFrom: nil), .adjust)
        XCTAssertEqual(EditorTab.cropDoneDestination(cameFrom: .crop), .adjust)
        for tab in [EditorTab.adjust, .masks, .retouch, .looks, .redEye] {
            XCTAssertEqual(EditorTab.cropDoneDestination(cameFrom: tab), tab)
        }
    }

    private func contentView() throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/UI/ContentView.swift")
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testDoneGoesThroughTheRule() throws {
        let src = try contentView()
        let start = try XCTUnwrap(src.range(of: "var cropDoneToolbarItem"))
        let body = String(src[start.lowerBound...].prefix(500))
        XCTAssertTrue(body.contains("EditorTab.cropDoneDestination(cameFrom: cropReturnTab)"))
        XCTAssertFalse(body.contains("selectedTab = .adjust"))
    }

    func testEnteringCropRecordsPreviousTab() throws {
        let src = try contentView()
        let start = try XCTUnwrap(src.range(of: ".onChange(of: selectedTab) { oldTab, newTab in"))
        let body = String(src[start.lowerBound...].prefix(900))
        XCTAssertTrue(body.contains("cropReturnTab = newTab == .crop && oldTab != .crop ? oldTab : nil"))
    }
}

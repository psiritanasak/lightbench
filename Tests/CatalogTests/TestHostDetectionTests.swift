import XCTest
@testable import PhotoApp

/// D34: code that would touch the developer's REAL catalog or bookmarks checks `isRunningUnderXCTest`. Every environment marker we know of
/// counts (a missing one fails open, back to the real catalog), including an Xcode Preview's.
final class TestHostDetectionTests: XCTestCase {
    func testEveryKnownMarkerIsDetectedOnItsOwn() {
        for marker in CatalogDatabase.testHostMarkers {
            XCTAssertTrue(CatalogDatabase.detectsTestHost(in: [marker: "1"]), marker)
        }
        // The literal names too: the loop above would still pass if one were deleted from the list (the fail-open D34 regression).
        for literal in ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier", "XCODE_RUNNING_FOR_PREVIEWS"] {
            XCTAssertTrue(CatalogDatabase.testHostMarkers.contains(literal), literal)
            XCTAssertTrue(CatalogDatabase.detectsTestHost(in: [literal: "1"]), literal)
        }
    }

    func testAnOrdinaryLaunchIsNotATestHost() {
        XCTAssertFalse(CatalogDatabase.detectsTestHost(in: [:]))
        XCTAssertFalse(CatalogDatabase.detectsTestHost(in: ["HOME": "/Users/x", "PATH": "/usr/bin"]))
    }

    func testThisProcessIsRecognisedAsTheTestHost() {
        XCTAssertTrue(CatalogDatabase.isRunningUnderXCTest)
    }
}

import XCTest
@testable import PhotoApp

/// The pure grouping of several dropped photos: de-duplication, one entry per parent folder, stable order.
final class DropImportPlanTests: XCTestCase {
    private func url(_ path: String) -> URL { URL(fileURLWithPath: path) }
    private func dir(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    func testPhotosFromOneFolderMakeOneGroupInDropOrder() {
        let plan = DropImportPlan(photos: [url("/trip/c.jpg"), url("/trip/a.jpg"), url("/trip/b.jpg")])
        XCTAssertEqual(plan.folders.count, 1)
        XCTAssertEqual(plan.folders[0].url, dir("/trip"))
        XCTAssertEqual(plan.folders[0].photos.map(\.lastPathComponent), ["c.jpg", "a.jpg", "b.jpg"], "the drop order is kept inside a folder")
        XCTAssertEqual(plan.total, 3)
        XCTAssertEqual(plan.singleFolder, dir("/trip"))
    }

    func testPhotosFromSeveralFoldersAreGroupedAndTheFoldersSortedByPath() {
        let plan = DropImportPlan(photos: [url("/z/1.jpg"), url("/a/2.jpg"), url("/z/3.jpg"), url("/m/4.jpg")])
        XCTAssertEqual(plan.folders.map(\.url.path), ["/a", "/m", "/z"])
        XCTAssertEqual(plan.folders.last?.photos.map(\.lastPathComponent), ["1.jpg", "3.jpg"])
        XCTAssertEqual(plan.total, 4)
        XCTAssertNil(plan.singleFolder, "several folders: no single folder to show")
    }

    func testTheSamePhotoDroppedTwiceCountsOnceEvenWithADifferentSpelling() {
        let plan = DropImportPlan(photos: [url("/trip/a.jpg"), url("/trip/./a.jpg"), url("/trip/sub/../a.jpg")])
        XCTAssertEqual(plan.total, 1)
        XCTAssertEqual(plan.folders.count, 1)
    }

    func testNestedFoldersStaySeparateGroups() {
        let plan = DropImportPlan(photos: [url("/trip/a.jpg"), url("/trip/day2/b.jpg")])
        XCTAssertEqual(plan.folders.map(\.url.path), ["/trip", "/trip/day2"], "each photo joins ITS OWN folder's collection")
    }

    func testNonFileURLsAndAnEmptyDropMakeNoGroups() {
        XCTAssertTrue(DropImportPlan(photos: []).folders.isEmpty)
        XCTAssertEqual(DropImportPlan(photos: []).total, 0)
        XCTAssertNil(DropImportPlan(photos: []).singleFolder)
        XCTAssertTrue(DropImportPlan(photos: [URL(string: "https://example.com/a.jpg")!]).folders.isEmpty)
    }

    func testAPhotoAtTheVolumeRootHasTheRootAsItsFolder() {
        let plan = DropImportPlan(photos: [url("/a.jpg")])
        XCTAssertEqual(plan.folders.map(\.url.path), ["/"])
    }

    /// Recorded on purpose: case is NOT folded, so on a case-insensitive volume two spellings of one file count twice. A later change
    /// to fold case must be a deliberate decision that updates this test.
    func testCaseVariantsAreCountedTwiceToday() {
        XCTAssertEqual(DropImportPlan(photos: [url("/Trip/A.JPG"), url("/trip/a.jpg")]).total, 2)
    }
}

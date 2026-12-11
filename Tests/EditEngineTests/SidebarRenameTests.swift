import XCTest
@testable import PhotoApp

final class SidebarRenameTests: XCTestCase {
    private func verdict(_ edit: SidebarEdit, _ text: String, original: String = "", others: [String] = []) -> SidebarRenameVerdict {
        SidebarRename.verdict(edit, text: text, original: original, otherNames: others)
    }

    func testEmptyOrBlankCancels() {
        XCTAssertEqual(verdict(.newCollection, ""), .cancel)
        XCTAssertEqual(verdict(.newCollection, "  \n "), .cancel)
        XCTAssertEqual(verdict(.renameCollection(1), "", original: "Trips"), .cancel)
    }

    func testUnchangedNameCancelsWithNoWrite() {
        XCTAssertEqual(verdict(.renameCollection(1), "Trips", original: "Trips"), .cancel)
        XCTAssertEqual(verdict(.renameSmart(1), "  Trips  ", original: "Trips"), .cancel)
    }

    func testCaseOnlyChangeIsARealRename() {
        XCTAssertEqual(verdict(.renameCollection(1), "trips", original: "Trips"), .commit("trips"))
    }

    func testWhitespaceIsCollapsed() {
        XCTAssertEqual(verdict(.newCollection, "  Summer   2024 "), .commit("Summer 2024"))
    }

    func testDuplicateWithinTheSameKindIsInvalid() {
        guard case .invalid(let message) = verdict(.newCollection, "trips", others: ["Trips", "Family"]) else {
            return XCTFail("expected invalid")
        }
        XCTAssertTrue(message.contains("trips"))
        guard case .invalid = verdict(.renameSmart(2), "FIVE STARS", original: "Old", others: ["Five stars"]) else {
            return XCTFail("expected invalid")
        }
    }

    func testANameEqualToAFolderIsAllowedBecauseFoldersAreNotPassedIn() {
        XCTAssertEqual(verdict(.newCollection, "2024", others: ["Trips"]), .commit("2024"))
    }

    func testANewRowWithTheOriginalBlankNeverCancelsAsUnchanged() {
        XCTAssertEqual(verdict(.newSmart, "High ISO"), .commit("High ISO"))
    }

    func testEditRequestedDuringACommitIsQueuedOnceAndReleasedOnce() {
        var queue = SidebarEditQueue()
        XCTAssertEqual(queue.request(.renameCollection(2), commitInFlight: false), .renameCollection(2))
        XCTAssertNil(queue.request(.renameCollection(3), commitInFlight: true))
        XCTAssertNil(queue.request(.renameSmart(4), commitInFlight: true), "only the latest request is kept")
        XCTAssertEqual(queue.release(), .renameSmart(4))
        XCTAssertNil(queue.release())
        // A request made while idle clears a stale queued one.
        _ = queue.request(.newCollection, commitInFlight: true)
        XCTAssertEqual(queue.request(.renameCollection(1), commitInFlight: false), .renameCollection(1))
        XCTAssertNil(queue.release())
    }

    func testSidebarWiresTheQueueIntoBeginAndCommitEnd() throws {
        let path = #filePath.replacingOccurrences(of: "Tests/EditEngineTests/SidebarRenameTests.swift", with: "Sources/UI/CollectionSidebarView.swift")
        let source = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(source.contains("editQueue.request(edit, commitInFlight: isCommitting)"))
        XCTAssertTrue(source.contains("editQueue.release()"))
        XCTAssertTrue(source.contains("SidebarRename.targetExists("), "begin must keep refusing a queued rename of a deleted row")
        XCTAssertFalse(source.contains("guard !isCommitting else { return }\n        // An edit"), "begin must not drop a click made during a commit")
    }

    func testQueuedRenameOfADeletedRowIsNotStarted() {
        XCTAssertTrue(SidebarRename.targetExists(.newCollection, collectionIDs: [], smartIDs: []))
        XCTAssertTrue(SidebarRename.targetExists(.renameCollection(2), collectionIDs: [1, 2], smartIDs: []))
        XCTAssertFalse(SidebarRename.targetExists(.renameCollection(3), collectionIDs: [1, 2], smartIDs: [3]))
        XCTAssertTrue(SidebarRename.targetExists(.renameSmart(3), collectionIDs: [], smartIDs: [3]))
        XCTAssertFalse(SidebarRename.targetExists(.renameSmart(9), collectionIDs: [9], smartIDs: []))
    }
}

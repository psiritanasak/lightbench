import XCTest
@testable import PhotoApp

final class SidebarRowsTests: XCTestCase {
    private func collection(_ id: Int64, _ name: String, folder: Bool = false, parent: Int64? = nil) -> PhotoCollection {
        PhotoCollection(id: id, name: name, createdAt: Date(timeIntervalSince1970: 0), parentId: parent, isFolder: folder, folderPath: nil)
    }
    private func smart(_ id: Int64, _ name: String) -> SmartCollection {
        SmartCollection(id: id, name: name, criteria: SmartCollectionCriteria(), createdAt: Date(timeIntervalSince1970: 0))
    }

    private var sample: (collections: [PhotoCollection], smart: [SmartCollection]) {
        ([collection(1, "Trips"), collection(2, "Family"),
          collection(10, "2024", folder: true), collection(11, "Alps", folder: true, parent: 10), collection(12, "Zoo", folder: true, parent: 10),
          collection(20, "Archive", folder: true)],
         [smart(5, "Five stars")])
    }

    func testRowOrderAndKinds() {
        let rows = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [])
        XCTAssertEqual(rows.map(\.id), ["all", "header-collections", "collection-1", "collection-2",
                                        "header-smart", "smart-5",
                                        "header-folders", "folder-10", "folder-20"])
        XCTAssertEqual(rows.map(\.kind), [.item, .header, .item, .item, .header, .item, .header, .item, .item])
        XCTAssertEqual(rows.first { $0.id == "collection-1" }?.filter, .collection(1))
        XCTAssertEqual(rows.first { $0.id == "smart-5" }?.filter, .smartCollection(5))
        XCTAssertEqual(rows.first { $0.id == "all" }?.filter, .allPhotos)
        XCTAssertEqual(rows.first { $0.id == "header-smart" }?.addAction, .saveFilters)
        XCTAssertEqual(rows.first { $0.id == "header-collections" }?.addAction, .newCollection)
        XCTAssertNil(rows.first { $0.id == "header-folders" }?.addAction)
    }

    func testOnlySmartCollectionRowsHaveATooltipDescribingTheirCriteria() {
        var criteria = SmartCollectionCriteria(minimumRating: 3, flag: .picked)
        criteria.searchQuery = "iso:>1600"
        let described = SmartCollection(id: 6, name: "High ISO", criteria: criteria, createdAt: Date(timeIntervalSince1970: 0))
        let rows = SidebarRows.rows(collections: sample.collections, smartCollections: [described], expandedFolders: [])
        XCTAssertEqual(rows.first { $0.id == "smart-6" }?.tooltip, "3+ stars · Picked · Search: iso:>1600")
        XCTAssertNil(rows.first { $0.id == "collection-1" }?.tooltip)
        XCTAssertNil(rows.first { $0.id == "all" }?.tooltip)
        XCTAssertNil(rows.first { $0.id == "folder-10" }?.tooltip)
        XCTAssertNil(rows.first { $0.id == "header-smart" }?.tooltip)
    }

    func testNoFoldersMeansNoFoldersSection() {
        let rows = SidebarRows.rows(collections: [collection(1, "Trips")], smartCollections: [], expandedFolders: [])
        XCTAssertFalse(rows.contains { $0.id == "header-folders" })
    }

    func testFolderChildrenAppearOnlyUnderExpandedFolders() {
        let collapsed = SidebarRows.rows(collections: sample.collections, smartCollections: [], expandedFolders: [])
        XCTAssertNil(collapsed.first { $0.id == "folder-11" })
        let root = collapsed.first { $0.id == "folder-10" }
        XCTAssertEqual(root?.hasChildren, true)
        XCTAssertEqual(root?.isExpanded, false)
        XCTAssertEqual(collapsed.first { $0.id == "folder-20" }?.hasChildren, false, "a leaf folder has no disclosure")

        let expanded = SidebarRows.rows(collections: sample.collections, smartCollections: [], expandedFolders: [10])
        let ids = expanded.filter { $0.id.hasPrefix("folder-") }.map(\.id)
        XCTAssertEqual(ids, ["folder-10", "folder-11", "folder-12", "folder-20"], "children sorted by name, right after their parent")
        XCTAssertEqual(expanded.first { $0.id == "folder-11" }?.depth, 1)
        XCTAssertEqual(expanded.first { $0.id == "folder-10" }?.isExpanded, true)
    }

    func testExpandedSetIgnoresFoldersWithoutChildren() {
        let rows = SidebarRows.rows(collections: sample.collections, smartCollections: [], expandedFolders: [20])
        XCTAssertEqual(rows.first { $0.id == "folder-20" }?.isExpanded, false)
    }

    func testUpDownWalkThroughVisibleItemsAndClamp() {
        let rows = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [])
        XCTAssertEqual(SidebarRows.selectableFilters(in: rows),
                       [.allPhotos, .collection(1), .collection(2), .smartCollection(5), .collection(10), .collection(20)])
        XCTAssertEqual(SidebarRows.moved(from: .allPhotos, by: 1, in: rows), .collection(1))
        XCTAssertEqual(SidebarRows.moved(from: .collection(2), by: 1, in: rows), .smartCollection(5), "headers and actions are skipped")
        XCTAssertEqual(SidebarRows.moved(from: .collection(20), by: 1, in: rows), .collection(20), "clamped at the end")
        XCTAssertEqual(SidebarRows.moved(from: .allPhotos, by: -1, in: rows), .allPhotos, "clamped at the start")
        XCTAssertEqual(SidebarRows.moved(from: .collection(999), by: 1, in: rows), .allPhotos, "a hidden selection restarts at the top")
    }

    func testRightExpandsAndLeftCollapsesOrSelectsTheParent() {
        let collapsed = SidebarRows.rows(collections: sample.collections, smartCollections: [], expandedFolders: [])
        let nowExpanded = SidebarRows.expanding(.collection(10), expanded: [], in: collapsed)
        XCTAssertEqual(nowExpanded, [10])
        XCTAssertEqual(SidebarRows.expanding(.collection(20), expanded: [], in: collapsed), [], "a leaf folder does not expand")
        XCTAssertEqual(SidebarRows.expanding(.collection(1), expanded: [], in: collapsed), [], "a plain collection does not expand")

        let expanded = SidebarRows.rows(collections: sample.collections, smartCollections: [], expandedFolders: [10])
        let collapsedAgain = SidebarRows.collapsing(.collection(10), expanded: [10], in: expanded)
        XCTAssertEqual(collapsedAgain.expanded, [])
        XCTAssertEqual(collapsedAgain.selection, .collection(10))
        let toParent = SidebarRows.collapsing(.collection(11), expanded: [10], in: expanded)
        XCTAssertEqual(toParent.selection, .collection(10), "Left on a child selects its parent")
        XCTAssertEqual(toParent.expanded, [10])
        XCTAssertEqual(SidebarRows.collapsing(.collection(20), expanded: [], in: collapsed).selection, .collection(20), "a root leaf stays put")
    }

    private func deepTree() -> [PhotoCollection] {
        [collection(1, "a", folder: true), collection(2, "b", folder: true, parent: 1), collection(3, "c", folder: true, parent: 2)]
    }

    func testCollapsingAParentMovesAHiddenSelectionToTheParent() {
        let all = deepTree()
        let open: Set<Int64> = [1, 2]
        let rows = SidebarRows.rows(collections: all, smartCollections: [], expandedFolders: open)
        let result = SidebarRows.toggled(1, selected: .collection(3), expanded: open, in: rows)
        XCTAssertEqual(result.selection, .collection(1), "depth-2 selection is inside the collapsed folder")
        XCTAssertEqual(result.expanded, [2])
        // A selection outside the folder stays; expanding never moves it.
        XCTAssertEqual(SidebarRows.toggled(1, selected: .allPhotos, expanded: open, in: rows).selection, .allPhotos)
        let closedRows = SidebarRows.rows(collections: all, smartCollections: [], expandedFolders: [])
        let expandedResult = SidebarRows.toggled(1, selected: .collection(1), expanded: [], in: closedRows)
        XCTAssertEqual(expandedResult.expanded, [1])
        XCTAssertEqual(expandedResult.selection, .collection(1))
    }

    func testLeftOnAnExpandedChildCollapsesItAndDeepRowsNeedEveryAncestorExpanded() {
        let all = deepTree()
        let rows = SidebarRows.rows(collections: all, smartCollections: [], expandedFolders: [1, 2])
        XCTAssertEqual(rows.filter { $0.kind == .item && $0.folderID != nil }.map(\.depth), [0, 1, 2])
        let result = SidebarRows.collapsing(.collection(2), expanded: [1, 2], in: rows)
        XCTAssertEqual(result.selection, .collection(2))
        XCTAssertEqual(result.expanded, [1])
        // Folder 3 shows only when both ancestors are expanded.
        let partial = SidebarRows.rows(collections: all, smartCollections: [], expandedFolders: [2])
        XCTAssertFalse(partial.contains { $0.folderID == 3 })
    }

    func testLeftOnAPlainOrSmartCollectionStaysPut() {
        let rows = SidebarRows.rows(collections: [collection(7, "plain")], smartCollections: [smart(9, "s")], expandedFolders: [])
        XCTAssertEqual(SidebarRows.collapsing(.collection(7), expanded: [], in: rows).selection, .collection(7))
        XCTAssertEqual(SidebarRows.collapsing(.smartCollection(9), expanded: [], in: rows).selection, .smartCollection(9))
    }

    func testPruneDropsDeletedAndNonFolderIDs() {
        let kept = SidebarRows.pruned([1, 2, 99], collections: [collection(1, "a", folder: true), collection(2, "b")])
        XCTAssertEqual(kept, [1])
    }

    // MARK: folder photo counts

    func testFolderCountsAreDirectMembersUnlessSubfoldersAreIncluded() {
        // 10 > 11 (Alps), 10 > 12 (Zoo); 1 is an album (not a folder).
        let cols = sample.collections
        let memberships: [Int64: Set<Int64>] = [100: [10], 101: [11], 102: [11, 1], 103: [10, 11], 104: [12], 105: [1]]
        let direct = SidebarRows.collectionPhotoCounts(collections: cols, membershipsByPhotoID: memberships, includeSubfolders: false)
        XCTAssertEqual(direct[10], 2)
        XCTAssertEqual(direct[11], 3)
        XCTAssertEqual(direct[12], 1)
        XCTAssertEqual(direct[1], 2, "an album counts its direct members (102, 105)")
        let total = SidebarRows.collectionPhotoCounts(collections: cols, membershipsByPhotoID: memberships, includeSubfolders: true)
        XCTAssertEqual(total[10], 5, "100, 101, 102, 103 and 104: a photo in a folder AND its subfolder (103) counts once")
        XCTAssertEqual(total[11], 3)
        XCTAssertEqual(total[12], 1)
        XCTAssertNil(total[20])
    }

    func testFolderCountsSurviveAParentCycle() {
        let cols = [collection(1, "a", folder: true, parent: 2), collection(2, "b", folder: true, parent: 1)]
        let counts = SidebarRows.collectionPhotoCounts(collections: cols, membershipsByPhotoID: [7: [1]], includeSubfolders: true)
        XCTAssertEqual(counts[1], 1)
        XCTAssertEqual(counts[2], 1)
    }

    func testRowsCarryCountsOnlyWhenGiven() {
        let without = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [10])
        XCTAssertTrue(without.allSatisfy { $0.count == nil })
        let counts: [Int64: Int] = [10: 5, 11: 3]
        let rows = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [10], collectionCounts: counts)
        XCTAssertEqual(rows.first { $0.id == "folder-10" }?.count, 5)
        XCTAssertEqual(rows.first { $0.id == "folder-11" }?.count, 3)
        XCTAssertEqual(rows.first { $0.id == "folder-20" }?.count, 0, "a folder missing from the map is empty")
        XCTAssertEqual(rows.first { $0.id == "collection-1" }?.count, 0, "an album missing from the map is empty")
        XCTAssertNil(rows.first { $0.id == "all" }?.count)
    }

    func testAllPhotosShowsItsCountAndAlbumsShowDirectMembers() {
        let rows = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [],
                                    collectionCounts: [1: 4], allPhotosCount: 9)
        XCTAssertEqual(rows.first { $0.id == "all" }?.count, 9)
        XCTAssertEqual(rows.first { $0.id == "collection-1" }?.count, 4)
    }

    func testSmartCollectionMissingFromTheMapShowsNoNumberNeverZero() throws {
        let smartID = try XCTUnwrap(sample.smart.first?.id)
        let none = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [])
        XCTAssertNil(none.first { $0.id == "smart-\(smartID)" }?.count)
        let empty = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [], smartCounts: [:])
        XCTAssertTrue(empty.filter { $0.id.hasPrefix("smart-") }.allSatisfy { $0.count == nil })
        let known = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [],
                                     smartCounts: [smartID: 0])
        XCTAssertEqual(known.first { $0.id == "smart-\(smartID)" }?.count, 0, "a known zero is shown")
    }

    func testADraftRowSitsDirectlyUnderItsHeaderAndHasNoFilter() {
        let c = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [], editing: .newCollection)
        let index = c.firstIndex { $0.id == "header-collections" }! + 1
        XCTAssertEqual(c[index].id, SidebarRows.draftCollectionID)
        XCTAssertNil(c[index].filter, "Up / Down skip a draft")
        XCTAssertTrue(c[index].isEditing)
        XCTAssertFalse(SidebarRows.selectableFilters(in: c).isEmpty)
        let s = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [], editing: .newSmart)
        XCTAssertEqual(s[s.firstIndex { $0.id == "header-smart" }! + 1].id, SidebarRows.draftSmartID)
        XCTAssertEqual(SidebarRows.selectableFilters(in: c), SidebarRows.selectableFilters(
            in: SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [])))
    }

    func testOnlyTheRenamedRowIsEditing() {
        let rows = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [],
                                    editing: .renameCollection(2))
        XCTAssertEqual(rows.filter(\.isEditing).map(\.id), ["collection-2"])
        let smartRows = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [],
                                         editing: .renameSmart(5))
        XCTAssertEqual(smartRows.filter(\.isEditing).map(\.id), ["smart-5"])
    }

    // MARK: rowID (keyboard scroll target)

    func testRowIDForEachKindOfItemFilter() {
        let rows = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [])
        XCTAssertEqual(SidebarRows.rowID(for: .allPhotos, in: rows), "all")
        XCTAssertEqual(SidebarRows.rowID(for: .collection(1), in: rows), "collection-1")
        XCTAssertEqual(SidebarRows.rowID(for: .collection(20), in: rows), "folder-20")
        XCTAssertEqual(SidebarRows.rowID(for: .smartCollection(5), in: rows), "smart-5")
    }

    func testRowIDIsNilForAHiddenOrUnknownFilter() {
        let collapsed = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [])
        XCTAssertNil(SidebarRows.rowID(for: .collection(11), in: collapsed), "Alps is inside the collapsed 2024 folder")
        XCTAssertNil(SidebarRows.rowID(for: .collection(999), in: collapsed))
        let expanded = SidebarRows.rows(collections: sample.collections, smartCollections: sample.smart, expandedFolders: [10])
        XCTAssertEqual(SidebarRows.rowID(for: .collection(11), in: expanded), "folder-11")
    }

    func testUpAndDownHandlersScrollTheSelectionIntoView() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/UI/CollectionSidebarView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        for key in [".upArrow", ".downArrow"] {
            let start = try XCTUnwrap(source.range(of: ".onKeyPress(\(key))"))
            let line = String(source[start.lowerBound...].prefix { $0 != "\n" })
            XCTAssertTrue(line.contains("scrollSelectionIntoView(proxy, rows)"), "\(key) handler must scroll")
            XCTAssertTrue(line.contains("focusedEdit != nil"), "\(key) keeps its edit guard")
        }
        XCTAssertTrue(source.contains("SidebarRows.rowID(for: catalog.selectedFilter, in: rows)"))
    }
}

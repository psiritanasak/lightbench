import XCTest
import GRDB
@testable import PhotoApp

/// The Person criterion (id + saved name): storage, tolerance, matching, summary, counts, and the merge hook.
final class SmartCollectionPersonCriterionTests: XCTestCase {
    private func photo(_ id: Int64) -> Photo {
        Photo(id: id, path: "/tmp/\(id).jpg", filename: "\(id).jpg", fileSize: nil, importedAt: Date(timeIntervalSince1970: Double(id)))
    }

    private func person(_ id: Int64, _ name: String?) -> PersonSummary {
        PersonSummary(id: id, name: name, isHidden: false, faceCount: 1, photoCount: 1)
    }

    func testRoundTripAndOmittedWhenAbsent() throws {
        var criteria = SmartCollectionCriteria(); criteria.personID = 7; criteria.personName = "Ann"
        let data = try JSONEncoder().encode(criteria)
        XCTAssertEqual(try JSONDecoder().decode(SmartCollectionCriteria.self, from: data), criteria)
        XCTAssertFalse(criteria.isEmpty)
        let plain = String(decoding: try JSONEncoder().encode(SmartCollectionCriteria(minimumRating: 2)), as: UTF8.self)
        XCTAssertFalse(plain.contains("person"), "collections without a person keep their old JSON")
        var unnamed = SmartCollectionCriteria(); unnamed.personID = 3
        XCTAssertEqual(try JSONDecoder().decode(SmartCollectionCriteria.self, from: try JSONEncoder().encode(unnamed)), unnamed)
    }

    func testMissingKeyIsNoCriterionAndWrongTypeMatchesNothing() throws {
        let absent = try JSONDecoder().decode(SmartCollectionCriteria.self, from: Data(#"{"minimumRating":1}"#.utf8))
        XCTAssertNil(absent.personID)
        XCTAssertFalse(absent.hasUnrecognizedCriterion)
        for json in [#"{"personID":"ann"}"#, #"{"personID":1.5}"#, #"{"personID":4,"personName":9}"#] {
            let decoded = try JSONDecoder().decode(SmartCollectionCriteria.self, from: Data(json.utf8))
            XCTAssertTrue(decoded.hasUnrecognizedCriterion, json)
            XCTAssertEqual(decoded.apply(to: [photo(1)], keywords: [], keywordIDsByPhotoID: [:], personIDsByPhotoID: [1: [4]]).count, 0, json)
        }
        let orphanName = try JSONDecoder().decode(SmartCollectionCriteria.self, from: Data(#"{"personName":"Ann"}"#.utf8))
        XCTAssertNil(orphanName.personName, "a name without an id is ignored")
        XCTAssertTrue(orphanName.isEmpty)
    }

    func testMatchesPhotosWithThatPersonAndAnUnknownPersonMatchesNothing() {
        let map: [Int64: Set<Int64>] = [1: [7], 2: [8], 3: [7, 8]]
        var criteria = SmartCollectionCriteria(); criteria.personID = 7
        XCTAssertEqual(criteria.apply(to: [photo(1), photo(2), photo(3), photo(4)], keywords: [], keywordIDsByPhotoID: [:],
                                      personIDsByPhotoID: map).compactMap(\.id), [1, 3])
        criteria.personID = 99
        XCTAssertEqual(criteria.apply(to: [photo(1), photo(2)], keywords: [], keywordIDsByPhotoID: [:], personIDsByPhotoID: map).count, 0,
                       "a deleted person is never 'no restriction'")
        criteria.personID = 7
        criteria.minimumRating = 3
        XCTAssertEqual(criteria.apply(to: [photo(1)], keywords: [], keywordIDsByPhotoID: [:], personIDsByPhotoID: map).count, 0,
                       "combines (AND) with the other criteria")
    }

    func testSummaryNamesThePersonOrSaysRemoved() {
        var criteria = SmartCollectionCriteria(minimumRating: 3); criteria.personID = 7; criteria.personName = "Ann"
        XCTAssertEqual(criteria.summary, "3+ stars · Person: Ann")
        XCTAssertEqual(criteria.summary(people: [person(7, "Annie")]), "3+ stars · Person: Annie", "a rename is followed")
        XCTAssertEqual(criteria.summary(people: [person(7, nil)]), "3+ stars · Person: Person 7")
        XCTAssertEqual(criteria.summary(people: [person(8, "Bob")]), "3+ stars · Person (removed)")
        XCTAssertEqual(criteria.summary(people: []), "3+ stars · Person (removed)")
    }

    func testCountsIncludeThePersonCriterionAndVirtualCopiesFollowTheirMaster() {
        var copy = photo(3); copy.masterId = 1; copy.versionKey = "v3"
        let photos = [photo(1), photo(2), copy]
        var criteria = SmartCollectionCriteria(); criteria.personID = 7
        var gone = SmartCollectionCriteria(); gone.personID = 99
        let collections = [SmartCollection(id: 1, name: "a", criteria: criteria, createdAt: Date()),
                           SmartCollection(id: 2, name: "b", criteria: gone, createdAt: Date())]
        let counts = SmartCollectionCounts.counts(
            smartCollections: collections, photos: photos, keywords: [], keywordIDsByPhotoID: [:],
            metadataByPhotoID: [:], infoByPhotoID: [:], personIDsByPhotoID: [1: [7], 2: [8]])
        XCTAssertEqual(counts[1], 2, "photo 1 and its virtual copy 3")
        XCTAssertEqual(counts[2], 0)
    }

    @MainActor
    func testSavedFromFilterCapturesThePerson() {
        let model = CatalogModel()
        model.personFilterID = 5
        let captured = model.currentFilterCriteria
        XCTAssertEqual(captured.personID, 5)
        XCTAssertNil(captured.personName, "no such person in the (empty) list: no saved name")
        XCTAssertFalse(captured.isEmpty)
    }

    func testMergeRepointsCriteriaInTheSameTransactionAndDeleteLeavesThemDangling() async throws {
        let db = try CatalogDatabase(inMemory: true)
        let ann = try await db.createPerson(name: "Ann"), bob = try await db.createPerson(name: "Bob")
        let annID = try XCTUnwrap(ann.id), bobID = try XCTUnwrap(bob.id)
        var onAnn = SmartCollectionCriteria(minimumRating: 2); onAnn.personID = annID; onAnn.personName = "Ann"
        var onBob = SmartCollectionCriteria(); onBob.personID = bobID; onBob.personName = "Bob"
        _ = try await db.createSmartCollection(name: "Ann pics", criteria: onAnn)
        _ = try await db.createSmartCollection(name: "Bob pics", criteria: onBob)
        _ = try await db.createSmartCollection(name: "Rated", criteria: SmartCollectionCriteria(minimumRating: 4))
        _ = try await db.mergePeople(source: annID, into: bobID)
        let all = try await db.allSmartCollections()
        let byName = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0.criteria) })
        XCTAssertEqual(byName["Ann pics"]?.personID, bobID)
        XCTAssertEqual(byName["Ann pics"]?.personName, "Bob")
        XCTAssertEqual(byName["Ann pics"]?.minimumRating, 2, "other criteria kept")
        XCTAssertEqual(byName["Bob pics"]?.personID, bobID)
        XCTAssertNil(byName["Rated"]?.personID)

        try await db.deletePerson(id: bobID)
        let after = try await db.allSmartCollections()
        let dangling = after.first { $0.name == "Bob pics" }?.criteria
        XCTAssertEqual(dangling?.personID, bobID, "a deleted person's criterion stays and matches nothing")
        let people = try await db.peopleSummaries()
        XCTAssertEqual(dangling?.summary(people: people), "Person (removed)")
    }

    /// The merge rewrites only personID/personName in the raw JSON: unknown keys survive, unreadable rows are byte-identical and never
    /// fail the merge.
    func testMergeKeepsUnknownKeysAndLeavesUnreadableRowsAlone() async throws {
        let db = try CatalogDatabase(inMemory: true)
        let ann = try await db.createPerson(name: "Ann"), bob = try await db.createPerson()
        let annID = try XCTUnwrap(ann.id), bobID = try XCTUnwrap(bob.id)
        let rows: [(String, String)] = [
            ("known", #"{"extra":{"a":1},"minimumRating":2,"personID":\#(annID),"personName":"Ann"}"#),
            ("unrecognised", #"{"flag":"someFutureFlag","personID":\#(annID)}"#),
            ("corrupt", "not json at all"),
            ("other", #"{"personID":999,"personName":"Zed"}"#)
        ]
        try await db.dbQueue.write { conn in
            for (name, json) in rows {
                try conn.execute(sql: "INSERT INTO smart_collection (name, criteria, createdAt) VALUES (?, ?, ?)", arguments: [name, json, Date()])
            }
        }
        let moved = try await db.mergePeople(source: annID, into: bobID)
        XCTAssertEqual(moved, 0)
        let stored = try await db.dbQueue.read { conn in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(conn, sql: "SELECT name, criteria FROM smart_collection").map { ($0["name"] as String, $0["criteria"] as String) })
        }
        let known = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(stored["known"]).utf8)) as? [String: Any])
        XCTAssertEqual(known["personID"] as? Int64, bobID)
        XCTAssertEqual(known["personName"] as? String, "Ann", "the unnamed survivor took Ann's name in the merge")
        XCTAssertEqual((known["extra"] as? [String: Int])?["a"], 1, "an unknown key survives")
        XCTAssertEqual(known["minimumRating"] as? Int, 2)
        XCTAssertEqual(stored["unrecognised"], rows[1].1, "byte-identical")
        XCTAssertEqual(stored["corrupt"], rows[2].1, "byte-identical, and the merge did not fail")
        XCTAssertEqual(stored["other"], rows[3].1)
    }
}

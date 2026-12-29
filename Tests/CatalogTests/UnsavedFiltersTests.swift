import XCTest
@testable import PhotoApp

/// Saving a smart collection clears the filters it cannot keep (date, availability): the user is told, not left to wonder where the chip went.
final class UnsavedFiltersTests: XCTestCase {
    func testWhichFiltersAreNamed() {
        XCTAssertEqual(UnsavedFilters.names(dateFilter: nil, availabilityFilter: .all), [])
        XCTAssertEqual(UnsavedFilters.names(dateFilter: .year(2023), availabilityFilter: .all), ["date"])
        XCTAssertEqual(UnsavedFilters.names(dateFilter: .unknown, availabilityFilter: .all), ["date"])
        XCTAssertEqual(UnsavedFilters.names(dateFilter: nil, availabilityFilter: .offline), ["availability"])
        XCTAssertEqual(UnsavedFilters.names(dateFilter: .year(2023), availabilityFilter: .offline), ["date", "availability"])
    }

    func testTheWording() {
        XCTAssertNil(UnsavedFilters.message(for: []))
        XCTAssertEqual(UnsavedFilters.message(for: ["date"]), "The date filter isn't part of a smart collection, so it was cleared.")
        XCTAssertEqual(UnsavedFilters.message(for: ["date", "availability"]),
                       "The date and availability filters aren't part of a smart collection, so they were cleared.")
    }

    @MainActor
    func testSavingWithADateFilterOnWarnsAndClearsIt() async throws {
        let db = try CatalogDatabase(inMemory: true)
        _ = try await db.importPhotos(at: [URL(fileURLWithPath: "/tmp/uf/a.jpg")])
        let suite = "UnsavedFiltersTests"
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        let model = CatalogModel(database: db, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await model.refresh()
        model.minimumRating = 3
        model.dateFilter = .year(2023)
        let saved = await model.saveFiltersAsSmartCollection(name: "Good ones")
        XCTAssertTrue(saved)
        XCTAssertNil(model.dateFilter, "cleared, as before")
        XCTAssertEqual(model.postedFeedback.map(\.message), ["The date filter isn't part of a smart collection, so it was cleared."])
        XCTAssertEqual(model.postedFeedback.first?.kind, .warning)

        // Nothing unsaved on: no extra feedback.
        model.postedFeedback.removeAll()
        model.minimumRating = 4
        _ = await model.saveFiltersAsSmartCollection(name: "Great ones")
        XCTAssertTrue(model.postedFeedback.isEmpty)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    @MainActor
    func testUpdateWarnsOnlyWhenTheBarIsReallyReset() async throws {
        let db = try CatalogDatabase(inMemory: true)
        _ = try await db.importPhotos(at: [URL(fileURLWithPath: "/tmp/uf/b.jpg")])
        let suite = "UnsavedFiltersTests2"
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        let model = CatalogModel(database: db, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await model.refresh()
        model.minimumRating = 2
        _ = await model.saveFiltersAsSmartCollection(name: "Base")
        model.postedFeedback.removeAll()
        let smart = try XCTUnwrap(model.smartCollections.first)

        // Viewing the collection: the bar is reset, so the date filter IS cleared and the warning is right.
        XCTAssertEqual(model.selectedFilter, .smartCollection(try XCTUnwrap(smart.id)))
        model.minimumRating = 5
        model.dateFilter = .year(2020)
        await model.updateSmartCollectionFromFilters(smart)
        XCTAssertNil(model.dateFilter)
        XCTAssertEqual(model.postedFeedback.count, 1)

        // Viewing something else: the filters stay on, so no "was cleared" sentence.
        model.postedFeedback.removeAll()
        model.selectedFilter = .allPhotos
        await model.refresh()
        model.minimumRating = 3
        model.dateFilter = .year(2021)
        await model.updateSmartCollectionFromFilters(smart)
        XCTAssertEqual(model.dateFilter, .year(2021))
        XCTAssertTrue(model.postedFeedback.isEmpty)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    @MainActor
    func testAnUnnamedPersonAndAnUnsavedFilterShowAsOneNote() async throws {
        let db = try CatalogDatabase(inMemory: true)
        _ = try await db.importPhotos(at: [URL(fileURLWithPath: "/tmp/uf/c.jpg")])
        let person = try await db.createPerson()   // no name
        let suite = "UnsavedFiltersTests3"
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        let model = CatalogModel(database: db, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await model.refresh()
        model.personFilterID = person.id
        model.availabilityFilter = .offline
        _ = await model.saveFiltersAsSmartCollection(name: "Someone")
        XCTAssertEqual(model.postedFeedback.count, 1, "two warnings would hide each other: one toast carries both")
        let text = try XCTUnwrap(model.postedFeedback.first?.message)
        XCTAssertTrue(text.contains("Name them in People"), text)
        XCTAssertTrue(text.contains("The availability filter isn't part of a smart collection"), text)
        XCTAssertEqual(model.availabilityFilter, .all, "cleared")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    @MainActor
    func testAnUnnamedPersonAloneKeepsItsOldWarning() async throws {
        let db = try CatalogDatabase(inMemory: true)
        _ = try await db.importPhotos(at: [URL(fileURLWithPath: "/tmp/uf/d.jpg")])
        let person = try await db.createPerson()
        let suite = "UnsavedFiltersTests4"
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        let model = CatalogModel(database: db, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        await model.refresh()
        model.personFilterID = person.id
        _ = await model.saveFiltersAsSmartCollection(name: "Someone")
        XCTAssertEqual(model.postedFeedback.map(\.title), ["This person has no name"])
        XCTAssertEqual(model.postedFeedback.first?.message, "Regrouping can remove them. Name them in People to keep this collection working.")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

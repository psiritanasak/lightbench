import XCTest
@testable import PhotoApp

/// The Library's date filter: buckets are counted and matched with the SAME UTC period the `date:` search term uses.
final class DateBucketsTests: XCTestCase {
    private func epoch(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0, _ s: Int = 0) -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let date = calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s))
        return date?.timeIntervalSince1970 ?? .nan
    }

    private func photo(_ id: Int64) -> Photo {
        Photo(id: id, path: "/p/\(id).jpg", filename: "\(id).jpg", fileSize: 1, importedAt: Date(timeIntervalSince1970: 0))
    }

    private func metadata(_ id: Int64, _ captureDate: Double?) -> PhotoMetadata {
        PhotoMetadata(photoId: id, fileSize: 1, mtime: 1, readerRevision: PhotoMetadata.currentReaderRevision, captureDate: captureDate, scannedAt: Date(timeIntervalSince1970: 0))
    }

    private func world(_ dates: [Double?]) -> (photos: [Photo], metadata: [Int64: PhotoMetadata]) {
        var photos: [Photo] = [], map: [Int64: PhotoMetadata] = [:]
        for (index, date) in dates.enumerated() {
            let id = Int64(index + 1)
            photos.append(photo(id))
            if let date { map[id] = metadata(id, date) }
        }
        return (photos, map)
    }

    func testCountsYearsMonthsAndUnknownNewestFirst() {
        let w = world([epoch(2023, 3, 14), epoch(2023, 3, 1), epoch(2023, 12, 31), epoch(2021, 7, 4), nil, nil])
        let b = DateBuckets.build(photos: w.photos, metadataByPhotoID: w.metadata)
        XCTAssertEqual(b.years.map(\.year), [2023, 2021])
        XCTAssertEqual(b.years[0].count, 3)
        XCTAssertEqual(b.years[0].months, [.init(month: 12, count: 1), .init(month: 3, count: 2)])
        XCTAssertEqual(b.years[1].months, [.init(month: 7, count: 1)])
        XCTAssertEqual(b.unknownCount, 2, "no metadata row and no capture date both count as unknown")
        XCTAssertTrue(b.hasDates)
        XCTAssertEqual(b.count(for: .month(year: 2023, month: 3)), 2)
        XCTAssertEqual(b.count(for: .year(2020)), 0)
        XCTAssertEqual(b.count(for: .unknown), 2)
    }

    func testTheBoundariesOfAYearAndAMonthAreUTCAndHalfOpen() {
        // The last second of 2022 and the first second of 2023 land in different years; likewise across a month end and a leap day.
        let w = world([epoch(2022, 12, 31, 23, 59, 59), epoch(2023, 1, 1, 0, 0, 0), epoch(2024, 2, 29, 23, 59, 59), epoch(2024, 3, 1, 0, 0, 0)])
        let b = DateBuckets.build(photos: w.photos, metadataByPhotoID: w.metadata)
        XCTAssertEqual(b.count(for: .year(2022)), 1)
        XCTAssertEqual(b.count(for: .year(2023)), 1)
        XCTAssertEqual(b.count(for: .month(year: 2024, month: 2)), 1)
        XCTAssertEqual(b.count(for: .month(year: 2024, month: 3)), 1)
        XCTAssertTrue(DateBucket.year(2022).matches(captureDate: w.metadata[1]?.captureDate))
        XCTAssertFalse(DateBucket.year(2022).matches(captureDate: w.metadata[2]?.captureDate))
    }

    /// The point of sharing `SearchQuery.datePeriod`: every bucket's count equals what the `date:` search term finds, and
    /// `DateBucket.matches` selects exactly the same photos.
    func testABucketAndTheMatchingDateSearchAgree() {
        var dates: [Double?] = [nil, nil]
        for year in [2019, 2020, 2021] { for month in 1...12 { for day in [1, 15, 28] { dates.append(epoch(year, month, day, day == 28 ? 23 : 0, 59, 59)) } } }
        let w = world(dates)
        let b = DateBuckets.build(photos: w.photos, metadataByPhotoID: w.metadata)
        func searchCount(_ term: String) -> Int {
            let query = SearchQuery(parsing: "date:\(term)")
            return w.photos.filter { query.matches($0, metadata: w.metadata[$0.id ?? 0], keywordNames: []) }.count
        }
        for year in b.years {
            let bucket = DateBucket.year(year.year)
            XCTAssertEqual(year.count, searchCount(bucket.searchTerm ?? ""), "\(year.year)")
            XCTAssertEqual(w.photos.filter { bucket.matches(captureDate: w.metadata[$0.id ?? 0]?.captureDate) }.count, year.count)
            for month in year.months {
                let m = DateBucket.month(year: year.year, month: month.month)
                XCTAssertEqual(month.count, searchCount(m.searchTerm ?? ""), "\(m.title)")
                XCTAssertEqual(w.photos.filter { m.matches(captureDate: w.metadata[$0.id ?? 0]?.captureDate) }.count, month.count)
            }
        }
        XCTAssertEqual(w.photos.filter { DateBucket.unknown.matches(captureDate: w.metadata[$0.id ?? 0]?.captureDate) }.count, 2)
    }

    func testAnImpossibleDateIsUnknownNotACrash() {
        let w = world([.nan, .infinity, epoch(2023, 5, 5)])
        let b = DateBuckets.build(photos: w.photos, metadataByPhotoID: w.metadata)
        XCTAssertEqual(b.unknownCount, 2)
        XCTAssertEqual(b.count(for: .year(2023)), 1)
    }

    func testNoPhotosAndCancellation() {
        XCTAssertTrue(DateBuckets.build(photos: [], metadataByPhotoID: [:]).isEmpty)
        let w = world(Array(repeating: epoch(2023, 1, 1), count: 5000))
        XCTAssertTrue(DateBuckets.build(photos: w.photos, metadataByPhotoID: w.metadata, isCancelled: { true }).isEmpty, "a cancelled count returns nothing, never a partial one")
    }

    func testTitlesAndSearchTerms() {
        XCTAssertEqual(DateBucket.year(2023).searchTerm, "2023")
        XCTAssertEqual(DateBucket.month(year: 2023, month: 3).searchTerm, "2023-03")
        XCTAssertNil(DateBucket.unknown.searchTerm)
        XCTAssertEqual(DateBucket.unknown.title, "No Date")
        XCTAssertEqual(DateBucket.month(year: 2023, month: 3).title(locale: Locale(identifier: "en_US")), "March 2023")
        XCTAssertEqual(DateBucket.month(year: 2023, month: 8).title(locale: Locale(identifier: "en_US")), "August 2023")
        for month in 1...12 {
            let title = DateBucket.month(year: 2023, month: month).title
            XCTAssertFalse(title.hasPrefix("M0") || title.hasPrefix("M1"), "a month must be named, not numbered: \(title)")
        }
    }

    // MARK: The filter inside LibraryFilterSort

    func testTheFilterNarrowsAndComposesWithTheOtherFilters() {
        var w = world([epoch(2023, 3, 14), epoch(2023, 8, 2), epoch(2021, 7, 4), nil])
        w.photos[0].rating = 5
        func ids(_ date: DateBucket?, rating: Int = 0) -> [Int64] {
            LibraryFilterSort.apply(to: w.photos, sort: .dateOldest, minimumRating: rating, flagFilter: .all, searchText: "",
                                    metadataByPhotoID: w.metadata, dateFilter: date).compactMap(\.id).sorted()
        }
        XCTAssertEqual(ids(nil), [1, 2, 3, 4])
        XCTAssertEqual(ids(.year(2023)), [1, 2])
        XCTAssertEqual(ids(.month(year: 2023, month: 3)), [1])
        XCTAssertEqual(ids(.unknown), [4])
        XCTAssertEqual(ids(.year(2023), rating: 5), [1], "ANDed with the rating filter")
        XCTAssertEqual(ids(.year(1999)), [])
    }

    func testTheFilterStateCountsDateAsAMenuFilter() {
        var s = LibraryFilterState()
        XCTAssertFalse(s.isActive)
        s.dateFilter = .year(2023)
        XCTAssertTrue(s.isDateActive)
        XCTAssertEqual(s.activeCount, 1)
        XCTAssertEqual(s.menuFilterCount, 1)
        s.searchText = "a"
        XCTAssertEqual(s.activeCount, 2)
        XCTAssertEqual(s.activeCount, s.menuFilterCount + 1, "the invariant between the two counts still holds")
    }

    func testTheWidthTokenIsPartOfTheFullRowAndSourcePinned() throws {
        typealias L = LibraryFilterBarLayout
        XCTAssertEqual(L.fullRowWidth(showsPeople: false, showsDate: true) - L.fullRowWidth(showsPeople: false), L.dateWidth + L.spacing)
        let wide = L.fullRowWidth(showsPeople: false, showsDate: true)
        XCTAssertEqual(L.mode(forWidth: wide, showsPeople: false, showsDate: true), .full)
        XCTAssertEqual(L.mode(forWidth: wide - 0.5, showsPeople: false, showsDate: true), .collapsed)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let model = try String(contentsOf: root.appendingPathComponent("Sources/UI/CatalogModel.swift"), encoding: .utf8)
        // Every reset that clears the other filters clears the date too (Clear, Clear Filters, and a new smart collection).
        XCTAssertEqual(model.components(separatedBy: "dateFilter = nil").count - 1, 3)
        XCTAssertTrue(model.contains("dateFilter: dateFilter"))
    }
}

/// The model side: the camera-data scan's rows turn into counts off the main thread, the filter narrows the grid, Clear resets it.
@MainActor
final class DateBucketsModelTests: XCTestCase {
    private let suiteName = "DateBucketsModelTests"
    override func setUp() { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
    override func tearDown() { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

    private func epoch(_ y: Int, _ m: Int) -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar.date(from: DateComponents(year: y, month: m, day: 10, hour: 9))?.timeIntervalSince1970 ?? .nan
    }

    func testCountsArriveAfterTheCameraDataDoesAndTheFilterNarrowsTheGrid() async throws {
        let db = try CatalogDatabase(inMemory: true)
        _ = try await db.importPhotos(at: (1...4).map { URL(fileURLWithPath: "/tmp/dbm/p\($0).jpg") })
        let ids = try await db.allPhotos().compactMap(\.id).sorted()
        let dates: [Double?] = [epoch(2023, 3), epoch(2023, 3), epoch(2022, 1), nil]
        try await db.saveMetadata(zip(ids, dates).compactMap { id, date in
            date.map { PhotoMetadata(photoId: id, fileSize: 1, mtime: 1, readerRevision: PhotoMetadata.currentReaderRevision, captureDate: $0, scannedAt: Date()) }
        })
        let model = CatalogModel(database: db, defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        XCTAssertTrue(model.dateBuckets.isEmpty)
        await model.refresh()
        for _ in 0..<300 where !model.dateBuckets.hasDates { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.dateBuckets.count(for: .year(2023)), 2)
        XCTAssertEqual(model.dateBuckets.count(for: .month(year: 2022, month: 1)), 1)
        XCTAssertEqual(model.dateBuckets.unknownCount, 1)

        let all = model.displayedPhotos.count
        XCTAssertEqual(all, 4)
        model.dateFilter = .year(2023)
        XCTAssertEqual(model.displayedPhotos.count, 2)
        XCTAssertTrue(model.libraryFilterState.isDateActive)
        model.dateFilter = .unknown
        XCTAssertEqual(model.displayedPhotos.count, 1)
        model.clearFiltersKeepingSort()
        XCTAssertNil(model.dateFilter)
        XCTAssertEqual(model.displayedPhotos.count, 4)
        model.dateFilter = .year(2022)
        model.clearLibraryFilters()
        XCTAssertNil(model.dateFilter)
    }
}

/// The counts follow everything the sidebar selection depends on, not only the photo list and the camera data.
final class DateBucketsTriggerTests: XCTestCase {
    func testEveryInputOfTheSelectionTriggersARecount() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let model = try String(contentsOf: root.appendingPathComponent("Sources/UI/CatalogModel.swift"), encoding: .utf8)
        for property in ["photos: [Photo]", "metadataByPhotoID", "smartCollections: [SmartCollection]", "keywordIDsByPhotoID", "infoByPhotoID", "personIDsByPhotoID"] {
            let line = try XCTUnwrap(model.components(separatedBy: "\n").first { $0.contains("@Published private(set) var \(property)") }, property)
            XCTAssertTrue(line.contains("scheduleDateBuckets()"), "\(property) feeds smartCollectionSourcePhotos but does not schedule a date recount")
        }
    }
}

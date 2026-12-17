import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoApp

/// The launch catch-up for Smart Previews: the pure rule, then the model wiring (once per launch, automatic so the Background Tasks policy
/// holds and replays it) and the source pins.
@MainActor
final class SmartPreviewCatchUpTests: XCTestCase {
    private var dir: URL!
    private var db: CatalogDatabase!
    private var catalog: CatalogModel!
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = try CatalogDatabase(inMemory: true)
        suite = "SmartPreviewCatchUpTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        catalog = CatalogModel(database: db, defaults: defaults)
        catalog.smartPreviews.store = SmartPreviewStore(directory: dir.appendingPathComponent("previews"))
        catalog.installSmartPreviewQueueIfNeeded()
    }

    override func tearDownWithError() throws {
        catalog.backgroundWork.stopMonitoring()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Pure rule

    private func photo(_ id: Int64, size: Int64? = nil, master: Int64? = nil) -> Photo {
        Photo(id: id, path: "/p/\(master ?? id).jpg", filename: "\(id).jpg", fileSize: size, importedAt: Date(timeIntervalSince1970: 0),
              masterId: master, versionKey: master == nil ? nil : "k\(id)", versionName: master == nil ? nil : "Copy")
    }

    private func record(_ owner: Int64, fileSize: Int64 = 100) -> SmartPreviewRecord {
        SmartPreviewRecord(
            photoId: owner, cacheKey: String(repeating: "a", count: 64), fileSize: fileSize, mtime: 50, pixelWidth: 10, pixelHeight: 10,
            longEdge: 10, formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: "imageio", colorSpace: "displayP3", bytes: 10,
            orientationBaked: true, builtAt: Date(timeIntervalSince1970: 0))
    }

    private func ids(_ photos: [Photo]) -> [Int64] { photos.compactMap(\.id) }

    private func rule(
        _ photos: [Photo], offline: Set<Int64> = [], valid: Set<Int64> = [], records: [SmartPreviewRecord] = [], pref: Bool = true,
        cap: Int64 = 0, used: Int64 = 0, limit: Int = 1000
    ) -> [Int64] {
        ids(SmartPreviewCatchUp.photosToBuild(
            photos: photos, offlinePhotoIDs: offline, validPreviewOwnerIDs: valid, records: records, buildOnImportPreference: pref,
            capBytes: cap, bytesUsed: used, limit: limit))
    }

    func testPreferenceOffMeansNothing() {
        XCTAssertEqual(rule([photo(1), photo(2)], pref: false), [])
        XCTAssertEqual(rule([photo(1), photo(2)], pref: true), [1, 2])
    }

    func testOfflinePhotosAndTheirVirtualCopiesAreSkipped() {
        XCTAssertEqual(rule([photo(1), photo(2), photo(3, master: 2)], offline: [2]), [1], "a copy of an offline master is offline too")
        XCTAssertEqual(rule([photo(1), photo(3, master: 2)], offline: [3]), [1])
    }

    func testAValidPreviewIsSkipped() {
        XCTAssertEqual(rule([photo(1, size: 100), photo(2, size: 100)], valid: [1], records: [record(1)]), [2])
    }

    func testAPreviewThatIsNotValidIsIncluded() {
        XCTAssertEqual(rule([photo(1, size: 100)], valid: [], records: [record(1)]), [1], "wrong format or missing file: not in the valid set")
    }

    func testAStalePreviewWhoseOriginalChangedSizeIsIncluded() {
        XCTAssertEqual(rule([photo(1, size: 999)], valid: [1], records: [record(1, fileSize: 100)]), [1])
        XCTAssertEqual(rule([photo(1, size: nil)], valid: [1], records: [record(1)]), [], "no catalog size: the queue's own stat decides later")
    }

    func testVirtualCopiesShareOneBuild() {
        XCTAssertEqual(rule([photo(1), photo(5, master: 1), photo(6, master: 1)]), [1])
        XCTAssertEqual(rule([photo(5, master: 1), photo(1)]), [5], "one target per owner")
        XCTAssertEqual(rule([photo(1), photo(5, master: 1)], valid: [1], records: [record(1)]), [], "copies share the master's preview")
    }

    func testCapAndLimit() {
        XCTAssertEqual(rule([photo(1)], cap: 1000, used: 900), [], "at 90% of the cap: eviction would undo the work")
        XCTAssertEqual(rule([photo(1)], cap: 1000, used: 899), [1])
        XCTAssertEqual(rule([photo(1)], cap: 0, used: 10_000_000), [1], "no limit")
        XCTAssertEqual(rule([photo(1), photo(2), photo(3)], limit: 2), [1, 2])
        XCTAssertEqual(rule([photo(1)], limit: 0), [])
    }

    // MARK: Model wiring

    @MainActor private final class FakePower: PowerStateProvider {
        var current = PowerSnapshot()
        var handler: (@MainActor (PowerSnapshot) -> Void)?
        func start(onChange: @escaping @MainActor (PowerSnapshot) -> Void) { handler = onChange }
        func stop() { handler = nil }
        func emit(_ snapshot: PowerSnapshot) { current = snapshot; handler?(snapshot) }
    }

    private func writeJPEG(_ name: String) throws -> URL {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let image = try XCTUnwrap(context.makeImage())
        let url = dir.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func importTwo() async throws {
        _ = try await db.importPhotos(at: [try writeJPEG("a.jpg"), try writeJPEG("b.jpg")])
    }

    private func previews() async -> [SmartPreviewRecord] { (try? await db.allSmartPreviews()) ?? [] }

    private func waitUntilIdle() async throws {
        let deadline = Date().addingTimeInterval(20)
        while catalog.smartPreviews.queue?.isBusy ?? false {
            if Date() > deadline { XCTFail("queue did not finish"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
    }

    func testCatchUpBuildsMissingPreviewsOncePerLaunch() async throws {
        try await importTwo()
        catalog.preferences.smartPreviewsBuildOnImport = true
        let first = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(first, 2)
        try await waitUntilIdle()
        let rows = await previews()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(catalog.postedFeedback.isEmpty, "an automatic run is silent on success")
        let second = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(second, 0, "once per launch")
        // Even with every preview gone again, the same launch does not run it a second time.
        _ = await catalog.deleteAllSmartPreviews()
        await catalog.refreshSmartPreviewSnapshot()
        let again = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(again, 0, "once per launch, even when previews are missing again")
        XCTAssertFalse(catalog.smartPreviews.queue?.isBusy ?? true)
        // A new launch (flag reset) finds the two missing previews again and builds them ...
        catalog.smartPreviews.catchUpDone = false
        let third = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(third, 2)
        try await waitUntilIdle()
        // ... and the launch after that finds everything current and enqueues nothing.
        catalog.smartPreviews.catchUpDone = false
        await catalog.refreshSmartPreviewSnapshot()
        let fourth = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(fourth, 0)
        XCTAssertFalse(catalog.smartPreviews.queue?.isBusy ?? true)
    }

    func testCatchUpDoesNothingWithThePreferenceOff() async throws {
        try await importTwo()
        let count = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(count, 0)
        XCTAssertFalse(catalog.smartPreviews.queue?.isBusy ?? true)
        let rows = await previews()
        XCTAssertTrue(rows.isEmpty)
        XCTAssertFalse(catalog.smartPreviews.catchUpDone, "the preference gate comes before the once-flag")
    }

    func testCatchUpIsAutomaticSoThePolicyHoldsAndReplaysIt() async throws {
        try await importTwo()
        catalog.preferences.smartPreviewsBuildOnImport = true
        let power = FakePower()
        catalog.backgroundWork.startMonitoring(provider: power)
        power.emit(PowerSnapshot(lowPowerMode: true, thermal: .nominal))
        let count = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(catalog.backgroundWork.heldBuilds.count, 1, "held like any automatic build")
        XCTAssertFalse(catalog.smartPreviews.queue?.isBusy ?? true)
        try await Task.sleep(nanoseconds: 200_000_000)
        let heldRows = await previews()
        XCTAssertTrue(heldRows.isEmpty)
        power.emit(PowerSnapshot())
        XCTAssertTrue(catalog.backgroundWork.heldBuilds.isEmpty)
        try await waitUntilIdle()
        let rows = await previews()
        XCTAssertEqual(rows.count, 2, "replayed on release")
    }

    func testCatchUpSkipsAnOfflineDrive() async throws {
        let ghost = "/Volumes/PA_NoSuchVolume_\(UUID().uuidString.prefix(8))/x.jpg"
        let row = Photo(id: nil, path: ghost, filename: "x.jpg", fileSize: nil, importedAt: Date())
        try await db.dbQueue.write { database in var copy = row; try copy.insert(database) }
        catalog.preferences.smartPreviewsBuildOnImport = true
        let count = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(count, 0)
    }

    // MARK: Source pins

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testSourcePins() throws {
        let model = try source("Sources/UI/CatalogModel+SmartPreviews.swift")
        XCTAssertTrue(model.contains("return buildSmartPreviews(for: targets, automatic: true)"), "automatic, or the policy hold is bypassed")
        XCTAssertTrue(model.contains("guard !center.catchUpDone, preferences.smartPreviewsBuildOnImport"))
        // Runs from startSmartPreviews' task, after the snapshot refresh and the cap, and only there.
        let start = try XCTUnwrap(model.range(of: "func startSmartPreviews"))
        let body = String(model[start.lowerBound...])
        let refresh = try XCTUnwrap(body.range(of: "await self.refreshSmartPreviewSnapshot()"))
        let cap = try XCTUnwrap(body.range(of: "await self.enforceSmartPreviewCap()"))
        let catchUp = try XCTUnwrap(body.range(of: "await self.runSmartPreviewCatchUp()"))
        XCTAssertTrue(refresh.lowerBound < cap.lowerBound && cap.lowerBound < catchUp.lowerBound)
        let catalogModel = try source("Sources/UI/CatalogModel.swift")
        XCTAssertFalse(catalogModel.contains("runSmartPreviewCatchUp"), "init never calls it: it cannot delay openSettled")
        XCTAssertTrue(catalogModel.contains("if !CatalogDatabase.isRunningUnderXCTest { await MainActor.run { self?.startSmartPreviews"))
        let prefs = try source("Sources/UI/PreferencesView.swift")
        XCTAssertTrue(prefs.contains("the next launch builds the missing ones"))
        XCTAssertFalse(prefs.contains("are not built automatically"))
    }
}

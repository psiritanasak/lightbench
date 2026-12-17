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

    private func photo(_ id: Int64) -> Photo {
        Photo(id: id, path: "/p/\(id).jpg", filename: "\(id).jpg", fileSize: nil, importedAt: Date(timeIntervalSince1970: 0))
    }

    private func record(_ owner: Int64, bytes: Int64 = 100) -> SmartPreviewRecord {
        SmartPreviewRecord(
            photoId: owner, cacheKey: String(repeating: "a", count: 64), fileSize: 100, mtime: 50, pixelWidth: 10, pixelHeight: 10,
            longEdge: 10, formatVersion: SmartPreviewRecord.currentFormatVersion, decoderVersion: "imageio", colorSpace: "displayP3", bytes: bytes,
            orientationBaked: true, builtAt: Date(timeIntervalSince1970: 0))
    }

    private func plan(
        wanted: [Int64], photos: [Int64]? = nil, offline: Set<Int64> = [], valid: Set<Int64> = [], skip: Set<Int64> = [],
        pref: Bool = true, budget: Int = Int.max, limit: Int = 1000
    ) -> SmartPreviewCatchUp.Plan {
        SmartPreviewCatchUp.plan(
            wanted: wanted, photos: (photos ?? wanted).map(photo), offlinePhotoIDs: offline, validPreviewOwnerIDs: valid,
            failureSkipOwnerIDs: skip, buildOnImportPreference: pref, budget: budget, limit: limit)
    }

    private func built(_ plan: SmartPreviewCatchUp.Plan) -> [Int64] { plan.build.compactMap(\.id) }

    func testNothingWantedMeansNothingEvenWithPhotosWithoutPreviews() {
        let result = SmartPreviewCatchUp.plan(
            wanted: [], photos: [photo(1), photo(2)], offlinePhotoIDs: [], validPreviewOwnerIDs: [], buildOnImportPreference: true)
        XCTAssertEqual(result, SmartPreviewCatchUp.Plan(), "no backfill of a library")
    }

    func testPreferenceOffMeansNothing() {
        XCTAssertEqual(plan(wanted: [1, 2], pref: false), SmartPreviewCatchUp.Plan())
        XCTAssertEqual(built(plan(wanted: [1, 2])), [1, 2])
    }

    func testOfflineStaysWantedValidAndGoneAndFailedAreResolved() {
        let result = plan(wanted: [1, 2, 3, 4, 5], photos: [1, 2, 3, 4], offline: [2], valid: [3], skip: [4])
        XCTAssertEqual(built(result), [1])
        XCTAssertEqual(result.resolved, [3, 4, 5], "valid preview, known failure, photo gone")
        XCTAssertFalse(result.resolved.contains(2), "an offline drive stays wanted")
    }

    func testBudgetAndLimitCapTheBatchInWantedOrder() {
        XCTAssertEqual(built(plan(wanted: [1, 2, 3], budget: 2)), [1, 2])
        XCTAssertEqual(built(plan(wanted: [1, 2, 3], limit: 1)), [1])
        let none = plan(wanted: [1, 2], budget: 0)
        XCTAssertEqual(built(none), [])
        XCTAssertTrue(none.budgetExhausted)
        XCTAssertFalse(plan(wanted: [1], valid: [1], budget: 0).budgetExhausted, "nothing left to build: not an exhausted budget")
        XCTAssertFalse(plan(wanted: [1], budget: 5).budgetExhausted)
    }

    func testBudgetFromCapUsedAndAverageSize() {
        XCTAssertEqual(SmartPreviewCatchUp.budget(capBytes: 0, bytesUsed: 999, records: []), Int.max)
        // 0.9 * 1000 - 100 = 800 free, average 100 bytes -> 8.
        XCTAssertEqual(SmartPreviewCatchUp.budget(capBytes: 1000, bytesUsed: 100, records: [record(1, bytes: 50), record(2, bytes: 150)]), 8)
        XCTAssertEqual(SmartPreviewCatchUp.budget(capBytes: 1000, bytesUsed: 900, records: [record(1)]), 0, "never negative")
        XCTAssertEqual(SmartPreviewCatchUp.budget(capBytes: 1000, bytesUsed: 5000, records: [record(1)]), 0)
        let fallback = SmartPreviewCatchUp.defaultPreviewBytes
        XCTAssertEqual(SmartPreviewCatchUp.budget(capBytes: fallback * 10, bytesUsed: 0, records: []), 9, "documented default size without rows")
    }

    func testWantedSetRules() {
        var set = SmartPreviewWantedSet()
        XCTAssertTrue(set.add([3, 1, 3, 2]))
        XCTAssertEqual(set.wanted, [3, 1, 2])
        XCTAssertFalse(set.add([1]))
        set.rotate([3])
        XCTAssertEqual(set.wanted, [1, 2, 3], "handled ids go behind the ones not reached")
        XCTAssertTrue(set.remove([2]))
        XCTAssertEqual(set.wanted, [1, 3])
        set.removeAll()
        XCTAssertTrue(set.wanted.isEmpty)
        var big = SmartPreviewWantedSet()
        big.add(Array(1...Int64(SmartPreviewWantedSet.maxWanted + 10)))
        XCTAssertEqual(big.wanted.count, SmartPreviewWantedSet.maxWanted)
        XCTAssertEqual(big.wanted.first, 11, "the oldest are forgotten first")
        var failing = SmartPreviewWantedSet()
        let key = SmartPreviewWantedSet.failureKey(owner: 7, size: 10, mtime: 1.5)
        failing.recordFailure(key)
        XCTAssertTrue(failing.hasFailure(owner: 7))
        XCTAssertFalse(failing.hasFailure(owner: 70), "owner 7 must not match 70")
        failing.dropFailures(owner: 7)
        XCTAssertFalse(failing.hasFailure(owner: 7))
    }

    func testPreferencesStoreIsSchemaTolerant() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertEqual(prefs.smartPreviewWantedSet, SmartPreviewWantedSet())
        defaults.set(["4", "junk", "5"], forKey: AppPreferences.Key.smartPreviewWanted)
        defaults.set(7, forKey: AppPreferences.Key.smartPreviewFailures)
        XCTAssertEqual(prefs.smartPreviewWantedSet.wanted, [4, 5])
        XCTAssertTrue(prefs.smartPreviewWantedSet.failures.isEmpty)
        prefs.smartPreviewWantedSet = SmartPreviewWantedSet(wanted: [9], failures: ["9|1|2"])
        XCTAssertEqual(AppPreferences(defaults: defaults).smartPreviewWantedSet, SmartPreviewWantedSet(wanted: [9], failures: ["9|1|2"]))
    }

    func testQuietSummaryHidesOnlyUnreachableOriginals() {
        func state(offline: Int, failed: [String]) -> SmartPreviewQueueState {
            var state = SmartPreviewQueueState()
            let targets = (0..<(offline + failed.count)).map { SmartPreviewTarget(ownerID: Int64($0 + 1), path: "/p/\($0)", filename: "\($0)") }
            state.enqueue(targets)
            for _ in 0..<offline { _ = state.next(); state.finish(.originalUnavailable) }
            for message in failed { _ = state.next(); state.finish(.failed(message)) }
            return state
        }
        XCTAssertEqual(SmartPreviewFeedback.summary(state(offline: 2, failed: []), automatic: true)?.kind, .incomplete, "the normal automatic run reports it")
        XCTAssertNil(SmartPreviewFeedback.summary(state(offline: 2, failed: []), automatic: true, quietUnavailable: true))
        let real = SmartPreviewFeedback.summary(state(offline: 2, failed: ["bad"]), automatic: true, quietUnavailable: true)
        XCTAssertEqual(real?.kind, .incomplete, "a real failure still alerts")
        XCTAssertFalse(real?.message.contains("offline") ?? true)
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

    /// A second app launch on the same catalog and preferences.
    private func relaunch() -> CatalogModel {
        let next = CatalogModel(database: db, defaults: defaults)
        next.smartPreviews.store = catalog.smartPreviews.store
        next.installSmartPreviewQueueIfNeeded()
        return next
    }

    private func waitUntilIdle(_ model: CatalogModel) async throws {
        let deadline = Date().addingTimeInterval(20)
        while model.smartPreviews.queue?.isBusy ?? false {
            if Date() > deadline { XCTFail("queue did not finish"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
    }

    func testAnAutomaticBuildIsWantedUntilBuiltAndALibraryWithoutPreviewsIsNotBackfilled() async throws {
        try await importTwo()
        catalog.preferences.smartPreviewsBuildOnImport = true
        let nothing = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(nothing, 0, "photos without previews, nothing wanted: no backfill")
        let photos = try await db.allPhotos()
        XCTAssertEqual(catalog.buildSmartPreviews(for: photos, automatic: true), 2)
        XCTAssertEqual(Set(catalog.smartPreviewWantedSet.wanted), Set(photos.compactMap(\.id)), "wanted as soon as an automatic build is queued")
        XCTAssertEqual(AppPreferences(defaults: defaults).smartPreviewWantedSet.wanted.count, 2, "persisted")
        try await waitUntilIdle(catalog)
        let rows = await previews()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(catalog.smartPreviewWantedSet.wanted.isEmpty, "a built id leaves the set")
        XCTAssertTrue(catalog.postedFeedback.isEmpty)
    }

    func testAManualBuildIsNotRemembered() async throws {
        try await importTwo()
        let photos = try await db.allPhotos()
        catalog.buildSmartPreviews(for: photos, automatic: false)
        XCTAssertTrue(catalog.smartPreviewWantedSet.wanted.isEmpty)
        try await waitUntilIdle(catalog)
    }

    func testHeldAtQuitIsBuiltAfterTheNextLaunchOncePerLaunch() async throws {
        try await importTwo()
        catalog.preferences.smartPreviewsBuildOnImport = true
        let power = FakePower()
        catalog.backgroundWork.startMonitoring(provider: power)
        power.emit(PowerSnapshot(lowPowerMode: true, thermal: .nominal))
        let photos = try await db.allPhotos()
        catalog.buildSmartPreviews(for: photos, automatic: true)
        XCTAssertEqual(catalog.backgroundWork.heldBuilds.count, 1)
        let before = await previews()
        XCTAssertTrue(before.isEmpty)
        catalog.backgroundWork.stopMonitoring() // quit: the in-memory held list is gone

        let next = relaunch()
        let count = await next.runSmartPreviewCatchUp()
        XCTAssertEqual(count, 2)
        try await waitUntilIdle(next)
        let rows = await previews()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(next.smartPreviewWantedSet.wanted.isEmpty)
        let again = await next.runSmartPreviewCatchUp()
        XCTAssertEqual(again, 0, "once per launch")
        next.smartPreviews.catchUpDone = false
        let third = await next.runSmartPreviewCatchUp()
        XCTAssertEqual(third, 0, "nothing wanted any more")
    }

    func testTheSameLaunchNeverRunsTheCatchUpTwiceEvenIfIdsAreWantedAgain() async throws {
        try await importTwo()
        catalog.preferences.smartPreviewsBuildOnImport = true
        let photos = try await db.allPhotos()
        catalog.withWantedSet { $0.add(photos.compactMap(\.id)) }
        let first = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(first, 2)
        try await waitUntilIdle(catalog)
        try await db.deleteAllSmartPreviews() // behind the model's back
        await catalog.refreshSmartPreviewSnapshot()
        catalog.withWantedSet { $0.add(photos.compactMap(\.id)) }
        let second = await catalog.runSmartPreviewCatchUp()
        XCTAssertEqual(second, 0, "once per launch")
    }

    func testAnUnreachableRunOfIdsCannotStarveTheOnesBehindIt() async throws {
        let urls = [try writeJPEG("a.jpg"), try writeJPEG("b.jpg"), try writeJPEG("c.jpg")]
        _ = try await db.importPhotos(at: urls)
        catalog.preferences.smartPreviewsBuildOnImport = true
        let photos = try await db.allPhotos().sorted { $0.filename < $1.filename }
        try FileManager.default.removeItem(atPath: photos[0].path)
        try FileManager.default.removeItem(atPath: photos[1].path)
        let ids = photos.compactMap(\.id)
        catalog.withWantedSet { $0.add(ids) }
        let first = relaunch()
        first.smartPreviews.catchUpLimit = 2
        _ = await first.runSmartPreviewCatchUp()
        try await waitUntilIdle(first)
        XCTAssertEqual(first.smartPreviewWantedSet.wanted, [ids[2], ids[0], ids[1]], "the handled, unreachable ids moved behind the rest")
        let second = relaunch()
        second.smartPreviews.catchUpLimit = 2
        _ = await second.runSmartPreviewCatchUp()
        try await waitUntilIdle(second)
        let rows = await previews()
        XCTAssertEqual(rows.map(\.photoId), [ids[2]], "the third photo is built on the next launch")
    }

    func testCatchUpIsAutomaticSoThePolicyHoldsAndReplaysIt() async throws {
        try await importTwo()
        catalog.preferences.smartPreviewsBuildOnImport = true
        let photos = try await db.allPhotos()
        // A previous launch queued them and quit.
        catalog.withWantedSet { $0.add(photos.compactMap(\.id)) }
        let next = relaunch()
        let power = FakePower()
        next.backgroundWork.startMonitoring(provider: power)
        defer { next.backgroundWork.stopMonitoring() }
        power.emit(PowerSnapshot(lowPowerMode: true, thermal: .nominal))
        let count = await next.runSmartPreviewCatchUp()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(next.backgroundWork.heldBuilds.count, 1, "held like any automatic build")
        try await Task.sleep(nanoseconds: 200_000_000)
        let heldRows = await previews()
        XCTAssertTrue(heldRows.isEmpty)
        power.emit(PowerSnapshot())
        XCTAssertTrue(next.backgroundWork.heldBuilds.isEmpty)
        try await waitUntilIdle(next)
        let rows = await previews()
        XCTAssertEqual(rows.count, 2, "replayed on release")
    }

    func testDiscardAndDeleteAllAreNeverUndoneByARelaunch() async throws {
        try await importTwo()
        catalog.preferences.smartPreviewsBuildOnImport = true
        let photos = try await db.allPhotos()
        let first = try XCTUnwrap(photos.first)
        // Wanted but not built yet, then discarded.
        catalog.withWantedSet { $0.add(photos.compactMap(\.id)) }
        await catalog.discardSmartPreviews(for: [first])
        XCTAssertEqual(catalog.smartPreviewWantedSet.wanted, photos.compactMap(\.id).filter { $0 != first.id })
        var next = relaunch()
        let afterDiscard = await next.runSmartPreviewCatchUp()
        XCTAssertEqual(afterDiscard, 1, "only the photo that was not discarded")
        try await waitUntilIdle(next)
        // Delete All, then relaunch: nothing comes back.
        catalog.withWantedSet { $0.add(photos.compactMap(\.id)) }
        _ = await catalog.deleteAllSmartPreviews()
        XCTAssertTrue(catalog.smartPreviewWantedSet.wanted.isEmpty)
        next = relaunch()
        let afterDeleteAll = await next.runSmartPreviewCatchUp()
        XCTAssertEqual(afterDeleteAll, 0)
        let rows = await previews()
        XCTAssertTrue(rows.isEmpty)
    }

    func testRemovingAPhotoFromTheCatalogForgetsIt() async throws {
        try await importTwo()
        let photos = try await db.allPhotos()
        let doomed = try XCTUnwrap(photos.first)
        catalog.withWantedSet { $0.add(photos.compactMap(\.id)) }
        catalog.removePhoto(doomed)
        XCTAssertFalse(catalog.smartPreviewWantedSet.wanted.contains(try XCTUnwrap(doomed.id)))
        // A row that vanished some other way is dropped by the launch pass.
        catalog.preferences.smartPreviewsBuildOnImport = true
        catalog.withWantedSet { $0.add([9_999_999]) }
        let next = relaunch()
        _ = await next.runSmartPreviewCatchUp()
        XCTAssertFalse(next.smartPreviewWantedSet.wanted.contains(9_999_999))
        try await waitUntilIdle(next)
    }

    func testCatchUpDoesNothingWithThePreferenceOff() async throws {
        try await importTwo()
        let photos = try await db.allPhotos()
        catalog.withWantedSet { $0.add(photos.compactMap(\.id)) }
        let next = relaunch()
        let count = await next.runSmartPreviewCatchUp()
        XCTAssertEqual(count, 0)
        XCTAssertFalse(next.smartPreviews.queue?.isBusy ?? true)
        XCTAssertFalse(next.smartPreviews.catchUpDone, "the preference gate comes before the once-flag")
        XCTAssertEqual(next.smartPreviewWantedSet.wanted.count, 2, "still wanted for when the switch is on")
    }

    func testAnOfflineDriveStaysWantedAndIsNotEnqueued() async throws {
        let ghost = "/Volumes/PA_NoSuchVolume_\(UUID().uuidString.prefix(8))/x.jpg"
        let row = Photo(id: nil, path: ghost, filename: "x.jpg", fileSize: nil, importedAt: Date())
        try await db.dbQueue.write { database in var copy = row; try copy.insert(database) }
        catalog.preferences.smartPreviewsBuildOnImport = true
        let all = try await db.allPhotos()
        let id = try XCTUnwrap(all.first?.id)
        catalog.withWantedSet { $0.add([id]) }
        let next = relaunch()
        let count = await next.runSmartPreviewCatchUp()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(next.smartPreviewWantedSet.wanted, [id])
    }

    func testAFileMissingOnAMountedDriveIsReportedQuietlyAndStaysWanted() async throws {
        try await importTwo()
        catalog.preferences.smartPreviewsBuildOnImport = true
        let photos = try await db.allPhotos()
        for photo in photos { try FileManager.default.removeItem(atPath: photo.path) }
        catalog.withWantedSet { $0.add(photos.compactMap(\.id)) }
        let next = relaunch()
        _ = await next.runSmartPreviewCatchUp()
        try await waitUntilIdle(next)
        XCTAssertTrue(next.postedFeedback.isEmpty, "no alert from a catch-up run for unreachable items: \(next.postedFeedback)")
        XCTAssertEqual(next.smartPreviewWantedSet.wanted.count, 2, "kept until reachable")
        let rows = await previews()
        XCTAssertTrue(rows.isEmpty)
    }

    func testAnUndecodableFileFailsOnceThenIsNeverQueuedAgainUntilItChanges() async throws {
        let bad = dir.appendingPathComponent("bad.jpg")
        try Data("not an image".utf8).write(to: bad)
        _ = try await db.importPhotos(at: [bad])
        catalog.preferences.smartPreviewsBuildOnImport = true
        let photos = try await db.allPhotos()
        let id = try XCTUnwrap(photos.first?.id)
        XCTAssertEqual(catalog.buildSmartPreviews(for: photos, automatic: true), 1)
        try await waitUntilIdle(catalog)
        XCTAssertFalse(catalog.postedFeedback.isEmpty, "the first, real failure may alert")
        XCTAssertTrue(catalog.smartPreviewWantedSet.wanted.isEmpty, "dropped from the wanted set")
        XCTAssertTrue(catalog.smartPreviewWantedSet.hasFailure(owner: id), "remembered")

        // Wanted again by some other path: the unchanged original is skipped without a build or an alert.
        catalog.withWantedSet { $0.add([id]) }
        let next = relaunch()
        let count = await next.runSmartPreviewCatchUp()
        XCTAssertEqual(count, 0)
        XCTAssertTrue(next.postedFeedback.isEmpty)
        XCTAssertTrue(next.smartPreviewWantedSet.wanted.isEmpty)

        // The file changes (size/mtime): it may be tried again.
        try Data("still not an image, but different".utf8).write(to: bad)
        next.withWantedSet { $0.add([id]) }
        let changed = relaunch()
        let retried = await changed.runSmartPreviewCatchUp()
        XCTAssertEqual(retried, 1)
        try await waitUntilIdle(changed)
    }

    // MARK: Source pins

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testSourcePins() throws {
        let model = try source("Sources/UI/CatalogModel+SmartPreviews.swift")
        XCTAssertTrue(model.contains("return buildSmartPreviews(for: plan.build, automatic: true)"), "automatic, or the policy hold is bypassed")
        XCTAssertTrue(model.contains("guard !center.catchUpDone, preferences.smartPreviewsBuildOnImport"))
        XCTAssertTrue(model.contains("if automatic { withWantedSet { $0.add(targets.map(\\.ownerID)) } }"))
        XCTAssertTrue(model.contains("withWantedSet { $0.removeAll() }"), "Delete All clears the set")
        XCTAssertTrue(model.contains("quietUnavailable: quiet"))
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
        XCTAssertTrue(prefs.contains("are built after the next launch"))
        XCTAssertTrue(prefs.contains("does not build previews for photos already in the library"))
        XCTAssertTrue(prefs.contains("a small limit can mean it builds nothing"))
        XCTAssertFalse(prefs.contains("are not built automatically"))
    }
}

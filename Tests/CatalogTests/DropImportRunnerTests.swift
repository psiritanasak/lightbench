import XCTest
@testable import PhotoApp

/// Importing several photos dropped from Finder: one folder prompt per folder (skipped when covered), a decline adds nothing and falls
/// back to opening the first photo, one result is posted, the imported photos are shown selected. The folder panel is injected.
@MainActor
final class DropImportRunnerTests: XCTestCase {
    private var root: URL!
    private var suiteName = ""

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("DropImportRunnerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    private func photo(_ relative: String) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        return url
    }

    private func folder(_ relative: String) -> URL { root.appendingPathComponent(relative, isDirectory: true) }

    private func makeModel() async throws -> CatalogModel {
        let db = try CatalogDatabase(inMemory: true)
        suiteName = "DropImportRunnerTests-\(UUID().uuidString)"
        let model = CatalogModel(database: db, defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        await model.refresh()
        return model
    }

    /// A runner whose panel grants exactly the folder it is asked about (what the user does when they press Grant Access).
    private func runner(_ model: CatalogModel, prompts: UnsafeBox<[String]>? = nil, refusal: @escaping () -> String? = { nil },
                        choose: ((URL, Int) -> URL?)? = nil) -> DropImportRunner {
        let runner = DropImportRunner(catalog: model, refusal: refusal)
        runner.chooseFolder = { folder, count in
            prompts?.value.append("\(folder.lastPathComponent):\(count)")
            if let choose { return choose(folder, count) }   // a closure's nil is a DECLINE, not "grant the folder"
            return folder
        }
        return runner
    }

    final class UnsafeBox<T> { var value: T; init(_ value: T) { self.value = value } }

    func testGrantedFolderImportsAllPhotosShowsTheFolderAndSelectsThem() async throws {
        let model = try await makeModel()
        let urls = [try photo("trip/a.jpg"), try photo("trip/b.jpg"), try photo("trip/c.jpg")]
        let prompts = UnsafeBox<[String]>([])
        let outcome = await runner(model, prompts: prompts).run(photos: urls)

        XCTAssertEqual(outcome, DropImportRunner.Outcome(added: 3, alreadyIn: 0, notAdded: 0, fellBack: false))
        XCTAssertEqual(prompts.value, ["trip:3"], "one prompt for the one folder, with its photo count")
        XCTAssertEqual(model.photos.count, 3)
        XCTAssertEqual(model.selectedPhotoIDs.count, 3, "the imported photos are selected")
        let collection = try XCTUnwrap(model.collections.first { $0.isFolder && $0.folderPath == folder("trip").path })
        XCTAssertEqual(model.selectedFilter, .collection(try XCTUnwrap(collection.id)), "their folder is shown")
        let feedback = try XCTUnwrap(model.postedFeedback.last)
        XCTAssertEqual(feedback.kind, .done)
        XCTAssertEqual(feedback.message, "Added 3 photos to the Library from \u{201C}trip\u{201D}.")
        XCTAssertFalse(model.dropImportBusy)
    }

    func testTwoFoldersArePromptedSeparatelyAndShowAllPhotos() async throws {
        let model = try await makeModel()
        let urls = [try photo("b/2.jpg"), try photo("a/1.jpg"), try photo("a/3.jpg")]
        let prompts = UnsafeBox<[String]>([])
        let outcome = await runner(model, prompts: prompts).run(photos: urls)
        XCTAssertEqual(prompts.value, ["a:2", "b:1"], "folders in path order, once each")
        XCTAssertEqual(outcome.added, 3)
        XCTAssertEqual(model.selectedFilter, .allPhotos, "photos from several folders: All Photos")
        XCTAssertEqual(model.selectedPhotoIDs.count, 3)
        XCTAssertEqual(model.postedFeedback.last?.message, "Added 3 photos to the Library from 2 folders.")
    }

    func testACoveredFolderIsNotPromptedFor() async throws {
        let model = try await makeModel()
        let urls = [try photo("known/a.jpg"), try photo("known/b.jpg")]
        model.activeFolders.insert(root.path)   // an ancestor the catalog already has access to
        let prompts = UnsafeBox<[String]>([])
        let outcome = await runner(model, prompts: prompts).run(photos: urls)
        XCTAssertTrue(prompts.value.isEmpty, "no prompt when the catalog already covers the folder")
        XCTAssertEqual(outcome.added, 2)
    }

    func testDecliningEveryPromptAddsNothingAndFallsBackToOpeningThePhoto() async throws {
        let model = try await makeModel()
        let urls = [try photo("no/a.jpg"), try photo("no/b.jpg"), try photo("no/c.jpg")]
        let outcome = await runner(model, choose: { _, _ in nil }).run(photos: urls)
        XCTAssertTrue(outcome.fellBack)
        XCTAssertEqual(outcome.added, 0)
        XCTAssertTrue(model.photos.isEmpty, "nothing half-imported")
        let feedback = try XCTUnwrap(model.postedFeedback.last)
        XCTAssertEqual(feedback.kind, .incomplete)
        XCTAssertTrue(feedback.message.contains("Opened one photo. 2 photos were not added"))
    }

    func testAGrantThatDoesNotCoverTheFolderCountsAsDeclined() async throws {
        let model = try await makeModel()
        let urls = [try photo("x/a.jpg"), try photo("x/b.jpg")]
        let elsewhere = folder("unrelated")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let outcome = await runner(model, choose: { _, _ in elsewhere }).run(photos: urls)
        XCTAssertTrue(outcome.fellBack)
        XCTAssertTrue(model.photos.isEmpty)
    }

    func testOneFolderGrantedAndOneDeclinedImportsTheFirstAndAlertsAboutTheSecond() async throws {
        let model = try await makeModel()
        let urls = [try photo("a/1.jpg"), try photo("a/2.jpg"), try photo("b/3.jpg")]
        let outcome = await runner(model, choose: { folder, _ in folder.lastPathComponent == "a" ? folder : nil }).run(photos: urls)
        XCTAssertFalse(outcome.fellBack, "something WAS added, so no fallback")
        XCTAssertEqual(outcome.added, 2)
        XCTAssertEqual(outcome.notAdded, 1)
        let feedback = try XCTUnwrap(model.postedFeedback.last)
        XCTAssertEqual(feedback.kind, .incomplete, "anything not added is an alert")
        XCTAssertTrue(feedback.message.contains("1 photo was not added"))
        XCTAssertTrue(feedback.message.contains("\u{201C}b\u{201D}"), "names the folder that was not granted")
        XCTAssertTrue(feedback.message.contains("2 photos were added"))
        XCTAssertEqual(model.photos.count, 2)
    }

    func testPhotosAlreadyInTheLibraryAreCountedNotAnError() async throws {
        let model = try await makeModel()
        let urls = [try photo("again/a.jpg"), try photo("again/b.jpg")]
        _ = await runner(model).run(photos: urls)
        let second = await runner(model).run(photos: urls)
        XCTAssertEqual(second, DropImportRunner.Outcome(added: 0, alreadyIn: 2, notAdded: 0, fellBack: false))
        let feedback = try XCTUnwrap(model.postedFeedback.last)
        XCTAssertEqual(feedback.kind, .nothingToDo)
        XCTAssertEqual(model.photos.count, 2, "no duplicate rows")
    }

    func testARefusalAfterThePanelStopsTheRestAndReportsIt() async throws {
        let model = try await makeModel()
        let urls = [try photo("a/1.jpg"), try photo("b/2.jpg")]
        var calls = 0
        let prompts = UnsafeBox<[String]>([])
        // Refusal is checked before each folder and again after each panel: call 1 = before folder a, call 2 = right after its panel (trips).
        let outcome = await runner(model, prompts: prompts, refusal: { calls += 1; return calls >= 2 ? "A rename is in progress." : nil }).run(photos: urls)
        XCTAssertEqual(prompts.value, ["a:1"], "the second folder is never prompted")
        XCTAssertEqual(outcome.added, 0)
        XCTAssertEqual(outcome.notAdded, 2)
        XCTAssertFalse(outcome.fellBack, "a refusal is not a decline")
        XCTAssertTrue(try XCTUnwrap(model.postedFeedback.last).message.contains("A rename is in progress."))
        XCTAssertTrue(model.photos.isEmpty)
    }

    func testTheBusyFlagIsSetDuringTheRunAndGatesTheMenus() async throws {
        let model = try await makeModel()
        let urls = [try photo("busy/a.jpg"), try photo("busy/b.jpg")]
        var busyDuringPrompt = false
        var toolBusyDuringPrompt = false
        _ = await runner(model, choose: { folder, _ in
            busyDuringPrompt = model.dropImportBusy
            toolBusyDuringPrompt = model.toolSheetIsBusy
            return folder
        }).run(photos: urls)
        XCTAssertTrue(busyDuringPrompt)
        XCTAssertTrue(toolBusyDuringPrompt, "menus, a second drop and rename wait while the prompt is up")
        XCTAssertFalse(model.dropImportBusy)
        XCTAssertFalse(model.toolSheetIsBusy)
    }

    /// The reviewer-caught bug: the modifier's refusal included the runner's own busy flag, so every multi-photo drop refused itself.
    /// This builds the refusal exactly as the modifier does, against a real catalog.
    func testARunningImportDoesNotRefuseItselfThroughTheModifiersRefusal() async throws {
        let model = try await makeModel()
        let urls = [try photo("self/a.jpg"), try photo("self/b.jpg")]
        model.activeFolders.insert(root.path)
        let refusal: () -> String? = {
            DropImportRunner.refusal(catalog: model, renameWorking: false, culling: false, loadInFlight: false)
        }
        let outcome = await DropImportRunner(catalog: model, refusal: refusal).run(photos: urls)
        XCTAssertEqual(outcome.added, 2, "the import must go ahead under its own busy flag")
        XCTAssertEqual(outcome.notAdded, 0)
        XCTAssertEqual(model.postedFeedback.last?.kind, .done)
        // While the import runs, a NEW drop is still refused (the modifier uses toolSheetIsBusy, which includes the flag).
        model.dropImportBusy = true
        XCTAssertNotNil(DroppedItems.refusal(renameWorking: false, renameInProgress: false, culling: false, loadInFlight: false,
                                             toolSheetBusy: model.toolSheetIsBusy))
        XCTAssertNil(refusal(), "...but the running import itself is not")
        model.dropImportBusy = false
    }

    func testTheDropImportBusyFlagGatesTheFileToolMenus() async throws {
        let model = try await makeModel()
        model.dropImportBusy = true
        XCTAssertTrue(model.fileToolBusy, "Move to Trash, Undo Rename and XMP wait while photos are being registered")
        model.dropImportBusy = false
        XCTAssertFalse(model.fileToolBusy)
    }

    func testAFailingWriteIsReportedWithTheFolderNameAndTheOtherFolderStillImports() async throws {
        struct WriteFailure: LocalizedError { var errorDescription: String? { "disk full" } }
        let model = try await makeModel()
        let urls = [try photo("good/1.jpg"), try photo("bad/2.jpg")]
        let runner = self.runner(model)
        let real = runner.register
        runner.register = { photos, parent, granted in
            if parent.lastPathComponent == "bad" { throw WriteFailure() }
            return try await real(photos, parent, granted)
        }
        let outcome = await runner.run(photos: urls)
        XCTAssertEqual(outcome.added, 1, "the folder that worked is still imported")
        XCTAssertEqual(outcome.notAdded, 1)
        XCTAssertFalse(outcome.fellBack, "the user granted the folders: opening a photo instead would hide a real error")
        let feedback = try XCTUnwrap(model.postedFeedback.last)
        XCTAssertEqual(feedback.kind, .incomplete)
        XCTAssertTrue(feedback.message.contains("\"bad\": disk full"))
        XCTAssertFalse(model.dropImportBusy)
    }

    func testAMixedDropShowsTheImportedPhotosSelected() async throws {
        let model = try await makeModel()
        let urls = [try photo("mix/a.jpg"), try photo("mix/b.jpg")]
        // A rating filter hides nothing here, but the selection must come from what the grid displays.
        _ = await runner(model).run(photos: urls)
        XCTAssertEqual(Set(model.displayedPhotos.compactMap(\.id)), model.selectedPhotoIDs)
    }

    func testNoPhotosMeansNothingToDo() async throws {
        let model = try await makeModel()
        let outcome = await runner(model).run(photos: [])
        XCTAssertEqual(outcome, DropImportRunner.Outcome())
        XCTAssertTrue(model.postedFeedback.isEmpty)
    }
}

final class DropImportSummaryTests: XCTestCase {
    func testAnAccessWarningWithEverythingAddedIsAWarningToastNotSilence() {
        let f = DropImportSummary.feedback(added: 2, alreadyIn: 0, notAdded: 0, folderNames: ["A"], problems: [],
                                           warnings: ["Couldn't save access to \"A\"."])
        XCTAssertEqual(f.kind, .warning)
        XCTAssertEqual(f.presentation, .toast)
        XCTAssertTrue(f.message.contains("Added 2 photos"))
        XCTAssertTrue(f.message.contains("Couldn't save access to"))
    }

    func testAnAccessWarningWithSomethingLeftOutIsAppendedToTheAlert() {
        let f = DropImportSummary.feedback(added: 1, alreadyIn: 0, notAdded: 1, folderNames: ["A"], problems: ["no access to B"],
                                           warnings: ["Couldn't save access to \"A\"."])
        XCTAssertEqual(f.kind, .incomplete)
        XCTAssertTrue(f.message.contains("no access to B"))
        XCTAssertTrue(f.message.hasSuffix("Couldn't save access to \"A\"."))
    }

    func testAllAddedIsADoneToastNamingTheFolder() {
        let f = DropImportSummary.feedback(added: 1, alreadyIn: 0, notAdded: 0, folderNames: ["Trip"], problems: [])
        XCTAssertEqual(f.kind, .done)
        XCTAssertEqual(f.message, "Added 1 photo to the Library from \u{201C}Trip\u{201D}.")
    }

    func testAlreadyPresentPhotosAreMentionedInTheDoneMessage() {
        let f = DropImportSummary.feedback(added: 2, alreadyIn: 1, notAdded: 0, folderNames: ["A", "B"], problems: [])
        XCTAssertEqual(f.message, "Added 2 photos to the Library from 2 folders. (1 was already in it)")
    }

    func testNothingNewIsANothingToDoToast() {
        XCTAssertEqual(DropImportSummary.feedback(added: 0, alreadyIn: 3, notAdded: 0, folderNames: ["A"], problems: []).kind, .nothingToDo)
        XCTAssertEqual(DropImportSummary.feedback(added: 0, alreadyIn: 1, notAdded: 0, folderNames: ["A"], problems: []).message,
                       "This photo is already in the Library.")
    }

    func testAnythingNotAddedIsAnAlertNeverAToast() {
        let f = DropImportSummary.feedback(added: 4, alreadyIn: 0, notAdded: 2, folderNames: ["A"], problems: ["no access to \u{201C}B\u{201D}"])
        XCTAssertEqual(f.kind, .incomplete)
        XCTAssertEqual(f.presentation, .alert)
        XCTAssertEqual(f.message, "2 photos were not added to the Library: no access to \u{201C}B\u{201D}. 4 photos were added.")
    }

    func testTheFallbackMessageNamesTheOtherPhotos() {
        let f = DropImportSummary.fallbackFeedback(otherPhotos: 1)
        XCTAssertEqual(f.kind, .incomplete)
        XCTAssertTrue(f.message.hasPrefix("Opened one photo. 1 photo was not added"))
    }
}

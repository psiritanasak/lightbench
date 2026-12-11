import XCTest
@testable import PhotoApp

// MARK: - Fakes

/// A tether source driven by the test: no camera, no folder. Records what the model tells it.
final class FakeTetherSource: TetherSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (TetherEvent) -> Void)?
    private var finishedLog: [(id: String, success: Bool)] = []
    private var stops = 0
    private var buffered: [TetherEvent] = []
    /// When set, `start` waits for this gate (a start that has not finished yet).
    var startGate: DownloadGate?
    var startResult: TetherStartResult = .started

    private var starts = 0
    private func noteStart() { lock.lock(); starts += 1; lock.unlock() }
    var startCount: Int { lock.lock(); defer { lock.unlock() }; return starts }

    func start(onEvent: @escaping @Sendable (TetherEvent) -> Void) async -> TetherStartResult {
        noteStart()
        if let startGate { await startGate.wait() }
        return begin(onEvent)
    }
    private func begin(_ onEvent: @escaping @Sendable (TetherEvent) -> Void) -> TetherStartResult {
        lock.lock(); handler = onEvent; let early = buffered; buffered = []; lock.unlock()
        for event in early { onEvent(event) }   // events the test emitted right after pressing Start, before the async start ran
        return startResult
    }
    func stop() { lock.lock(); stops += 1; lock.unlock() }
    func finished(_ file: TetherRemoteFile, success: Bool) { lock.lock(); finishedLog.append((file.id, success)); lock.unlock() }

    func emit(_ event: TetherEvent) {
        lock.lock(); let h = handler
        if h == nil { buffered.append(event) }
        lock.unlock()
        h?(event)
    }
    var finishedFiles: [(id: String, success: Bool)] { lock.lock(); defer { lock.unlock() }; return finishedLog }
    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return stops }

    /// A file whose download writes `bytes` (and reports `size`).
    static func file(_ name: String, bytes: String = "photo-bytes", size: Int64? = nil, id: String? = nil, date: Date? = nil) -> TetherRemoteFile {
        TetherRemoteFile(
            id: id ?? name, name: name, size: size ?? Int64(bytes.utf8.count), captureDate: date,
            download: { try Data(bytes.utf8).write(to: $0) }
        )
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    @discardableResult func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
}

private final class StringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

// MARK: - Pure rules and the ingest

final class TetherIngestTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("TetherIngestTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private func ingest(_ file: TetherRemoteFile, options: TetherOptions = TetherOptions(), namer: inout TetherNamer) async -> TetherIngest.Outcome {
        switch await TetherIngest.stage(file, in: root) {
        case .failure(let reason): return .failed(reason.text)
        case .success(let temp):
            return TetherIngest.commit(staged: temp, file: file, destination: root, options: options, namer: &namer)
        }
    }

    private func visibleFiles() -> [String] {
        ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }
    private func hiddenFiles() -> [String] {
        ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasPrefix(".") && $0 != ".DS_Store" }
    }

    func testANewPhotoIsSavedUnderItsOwnNameAndNoTempFileIsLeftBehind() async throws {
        var namer = TetherNamer()
        let outcome = await ingest(FakeTetherSource.file("DSC_0001.NEF"), namer: &namer)
        XCTAssertEqual(outcome, .saved(root.appendingPathComponent("DSC_0001.NEF")))
        XCTAssertEqual(visibleFiles(), ["DSC_0001.NEF"])
        XCTAssertEqual(hiddenFiles(), [])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("DSC_0001.NEF"), encoding: .utf8), "photo-bytes")
    }

    func testAShortDownloadIsDiscardedAndNothingIsPublished() async throws {
        var namer = TetherNamer()
        let outcome = await ingest(FakeTetherSource.file("a.jpg", bytes: "123", size: 10), namer: &namer)
        guard case .failed(let reason) = outcome else { return XCTFail("expected a failure, got \(outcome)") }
        XCTAssertTrue(reason.contains("incomplete"), reason)
        XCTAssertEqual(visibleFiles(), [])
        XCTAssertEqual(hiddenFiles(), [], "the staged temp file is removed")
    }

    func testAnEmptyDownloadAndAThrowingDownloadFail() async throws {
        var namer = TetherNamer()
        let empty = await ingest(FakeTetherSource.file("a.jpg", bytes: "", size: 0), namer: &namer)
        guard case .failed = empty else { return XCTFail("an empty file is never saved") }
        struct Boom: Error {}
        let throwing = TetherRemoteFile(id: "b", name: "b.jpg", size: 3, captureDate: nil, download: { _ in throw Boom() })
        let outcome = await ingest(throwing, namer: &namer)
        guard case .failed(let reason) = outcome else { return XCTFail("expected a failure") }
        XCTAssertTrue(reason.hasPrefix("Download failed"), reason)
        XCTAssertEqual(visibleFiles(), [])
        XCTAssertEqual(hiddenFiles(), [])
    }

    func testAnExistingFileIsNeverOverwrittenTheNewOneGetsANumber() async throws {
        try Data("old".utf8).write(to: root.appendingPathComponent("DSC_0001.NEF"))
        var namer = TetherNamer()
        let outcome = await ingest(FakeTetherSource.file("DSC_0001.NEF", bytes: "new"), namer: &namer)
        XCTAssertEqual(outcome, .saved(root.appendingPathComponent("DSC_0001 (2).NEF")))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("DSC_0001.NEF"), encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("DSC_0001 (2).NEF"), encoding: .utf8), "new")
    }

    func testANewPhotoNeverAdoptsAnExistingEditFileOrXMP() async throws {
        for sidecar in ["DSC_0002.NEF.photoapp.json", "DSC_0002.xmp"] {
            try Data("{}".utf8).write(to: root.appendingPathComponent(sidecar))
        }
        var namer = TetherNamer()
        let outcome = await ingest(FakeTetherSource.file("DSC_0002.NEF"), namer: &namer)
        XCTAssertEqual(outcome, .saved(root.appendingPathComponent("DSC_0002 (2).NEF")))
    }

    func testTheTemplateNamesPhotosAndARawAndItsJpegShareOneSequenceNumber() async throws {
        var options = TetherOptions()
        options.renameTemplate = "Shoot-{seq:3}"
        var namer = TetherNamer()
        let raw = await ingest(FakeTetherSource.file("DSC_0007.NEF"), options: options, namer: &namer)
        let jpg = await ingest(FakeTetherSource.file("DSC_0007.JPG"), options: options, namer: &namer)
        let next = await ingest(FakeTetherSource.file("DSC_0008.NEF"), options: options, namer: &namer)
        XCTAssertEqual(raw, .saved(root.appendingPathComponent("Shoot-001.NEF")))
        XCTAssertEqual(jpg, .saved(root.appendingPathComponent("Shoot-001.JPG")))
        XCTAssertEqual(next, .saved(root.appendingPathComponent("Shoot-002.NEF")))
    }

    // MARK: Numbering across sessions

    private func compiled(_ template: String) throws -> CompiledNamingTemplate {
        guard case .success(let value) = NamingTemplate.compile(template) else { throw XCTSkip("template did not compile") }
        return value
    }

    func testTheNextSequenceStartIsOnePastTheHighestNumberInTheNames() throws {
        let template = try compiled("Shoot-{seq:3}")
        XCTAssertEqual(TetherSequenceScan.nextStart(template: template, baseNames: []), 1)
        XCTAssertEqual(TetherSequenceScan.nextStart(template: template, baseNames: ["Shoot-001", "Shoot-007 (2)", "Shoot-004", "other", "Shoot-x"]), 8)
        XCTAssertEqual(TetherSequenceScan.nextStart(template: template, baseNames: ["Shoot-1234"]), 1235, "wider than the pad still counts")
        XCTAssertEqual(TetherSequenceScan.nextStart(template: try compiled("{name}_{seq:2}"), baseNames: ["DSC_0001_05", "DSC_0002_11"]), 12)
        // Several {seq} or none: the shape cannot be continued.
        XCTAssertNil(TetherSequenceScan.nextStart(template: try compiled("{seq}-{seq}"), baseNames: ["001-002"]))
        XCTAssertNil(TetherSequenceScan.nextStart(template: try compiled("{name}"), baseNames: ["DSC_0001"]))
        // Literal characters of the template are not regular-expression syntax.
        XCTAssertEqual(TetherSequenceScan.nextStart(template: try compiled("a.b+{seq}"), baseNames: ["a.b+005", "aXb+009"]), 6)
    }

    func testTheScanReadsTheDateFoldersTheCommitStepWrites() throws {
        func touch(_ path: String) throws {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        try touch("Shoot-003.JPG")
        try touch("2026/12-05/Shoot-009.NEF")
        try touch("2026-12-06/Shoot-012.NEF")
        try touch(".hidden/Shoot-500.NEF")
        var options = TetherOptions()
        options.renameTemplate = "Shoot-{seq:3}"
        options.subfolders = .none
        XCTAssertEqual(TetherSequenceScan.sequenceStart(options: options, destination: root), 4)
        options.subfolders = .yearMonthDay
        XCTAssertEqual(TetherSequenceScan.sequenceStart(options: options, destination: root), 10)
        options.subfolders = .isoDate
        XCTAssertEqual(TetherSequenceScan.sequenceStart(options: options, destination: root), 13)
        options.renameTemplate = "{name}"
        XCTAssertEqual(TetherSequenceScan.sequenceStart(options: options, destination: root), 1, "no {seq}: the old behaviour")
    }

    func testAVariableWidthTokenTouchingSeqCannotBeContinued() throws {
        // `DSC_1234` + 1 is `DSC_12341`: the split is ambiguous, so the numbering keeps its old behaviour instead of counting the name's digits.
        XCTAssertNil(try compiled("{name}{seq}").sequenceMatchPattern)
        XCTAssertNil(try compiled("{seq}{name}").sequenceMatchPattern)
        XCTAssertNil(try compiled("{name}12{seq}").sequenceMatchPattern, "a literal of digits is no boundary")
        XCTAssertNil(try compiled("{name}{label}{flag}{seq}").sequenceMatchPattern)
        XCTAssertNotNil(try compiled("{name}-{seq}").sequenceMatchPattern)
        XCTAssertNotNil(try compiled("{name}_{seq}_{label}").sequenceMatchPattern)
        XCTAssertNotNil(try compiled("{date}{seq}").sequenceMatchPattern, "fixed-width tokens are matched exactly")
        XCTAssertNil(try compiled("{name}{flag}{seq}").sequenceMatchPattern, "an empty flag leaves the name touching the number")
        XCTAssertNil(TetherSequenceScan.nextStart(template: try compiled("{name}{seq}"), baseNames: ["DSC_12341"]))
    }

    func testLabelAndFlagAreEmptyForATetheredPhotoSoTheyDoNotHideTheNumber() throws {
        // A tethered photo has no label and no flag: both render as nothing, so these names are what the template really produces.
        XCTAssertEqual(TetherSequenceScan.nextStart(template: try compiled("shoot-{flag}-{seq}"), baseNames: ["shoot--005"]), 6)
        XCTAssertEqual(TetherSequenceScan.nextStart(template: try compiled("{date}_{label}{flag}_{seq}"), baseNames: ["2026-12-11__005"]), 6)
        XCTAssertEqual(TetherSequenceScan.nextStart(template: try compiled("{seq}_{label}"), baseNames: ["005_"]), 6)
        XCTAssertEqual(TetherSequenceScan.nextStart(template: try compiled("{label}{seq:2}"), baseNames: ["07"]), 8)
    }

    func testAnImplausiblyLargeForeignNumberDoesNotPoisonTheStart() throws {
        let template = try compiled("Shoot-{seq:3}")
        XCTAssertEqual(TetherSequenceScan.nextStart(template: template, baseNames: ["Shoot-007", "Shoot-123456789012345678"]), 8)
        XCTAssertEqual(TetherSequenceScan.nextStart(template: template, baseNames: ["Shoot-9223372036854775807"]), 1)
    }

    func testMatchingIsCaseAndNormalizationInsensitive() throws {
        // The template has a precomposed e-acute; the file name is decomposed and upper case.
        let template = try compiled("Caf\u{E9}-{seq:3}")
        XCTAssertEqual(TetherSequenceScan.nextStart(template: template, baseNames: ["CAFE\u{301}-004"]), 5)
        XCTAssertEqual(TetherSequenceScan.nextStart(template: try compiled("Shoot-{seq:3}"), baseNames: ["SHOOT-010"]), 11)
    }

    func testSeparatedWildcardsCannotStallTheScanOnALongName() throws {
        // Several wildcards with literal text between them can take exponential time in a regular expression: such a template is refused.
        let long = String(repeating: "a-", count: 127) + "x"
        let started = Date()
        for text in ["{name}-{label}-{flag}-{seq}-{name}-{label}", "{name}-{seq}-{name}", "{name}-{name}-{name}-{name}-{name}-{seq}"] {
            let template = try compiled(text)
            XCTAssertNil(template.sequenceMatchPattern, text)
            XCTAssertNil(TetherSequenceScan.nextStart(template: template, baseNames: [long]))
        }
        // The one-wildcard shape that is still allowed stays fast on the same name.
        XCTAssertEqual(TetherSequenceScan.nextStart(template: try compiled("{name}-{label}-{flag}-{seq}"), baseNames: [long + "---005"]), 6)   // empty label and flag leave "---"
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testANamerWithAStartOffsetNumbersFromThere() async throws {
        var options = TetherOptions()
        options.renameTemplate = "Shoot-{seq:3}"
        var namer = TetherNamer(sequenceStart: 8)
        let first = await ingest(FakeTetherSource.file("A.JPG"), options: options, namer: &namer)
        XCTAssertEqual(first, .saved(root.appendingPathComponent("Shoot-008.JPG")))
    }

    // MARK: A RAW+JPG pair keeps one name

    func testAPairWhoseFirstMemberCollidesShareTheSameNumberedName() async throws {
        try Data("old".utf8).write(to: root.appendingPathComponent("DSC_0001.NEF"))
        var namer = TetherNamer()
        let raw = await ingest(FakeTetherSource.file("DSC_0001.NEF"), namer: &namer)
        let jpg = await ingest(FakeTetherSource.file("DSC_0001.JPG"), namer: &namer)
        XCTAssertEqual(raw, .saved(root.appendingPathComponent("DSC_0001 (2).NEF")))
        XCTAssertEqual(jpg, .saved(root.appendingPathComponent("DSC_0001 (2).JPG")), "the partner follows its RAW, not the free plain name")
    }

    func testAFirstMemberAvoidsABaseAnotherExtensionAlreadyHasSoThePairStaysTogether() async throws {
        // Only the JPG name is taken: the RAW alone would have been free as DSC_0001.NEF, and the JPG would then have had to become (2).
        try Data("old".utf8).write(to: root.appendingPathComponent("DSC_0001.JPG"))
        var namer = TetherNamer()
        let raw = await ingest(FakeTetherSource.file("DSC_0001.NEF"), namer: &namer)
        let jpg = await ingest(FakeTetherSource.file("DSC_0001.JPG"), namer: &namer)
        XCTAssertEqual(raw, .saved(root.appendingPathComponent("DSC_0001 (2).NEF")))
        XCTAssertEqual(jpg, .saved(root.appendingPathComponent("DSC_0001 (2).JPG")))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("DSC_0001.JPG"), encoding: .utf8), "old")
    }

    func testTheSecondMemberMovesToTheNextSharedNumberWhenItsOwnNameIsTaken() async throws {
        var namer = TetherNamer()
        let raw = await ingest(FakeTetherSource.file("DSC_0005.NEF"), namer: &namer)
        // Something else takes the partner's name in the meantime.
        try Data("other".utf8).write(to: root.appendingPathComponent("DSC_0005.JPG"))
        let jpg = await ingest(FakeTetherSource.file("DSC_0005.JPG"), namer: &namer)
        XCTAssertEqual(raw, .saved(root.appendingPathComponent("DSC_0005.NEF")))
        XCTAssertEqual(jpg, .saved(root.appendingPathComponent("DSC_0005 (2).JPG")), "never overwritten; the closest free name")
    }

    func testDateSubfoldersFollowTheCaptureDate() async throws {
        var options = TetherOptions()
        options.subfolders = .isoDate
        var namer = TetherNamer()
        // The staged bytes are not an image, so the date falls back to the source's own date (a real instant -> wall clock digits).
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let outcome = await ingest(FakeTetherSource.file("a.jpg", date: date), options: options, namer: &namer)
        guard case .saved(let url) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(url.deletingLastPathComponent().deletingLastPathComponent().path, root.path)
        XCTAssertTrue(url.deletingLastPathComponent().lastPathComponent.hasPrefix("2023-11-1"), url.path)
    }

    func testAnInvalidTemplateFailsWithoutPublishingAnything() async throws {
        var options = TetherOptions()
        options.renameTemplate = "{nope}"
        var namer = TetherNamer()
        let outcome = await ingest(FakeTetherSource.file("a.jpg"), options: options, namer: &namer)
        guard case .failed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(visibleFiles(), [])
        XCTAssertEqual(hiddenFiles(), [])
        XCTAssertEqual(namer, TetherNamer(), "the counter does not advance on a failure")
    }

    func testOnlyPhotosAreIngestedNotMoviesOrSidecars() {
        XCTAssertTrue(TetherIngest.isPhotoName("DSC_0001.NEF"))
        XCTAssertTrue(TetherIngest.isPhotoName("IMG_1.JPG"))
        XCTAssertFalse(TetherIngest.isPhotoName("MOV_0001.MOV"))
        XCTAssertFalse(TetherIngest.isPhotoName("DSC_0001.xmp"))
        XCTAssertFalse(TetherIngest.isPhotoName(".hidden.jpg"))
    }

    func testTheDestinationMayNotBeTheWatchedFolderOrInsideIt() {
        let source = root.appendingPathComponent("camera")
        XCTAssertNotNil(TetherIngest.destinationProblem(source, source: source))
        XCTAssertNotNil(TetherIngest.destinationProblem(source.appendingPathComponent("library"), source: source))
        XCTAssertNil(TetherIngest.destinationProblem(root.appendingPathComponent("library"), source: source))
        XCTAssertNil(TetherIngest.destinationProblem(source, source: nil), "a camera has no folder")
    }

    func testStatusLinesAndOptionsPersistence() {
        XCTAssertEqual(TetherSummary.statusLine(running: false, device: nil, kind: .folder, received: 0, failed: 0, last: nil, waiting: 0), "Not running.")
        XCTAssertEqual(TetherSummary.statusLine(running: true, device: nil, kind: .camera, received: 0, failed: 0, last: nil, waiting: 0),
                       "Waiting for a camera… No photos yet.")
        XCTAssertEqual(TetherSummary.statusLine(running: true, device: "Nikon D610", kind: .camera, received: 2, failed: 1, last: "a.NEF", waiting: 3),
                       "Connected: Nikon D610. 2 photos added, latest \u{201C}a.NEF\u{201D}. 3 waiting for another task to finish. 1 failed.")
        let name = "TetherPrefs-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertEqual(prefs.tetherOptions, TetherOptions())
        var options = TetherOptions()
        options.source = .camera; options.subfolders = .isoDate; options.renameTemplate = "{date}-{seq}"; options.newest = .openInEditor
        prefs.tetherOptions = options
        XCTAssertEqual(prefs.tetherOptions, options)
        defaults.set("bogus", forKey: "prefs.v1.tetherSource")
        XCTAssertEqual(prefs.tetherOptions.source, .folder, "an invalid stored value reads back as the default")
    }

    func testTheActivityRowOffersStop() {
        let item = ActivityItem.tethering(received: 2, waiting: 1)
        XCTAssertEqual(item.kind, .tether)
        XCTAssertTrue(item.canCancel)
        XCTAssertEqual(item.text, "Tethered \u{2014} 2 photos added, 1 waiting")
        XCTAssertEqual(ActivityItem.tethering(received: 0, waiting: 0).text, "Tethered \u{2014} waiting for photos")
    }

    // MARK: Source pins

    private func source(_ path: String) throws -> String {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
        // Code only: comments may name what is NOT used. A `//` inside a string literal (a URL) does not start a comment.
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { Self.stripComment(String($0)) }.joined(separator: "\n")
    }

    static func stripComment(_ line: String) -> String {
        var inString = false
        var escaped = false
        var previous: Character?
        var result = ""
        for ch in line {
            if inString {
                result.append(ch)
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
            } else if ch == "/" && previous == "/" {
                result.removeLast()
                return result
            } else {
                result.append(ch)
                if ch == "\"" { inString = true }
            }
            previous = ch
        }
        return result
    }

    func testCommentStrippingKeepsStringsThatContainSlashes() {
        XCTAssertEqual(Self.stripComment("let u = \"http://x\" // note"), "let u = \"http://x\" ")
        XCTAssertEqual(Self.stripComment("a // b // c"), "a ")
        XCTAssertEqual(Self.stripComment("let s = \"say \\\"//\\\"\" + x"), "let s = \"say \\\"//\\\"\" + x")
    }

    func testNoTetherCodeCanDeleteFromACameraOrTheWatchedFolder() throws {
        // Names are assembled so this test file does not itself contain the strings it forbids.
        let forbiddenEverywhere = ["request" + "Delete", "Delete" + "AfterSuccessful", "delete" + "AfterSuccessful", "trash" + "Item", "format" + "Storage",
                                   "ICOverwrite", ".overwrite: " + "true", "replace" + "Item"]
        // POSIX calls, matched as calls (not as part of a longer name such as `removeFirst(` or `commitExclusively`).
        // (also catches `Darwin.unlink(` and `fm.remove(`: only a letter or underscore in front makes it a longer name)
        let posix = ["(?<![A-Za-z_])unl" + "ink\\(", "(?<![A-Za-z_])ren" + "ame\\(", "(?<![A-Za-z_])rem" + "ove\\("]
        func callsMoveItem(_ text: String) -> Bool { text.range(of: "(?<![A-Za-z])move" + "Item", options: .regularExpression) != nil }
        let files = ["Sources/Rendering/CameraTetherSource.swift", "Sources/Rendering/FolderTetherSource.swift", "Sources/UI/TetherModel.swift",
                     "Sources/Catalog/Tether.swift", "Sources/Rendering/TetherIngest.swift"]
        for file in files {
            let text = try source(file)
            for needle in forbiddenEverywhere { XCTAssertFalse(text.contains(needle), "\(file) must not contain \(needle)") }
            for pattern in posix { XCTAssertNil(text.range(of: pattern, options: .regularExpression), "\(file) must not call \(pattern)") }
            XCTAssertFalse(callsMoveItem(text), "\(file) must not move files")
            // The only removal anywhere is of this tool's own hidden temp files (staged / stale / the camera's abandoned staging file).
            for line in text.split(separator: "\n") where line.contains("remove" + "Item") {
                XCTAssertNotNil(String(line).range(of: "remove" + "Item\\(at: (temp|staged|stale)\\)", options: .regularExpression),
                                "\(file): only the exact own temp variables are removed: \(line)")
            }
        }
        let ingest = try source("Sources/Rendering/TetherIngest.swift")
        // The camera download never overwrites.
        XCTAssertTrue(try source("Sources/Rendering/CameraTetherSource.swift").contains(".overwrite: false"))
        // Publishing goes through the shared never-overwrite commit.
        XCTAssertTrue(ingest.contains("PhotoEnhancer.commitExclusively"))
        // Stopping asks the camera to abandon a download in flight (unverified on hardware).
        XCTAssertTrue(try source("Sources/Rendering/CameraTetherSource.swift").contains("cancelDownload()"))
    }

    func testALateDownloadAfterStopLeavesNoOrphanTempFile() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("TetherLate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let staging = root.appendingPathComponent(".\(UUID().uuidString).tether.tmp")
        let key = ObjectIdentifier(root as NSURL)
        let downloads = PendingDownloads()
        let outcome = ErrorBox()
        let waiter = Task {
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    XCTAssertTrue(downloads.begin(key, staging: staging, continuation: continuation))
                }
            } catch { outcome.value = error }
        }
        for _ in 0..<400 where outcome.value == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
            if !(downloads.hasEntry(key)) { continue }
            break
        }
        // Stop: the continuation is resumed with the stop error, the staging entry stays.
        for continuation in downloads.stopAll() { continuation.resume(throwing: CameraTetherError.stopped) }
        await waiter.value
        XCTAssertEqual(outcome.value as? CameraTetherError, .stopped)
        // The camera ignores the cancel and finishes writing the file afterwards.
        try Data("late".utf8).write(to: staging)
        XCTAssertTrue(fm.fileExists(atPath: staging.path))
        XCTAssertNil(downloads.complete(key), "nobody is waiting any more")
        XCTAssertFalse(fm.fileExists(atPath: staging.path), "the orphan temp file is removed")
    }

    func testADownloadRegisteredAfterStopIsRefusedAndARestartAllowsIt() async throws {
        let downloads = PendingDownloads()
        let key = ObjectIdentifier(self)
        let url = URL(fileURLWithPath: "/tmp/never-written")
        XCTAssertTrue(downloads.stopAll().isEmpty)
        let refused: Bool = await withCheckedContinuation { outer in
            Task {
                do {
                    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                        if !downloads.begin(key, staging: url, continuation: c) { c.resume(throwing: CameraTetherError.stopped) }
                    }
                    outer.resume(returning: false)
                } catch { outer.resume(returning: (error as? CameraTetherError) == .stopped) }
            }
        }
        XCTAssertTrue(refused, "begin after stop reports refused and nothing is left registered")
        XCTAssertFalse(downloads.hasEntry(key))
        downloads.reset()
        let accepted: Bool = await withCheckedContinuation { outer in
            Task {
                try? await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    let ok = downloads.begin(key, staging: url, continuation: c)
                    outer.resume(returning: ok)
                    c.resume()
                }
            }
        }
        XCTAssertTrue(accepted, "a new session may register downloads again")
    }

    func testOnlyOurOwnTempNamesAreSweptAndOnlyWhenOldEnough() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("TetherSweep-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let ours = ".\(UUID().uuidString).tether.tmp"
        let fresh = ".\(UUID().uuidString).tether.tmp"
        let lookalikes = [".notauuid.tether.tmp", "\(UUID().uuidString).tether.tmp", ".\(UUID().uuidString).importcopy.tmp", "photo.jpg", ".tether.tmp"]
        for name in [ours, fresh] + lookalikes { try Data("x".utf8).write(to: root.appendingPathComponent(name)) }
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let inSub = root.appendingPathComponent("sub/.\(UUID().uuidString).tether.tmp")
        try Data("x".utf8).write(to: inSub)
        let old = Date().addingTimeInterval(-3600)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent(ours).path)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: inSub.path)
        XCTAssertEqual(TetherIngest.sweepStaleTempFiles(in: root), 1)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(ours).path), "an old temp of ours goes")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(fresh).path), "a recent one may belong to a running download")
        XCTAssertTrue(fm.fileExists(atPath: inSub.path), "only the top of the destination is swept")
        for name in lookalikes { XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(name).path), "\(name) is not ours") }
    }

    func testTheDestinationAndTheWatchedFolderMayNotOverlapInEitherDirection() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("TetherOverlap-\(UUID().uuidString)", isDirectory: true)
        let library = base.appendingPathComponent("Library", isDirectory: true)
        let watched = library.appendingPathComponent("2026/12-09", isDirectory: true)
        try fm.createDirectory(at: watched, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        XCTAssertNotNil(TetherIngest.destinationProblem(library, source: watched), "the watched folder inside the destination: copies land in it")
        XCTAssertNotNil(TetherIngest.destinationProblem(watched, source: library), "the destination inside the watched folder")
        XCTAssertNil(TetherIngest.destinationProblem(base.appendingPathComponent("Other"), source: watched))
        // Spelled differently: case, and a symlink to the folder.
        let link = base.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: library)
        XCTAssertNotNil(TetherIngest.destinationProblem(link, source: watched), "a symlink to the destination is the same folder")
        XCTAssertNotNil(TetherIngest.destinationProblem(URL(fileURLWithPath: library.path.uppercased()), source: watched), "case-insensitive")
        XCTAssertNotNil(TetherIngest.destinationProblem(library, source: link.appendingPathComponent("2026/12-09")), "a symlinked spelling of the watched folder")
    }

    func testTheCameraSourceIsMarkedUnverifiedAndTheEntitlementIsDeclaredAsAGuess() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let camera = try String(contentsOf: repo.appendingPathComponent("Sources/Rendering/CameraTetherSource.swift"), encoding: .utf8)
        XCTAssertTrue(camera.contains("UNVERIFIED ON HARDWARE"))
        let yml = try String(contentsOf: repo.appendingPathComponent("project.yml"), encoding: .utf8)
        XCTAssertTrue(yml.contains("com.apple.security.device.usb: true"))
        XCTAssertTrue(yml.contains("A GUESS"))
    }

    func testTheLibraryMenuHasTetherAndNoShortcutForIt() throws {
        let app = try source("Sources/App/PhotoAppApp.swift")
        let library = try XCTUnwrap(app.range(of: "CommandMenu(\"Library\")")).upperBound
        let rest = String(app[library...])
        let item = try XCTUnwrap(rest.range(of: "Button(\"Tether…\") { catalog.tetherRequested = true }"))
        XCTAssertTrue(rest[item.upperBound...].prefix(500).contains("catalog.tetherSheetPresented"))
        XCTAssertFalse(rest[item.upperBound...].prefix(500).contains(".keyboardShortcut"), "no shortcut: nothing to add to KeyboardShortcutCatalog")
    }
}

// MARK: - The folder source (real folder, no camera)

final class FolderTetherSourceTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("FolderTetherSourceTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    func testBaselineIsIgnoredNewFilesAreReportedOnceAndTheSourceIsNeverTouched() async throws {
        try Data("old".utf8).write(to: root.appendingPathComponent("old.jpg"))
        let source = FolderTetherSource(folder: root, debounce: 0.1)
        let box = EventBox()
        let started = await source.start { box.add($0) }
        XCTAssertEqual(started, .started)
        defer { source.stop() }
        try Data("new-bytes".utf8).write(to: root.appendingPathComponent("new.jpg"))
        try Data("x".utf8).write(to: root.appendingPathComponent("notes.txt"))
        for _ in 0..<400 where box.files.isEmpty { try await Task.sleep(nanoseconds: 25_000_000) }
        let files = box.files
        XCTAssertEqual(files.map(\.name), ["new.jpg"])
        XCTAssertEqual(files.first?.size, 9)
        let staging = root.deletingLastPathComponent().appendingPathComponent(".staging-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        try await XCTUnwrap(files.first).download(staging)
        XCTAssertEqual(try String(contentsOf: staging, encoding: .utf8), "new-bytes")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("new.jpg").path), "the source file is still there")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("old.jpg").path))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(box.files.count, 1, "reported once")
    }

    func testASymlinkIsNeverReportedOnlyRegularFiles() async throws {
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).jpg")
        try Data("target".utf8).write(to: outside)
        defer { try? fm.removeItem(at: outside) }
        let source = FolderTetherSource(folder: root, debounce: 0.1)
        let box = EventBox()
        _ = await source.start { box.add($0) }
        defer { source.stop() }
        try fm.createSymbolicLink(at: root.appendingPathComponent("link.jpg"), withDestinationURL: outside)
        try Data("real".utf8).write(to: root.appendingPathComponent("real.jpg"))
        for _ in 0..<400 where box.files.isEmpty { try await Task.sleep(nanoseconds: 25_000_000) }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(box.files.map(\.name), ["real.jpg"])
    }

    func testAMissingFolderCannotStart() async {
        let source = FolderTetherSource(folder: root.appendingPathComponent("nope"))
        guard case .failed(let reason) = await source.start(onEvent: { _ in }) else { return XCTFail("should not start") }
        XCTAssertTrue(reason.contains("could not be found"))
    }
}

private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [TetherRemoteFile] = []
    func add(_ event: TetherEvent) {
        if case .newFile(let file) = event { lock.lock(); all.append(file); lock.unlock() }
    }
    var files: [TetherRemoteFile] { lock.lock(); defer { lock.unlock() }; return all }
}

// MARK: - The model, driven by a fake source

@MainActor
final class TetherModelTests: XCTestCase {
    private var root: URL!
    private var dest: URL!
    private var watched: URL!
    private var db: CatalogDatabase!
    private var catalog: CatalogModel!
    private var model: TetherModel!
    private var fake: FakeTetherSource!
    private var suiteName = ""
    private var panelAnswers: [URL?] = []
    private let busyBox = StringBox()
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("TetherModelTests-\(UUID().uuidString)", isDirectory: true)
        dest = root.appendingPathComponent("dest", isDirectory: true)
        watched = root.appendingPathComponent("watched", isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        try fm.createDirectory(at: watched, withIntermediateDirectories: true)
        db = try CatalogDatabase(inMemory: true)
        suiteName = "TetherModelTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        catalog = CatalogModel(database: db, defaults: defaults)
        fake = FakeTetherSource()
        let source = fake!
        model = TetherModel(
            preferences: AppPreferences(defaults: defaults),
            chooseFolder: { [unowned self] _, _, _ in panelAnswers.isEmpty ? nil : panelAnswers.removeFirst() },
            makeSource: { _, _ in source }
        )
        model.retryDelay = 0.05
        var options = model.options
        options.source = .camera
        model.options = options
        panelAnswers = []
    }

    override func tearDown() async throws {
        model.stop()
        try? fm.removeItem(at: root)
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    private var providers: RenameProviders { RenameProviders(openPhotoPath: { nil }, busyReason: { [busyBox] in busyBox.value }) }

    private func waitUntil(_ condition: @autoclosure () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func startSession() {
        panelAnswers = [dest]
        model.chooseDestination()
        model.start(providers: providers, catalog: catalog)
    }

    private func catalogued(_ name: String) async throws -> Photo? { try await catalog.catalogedPhoto(atPath: dest.appendingPathComponent(name).path) }

    func testAnArrivingPhotoIsSavedAddedToTheLibrarySelectedAndTheSourceIsToldItWorked() async throws {
        startSession()
        XCTAssertTrue(model.isRunning)
        fake.emit(.newFile(FakeTetherSource.file("DSC_0001.JPG")))
        try await waitUntil(model.receivedCount == 1)
        XCTAssertEqual(model.receivedCount, 1)
        XCTAssertEqual(model.lastName, "DSC_0001.JPG")
        XCTAssertTrue(fm.fileExists(atPath: dest.appendingPathComponent("DSC_0001.JPG").path))
        let photo = try await catalogued("DSC_0001.JPG")
        let id = try XCTUnwrap(photo?.id)
        XCTAssertEqual(catalog.selectedPhotoIDs, [id], "the newest photo is selected")
        try await waitUntil(!fake.finishedFiles.isEmpty)
        XCTAssertEqual(fake.finishedFiles.map(\.id), ["DSC_0001.JPG"])
        XCTAssertEqual(fake.finishedFiles.map(\.success), [true])
        XCTAssertFalse(catalog.tetherBusy)
    }

    func testTheNewestSelectionFollowsEachArrivalAndCanBeSwitchedOff() async throws {
        startSession()
        fake.emit(.newFile(FakeTetherSource.file("a.jpg")))
        fake.emit(.newFile(FakeTetherSource.file("b.jpg")))
        try await waitUntil(model.receivedCount == 2)
        let b = try await catalogued("b.jpg")
        XCTAssertEqual(catalog.selectedPhotoIDs, [try XCTUnwrap(b?.id)], "the latest arrival replaces the selection")

        model.stop()
        var options = model.options
        options.newest = .nothing
        model.options = options
        startSession()
        catalog.setSelection([])
        fake.emit(.newFile(FakeTetherSource.file("c.jpg")))
        try await waitUntil(model.receivedCount == 1)
        XCTAssertTrue(catalog.selectedPhotoIDs.isEmpty)
    }

    func testOpenInEditorAsksTheWindowToOpenTheFile() async throws {
        let opened = StringBox()
        model.openPhoto = { url in opened.value = url.lastPathComponent; return true }
        var options = model.options
        options.newest = .openInEditor
        model.options = options
        startSession()
        fake.emit(.newFile(FakeTetherSource.file("shot.jpg")))
        try await waitUntil(opened.value != nil)
        XCTAssertEqual(opened.value, "shot.jpg")
    }

    func testAPhotoThatArrivesWhileAnotherToolIsBusyWaitsAndIsAddedWhenItIsFree() async throws {
        busyBox.value = "A rename is running."
        startSession()
        // Starting is itself refused while busy: clear, start, then make it busy.
        XCTAssertFalse(model.isRunning)
        busyBox.value = nil
        startSession()
        XCTAssertTrue(model.isRunning)
        busyBox.value = "Photo Merge is in progress."
        fake.emit(.newFile(FakeTetherSource.file("late.jpg")))
        try await waitUntil(model.waitingCount == 1)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.receivedCount, 0, "nothing is written while the other tool runs")
        XCTAssertFalse(fm.fileExists(atPath: dest.appendingPathComponent("late.jpg").path))
        XCTAssertEqual(model.waitingCount, 1, "the photo is kept, not dropped")
        busyBox.value = nil
        try await waitUntil(model.receivedCount == 1)
        XCTAssertTrue(fm.fileExists(atPath: dest.appendingPathComponent("late.jpg").path))
    }

    func testAFileToolBusyOnTheCatalogAlsoHoldsPhotosBack() async throws {
        startSession()
        catalog.xmpBusy = true
        fake.emit(.newFile(FakeTetherSource.file("held.jpg")))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.receivedCount, 0)
        catalog.xmpBusy = false
        try await waitUntil(model.receivedCount == 1)
    }

    func testTheTetherFlagIsBusyOnlyWhileAPhotoIsBeingAdded() async throws {
        let sawBusy = StringBox()
        let catalogRef = catalog!
        startSession()
        let file = TetherRemoteFile(id: "x", name: "x.jpg", size: 2, captureDate: nil, download: { staging in
            let busy = await MainActor.run { catalogRef.tetherBusy }
            sawBusy.value = busy ? "busy" : "idle"
            try Data("ab".utf8).write(to: staging)
        })
        XCTAssertFalse(catalog.tetherBusy, "a running session between photos does not block other tools")
        fake.emit(.newFile(file))
        try await waitUntil(model.receivedCount == 1)
        XCTAssertEqual(sawBusy.value, "busy")
        XCTAssertFalse(catalog.tetherBusy)
        XCTAssertTrue(catalog.fileToolBusy == false)
    }

    func testAFailedDownloadIsAnAlertCountsAsFailedAndTheSourceIsToldSo() async throws {
        startSession()
        fake.emit(.newFile(FakeTetherSource.file("short.jpg", bytes: "12", size: 99)))
        try await waitUntil(model.failedCount == 1)
        XCTAssertEqual(model.receivedCount, 0)
        let posted = try XCTUnwrap(catalog.postedFeedback.first)
        XCTAssertEqual(posted.kind, .error)
        XCTAssertTrue(posted.message.contains("short.jpg"))
        XCTAssertTrue(posted.message.contains("Nothing was deleted"))
        XCTAssertFalse(fm.fileExists(atPath: dest.appendingPathComponent("short.jpg").path))
        try await waitUntil(!fake.finishedFiles.isEmpty)
        // Retried (three attempts, one alert), then handed back as handled so a folder watcher never offers it again.
        XCTAssertEqual(fake.finishedFiles.map(\.success), [true])
        XCTAssertEqual(catalog.postedFeedback.count, 1)
        // The session goes on: the next photo still arrives.
        fake.emit(.newFile(FakeTetherSource.file("ok.jpg")))
        try await waitUntil(model.receivedCount == 1)
    }

    /// A file whose download fails `failures` times and then works.
    private func flakyFile(_ name: String, failures: Int, counter: CounterBox) -> TetherRemoteFile {
        TetherRemoteFile(id: name, name: name, size: 5, captureDate: nil, download: { staging in
            if counter.increment() <= failures { throw NSError(domain: "flaky", code: 1) }
            try Data("bytes".utf8).write(to: staging)
        })
    }

    func testAFailedFileIsTriedAgainAndAddedWithoutAnyAlertWhenALaterAttemptWorks() async throws {
        startSession()
        let counter = CounterBox()
        fake.emit(.newFile(flakyFile("flaky.jpg", failures: 2, counter: counter)))
        try await waitUntil(model.receivedCount == 1)
        XCTAssertEqual(model.receivedCount, 1)
        XCTAssertEqual(counter.value, 3)
        XCTAssertEqual(model.failedCount, 0)
        XCTAssertTrue(catalog.postedFeedback.isEmpty, "a failure that was recovered is never reported")
        try await waitUntil(!fake.finishedFiles.isEmpty)
        XCTAssertEqual(fake.finishedFiles.map(\.success), [true])
        XCTAssertTrue(fm.fileExists(atPath: dest.appendingPathComponent("flaky.jpg").path))
    }

    func testAFileThatKeepsFailingIsTriedThreeTimesAndReportedOnce() async throws {
        startSession()
        let counter = CounterBox()
        fake.emit(.newFile(flakyFile("bad.jpg", failures: 100, counter: counter)))
        try await waitUntil(model.failedCount == 1)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(counter.value, TetherModel.maxAttempts)
        XCTAssertEqual(model.failedCount, 1)
        XCTAssertEqual(catalog.postedFeedback.count, 1)
        XCTAssertEqual(fake.finishedFiles.map(\.success), [true])
        XCTAssertEqual(model.waitingCount, 0)
        // Offered again by the source after that: the session already handled it, it stays dropped.
        fake.emit(.newFile(flakyFile("bad.jpg", failures: 100, counter: counter)))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(counter.value, TetherModel.maxAttempts)
    }

    func testASecondSessionIntoTheSameDestinationContinuesTheNumbering() async throws {
        var options = model.options
        options.renameTemplate = "Wedding-{seq:3}"
        model.options = options
        startSession()
        fake.emit(.newFile(FakeTetherSource.file("DSC_0001.JPG")))
        fake.emit(.newFile(FakeTetherSource.file("DSC_0002.JPG")))
        try await waitUntil(model.receivedCount == 2)
        model.stop()
        try await waitUntil(!model.isRunning && !model.isIngesting)
        startSession()
        try await Task.sleep(nanoseconds: 150_000_000)   // the fake keeps the first session's handler until the new start has run
        fake.emit(.newFile(FakeTetherSource.file("DSC_0003.JPG")))
        try await waitUntil(model.receivedCount == 1)
        let names = ((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        XCTAssertEqual(names, ["Wedding-001.JPG", "Wedding-002.JPG", "Wedding-003.JPG"])
    }

    func testARegistrationFailureIsNotRetriedBecauseTheFileIsAlreadySaved() async throws {
        startSession()
        try db.dbQueue.close()   // the Library can no longer be written: registering the saved file throws
        let counter = CounterBox()
        let file = TetherRemoteFile(id: "reg.jpg", name: "reg.jpg", size: 5, captureDate: nil, download: { staging in
            counter.increment()
            try Data("bytes".utf8).write(to: staging)
        })
        fake.emit(.newFile(file))
        try await waitUntil(model.failedCount == 1)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(counter.value, 1, "downloaded exactly once")
        XCTAssertEqual(model.failedCount, 1)
        XCTAssertEqual(catalog.postedFeedback.count, 1)
        XCTAssertEqual(((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).filter { !$0.hasPrefix(".") }, ["reg.jpg"])
    }

    func testStopDuringARetryWaitCountsTheFileAsNotDownloadedAndAllowsANewSession() async throws {
        model.retryDelay = 2
        startSession()
        let counter = CounterBox()
        fake.emit(.newFile(flakyFile("later.jpg", failures: 100, counter: counter)))
        try await waitUntil(counter.value == 1 && model.waitingCount == 1)
        XCTAssertEqual(model.waitingCount, 1, "the retry waits in the queue")
        model.stop()
        XCTAssertFalse(model.isRunning)
        let message = try XCTUnwrap(model.feedback?.message)
        XCTAssertTrue(message.contains("1 photo had not been downloaded"), message)
        XCTAssertEqual(model.failedCount, 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(counter.value, 1, "no download after Stop")
        XCTAssertTrue(catalog.postedFeedback.isEmpty)
        for _ in 0..<100 where !model.isRunning {
            model.start(providers: providers, catalog: catalog)
            if !model.isRunning { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        XCTAssertTrue(model.isRunning, "a new session is accepted once the old drain has ended")
        XCTAssertFalse(model.isIngesting)
    }

    func testStopWhileTheDestinationIsBeingReadNeverStartsTheSource() async throws {
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        model.sequenceScan = { _, _ in entered.signal(); gate.wait(); return 1 }
        startSession()
        try await waitUntil(entered.wait(timeout: .now()) == .success)   // the scan is running (and held)
        model.stop()
        gate.signal()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(fake.startCount, 0, "a session that is already over opens no source")
        XCTAssertFalse(model.isRunning)
    }

    func testTheSameFileIsNeverIngestedTwiceAndOtherFileTypesAreIgnored() async throws {
        startSession()
        fake.emit(.newFile(FakeTetherSource.file("a.jpg", id: "same")))
        fake.emit(.newFile(FakeTetherSource.file("a.jpg", id: "same")))
        fake.emit(.newFile(FakeTetherSource.file("clip.mov")))
        fake.emit(.newFile(FakeTetherSource.file("a.xmp")))
        try await waitUntil(model.receivedCount == 1)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(model.receivedCount, 1)
        XCTAssertEqual(model.failedCount, 0)
        XCTAssertEqual(((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).filter { !$0.hasPrefix(".") }, ["a.jpg"])
    }

    func testARawAndJpegPairKeepOneSequenceNumberThroughTheModel() async throws {
        var options = model.options
        options.renameTemplate = "Wedding-{seq:3}"
        model.options = options
        startSession()
        fake.emit(.newFile(FakeTetherSource.file("DSC_0010.NEF")))
        fake.emit(.newFile(FakeTetherSource.file("DSC_0010.JPG")))
        fake.emit(.newFile(FakeTetherSource.file("DSC_0011.JPG")))
        try await waitUntil(model.receivedCount == 3)
        let names = ((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        XCTAssertEqual(names, ["Wedding-001.JPG", "Wedding-001.NEF", "Wedding-002.JPG"])
    }

    func testStoppingLeavesWaitingPhotosUndownloadedAndSaysNothingWasDeleted() async throws {
        startSession()
        busyBox.value = "A rename is running."
        fake.emit(.newFile(FakeTetherSource.file("waiting.jpg")))
        try await waitUntil(model.waitingCount == 1)
        model.stop()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(fake.stopCount, 1)
        let feedback = try XCTUnwrap(model.feedback)
        XCTAssertEqual(feedback.kind, .incomplete, "photos not downloaded is not a clean finish")
        XCTAssertTrue(feedback.message.contains("1 photo had not been downloaded") || feedback.message.contains("1 photo "), feedback.message)
        XCTAssertTrue(feedback.message.contains("Nothing was deleted"))
        busyBox.value = nil
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(fm.fileExists(atPath: dest.appendingPathComponent("waiting.jpg").path), "a stopped session adds nothing more")
    }

    func testACleanStopIsADoneToastAndEventsAfterItAreIgnored() async throws {
        startSession()
        fake.emit(.newFile(FakeTetherSource.file("a.jpg")))
        try await waitUntil(model.receivedCount == 1)
        model.stop()
        XCTAssertEqual(model.feedback?.kind, .done)
        XCTAssertTrue(model.feedback?.message.contains("1 photo added") == true)
        fake.emit(.newFile(FakeTetherSource.file("b.jpg")))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(model.receivedCount, 1)
    }

    func testASourceThatGoesAwayEndsTheSessionWithAnAlert() async throws {
        startSession()
        fake.emit(.device("Nikon D610"))
        try await waitUntil(model.deviceName == "Nikon D610")
        fake.emit(.ended("The camera was disconnected."))
        try await waitUntil(!model.isRunning)
        XCTAssertEqual(model.feedback?.kind, .incomplete)
        XCTAssertTrue(model.feedback?.message.contains("The camera was disconnected.") == true)
        XCTAssertEqual(fake.stopCount, 1)
    }

    func testStartingIsRefusedWhileAnotherToolIsBusyAndWhenTheSourceCannotStart() async throws {
        busyBox.value = "Photos are being copied into the Library — wait for it to finish."
        startSession()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(model.sheetError, "Photos are being copied into the Library — wait for it to finish.")
        busyBox.value = nil
        fake.startResult = .failed("The folder could not be watched.")
        model.start(providers: providers, catalog: catalog)
        try await waitUntil(model.sheetError == "The folder could not be watched.")
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(model.sheetError, "The folder could not be watched.")
        XCTAssertFalse(model.canStart == false, "the user can try again")
    }

    func testFolderModeNeedsAWatchedFolderOutsideTheDestination() async throws {
        var options = model.options
        options.source = .folder
        model.options = options
        panelAnswers = [dest]
        model.chooseDestination()
        XCTAssertFalse(model.canStart, "no watched folder yet")
        panelAnswers = [root]   // contains the destination: new photos would land inside the folder being watched
        model.chooseSourceFolder()
        XCTAssertNotNil(model.sheetError)
        XCTAssertNil(model.sourceFolder)
        panelAnswers = [watched]
        model.chooseSourceFolder()
        XCTAssertNil(model.sheetError)
        XCTAssertEqual(model.sourceFolder, watched)
        XCTAssertTrue(model.canStart)
    }

    func testTheSheetFlagFollowsThePresentedState() {
        XCTAssertFalse(catalog.tetherSheetPresented)
        model.present(catalog: catalog)
        XCTAssertTrue(catalog.tetherSheetPresented)
        XCTAssertTrue(catalog.toolSheetIsBusy)
        model.dismiss()
        XCTAssertFalse(catalog.tetherSheetPresented)
        XCTAssertFalse(catalog.toolSheetIsBusy)
    }

    // MARK: Stop while a photo is being copied

    func testStopWaitsForThePhotoBeingCopiedAndTheSummaryCountsIt() async throws {
        let gate = DownloadGate()
        startSession()
        let slow = TetherRemoteFile(id: "slow", name: "slow.jpg", size: 2, captureDate: nil, download: { staging in
            await gate.wait()
            try Data("ab".utf8).write(to: staging)
        })
        fake.emit(.newFile(slow))
        try await waitUntil(model.isIngesting)
        model.stop()
        XCTAssertNil(model.feedback, "the summary waits for the photo in flight")
        XCTAssertTrue(catalog.tetherBusy, "the destination is still being written to")
        XCTAssertEqual(fake.stopCount, 1)
        // A restart during the copy is refused: it would share the folder and the counters with the old session.
        panelAnswers = [dest]
        model.start(providers: providers, catalog: catalog)
        XCTAssertEqual(model.sheetError, "The previous session is still finishing its last photo. Try again in a moment.")
        gate.open()
        try await waitUntil(model.feedback != nil)
        XCTAssertEqual(model.feedback?.kind, .done)
        XCTAssertTrue(model.feedback?.message.contains("1 photo added") == true, model.feedback?.message ?? "")
        XCTAssertTrue(fm.fileExists(atPath: dest.appendingPathComponent("slow.jpg").path))
        XCTAssertFalse(catalog.tetherBusy)
        // Now a new session may start, from zero.
        startSession()
        XCTAssertTrue(model.isRunning)
        XCTAssertEqual(model.receivedCount, 0)
    }

    func testAFolderThatTheLibraryAlreadyWatchesIsRefused() async throws {
        var options = model.options
        options.source = .folder
        model.options = options
        panelAnswers = [dest]
        model.chooseDestination()
        panelAnswers = [watched]
        model.chooseSourceFolder()
        catalog.watchedFolderPaths = [watched.path]
        model.start(providers: providers, catalog: catalog)
        XCTAssertFalse(model.isRunning)
        XCTAssertTrue(model.sheetError?.contains("Watch for New Photos") == true)
    }

    func testAStopDuringTheDownloadIsNotAFailure() async throws {
        let gate = DownloadGate()
        startSession()
        let file = TetherRemoteFile(id: "cut", name: "cut.jpg", size: 2, captureDate: nil, download: { _ in
            await gate.wait()
            throw CameraTetherError.stopped   // what a camera source does when Stop abandons the transfer
        })
        fake.emit(.newFile(file))
        try await waitUntil(model.isIngesting)
        model.stop()
        gate.open()
        try await waitUntil(model.feedback != nil)
        XCTAssertEqual(model.failedCount, 0)
        XCTAssertTrue(catalog.postedFeedback.isEmpty, "no error alert after pressing Stop")
        XCTAssertEqual(model.feedback?.kind, .incomplete)
        XCTAssertTrue(model.feedback?.message.contains("1 photo had not been downloaded") == true, model.feedback?.message ?? "")
        XCTAssertFalse(model.feedback?.message.contains("failed") == true)
    }

    func testADifferentErrorDuringAPendingStopIsStillAFailure() async throws {
        let gate = DownloadGate()
        startSession()
        struct DiskFull: Error {}
        let file = TetherRemoteFile(id: "full", name: "full.jpg", size: 2, captureDate: nil, download: { _ in
            await gate.wait()
            throw DiskFull()
        })
        fake.emit(.newFile(file))
        try await waitUntil(model.isIngesting)
        model.stop()
        gate.open()
        try await waitUntil(model.feedback != nil)
        XCTAssertEqual(model.failedCount, 1)
        XCTAssertEqual(catalog.postedFeedback.first?.kind, .error, "a real I/O error is shown")
        XCTAssertEqual(model.feedback?.kind, .incomplete)
        XCTAssertTrue(model.feedback?.message.contains("1 failed") == true, model.feedback?.message ?? "")
        XCTAssertFalse(model.feedback?.message.contains("had not been downloaded") == true)
    }

    func testStopBeforeTheSourceHasFinishedStartingStopsItAndIgnoresEverythingAfter() async throws {
        let gate = DownloadGate()
        fake.startGate = gate
        startSession()
        XCTAssertTrue(model.isRunning)
        try await waitUntil(fake.startCount == 1)   // the scan is done and the source is inside its (gated) start
        model.stop()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(model.feedback?.kind, .done)
        gate.open()
        try await waitUntil(fake.stopCount == 2)   // the late start is told to stop again
        XCTAssertEqual(fake.stopCount, 2)
        fake.emit(.newFile(FakeTetherSource.file("after.jpg")))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(model.receivedCount, 0)
        XCTAssertFalse(fm.fileExists(atPath: dest.appendingPathComponent("after.jpg").path), "an event after Stop is ignored")
    }

    func testTheWatchedFolderRefusalComparesFoldersNotSpellings() async throws {
        var options = model.options
        options.source = .folder
        model.options = options
        panelAnswers = [dest]
        model.chooseDestination()
        panelAnswers = [watched]
        model.chooseSourceFolder()
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        for spelling in [watched.path.uppercased(), link.appendingPathComponent("watched").path] {
            catalog.watchedFolderPaths = [spelling]
            model.start(providers: providers, catalog: catalog)
            XCTAssertFalse(model.isRunning, spelling)
            XCTAssertTrue(model.sheetError?.contains("Watch for New Photos") == true, spelling)
        }
    }
}

final class DownloadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    func open() { lock.withLock { isOpen = true } }
    func wait() async {
        while true {
            if lock.withLock({ isOpen }) { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?
    var value: Error? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

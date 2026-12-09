import Foundation

/// Brings ONE tethered photo into the destination folder: download into a hidden temp file there ("staged"), check its size, name it with the
/// session's template, and publish it under that name with the same never-overwrite commit Enhance and Copy Photos use
/// (`PhotoEnhancer.commitExclusively`). The source (a camera, a watched folder) is only ever read by `file.download`; this file has no
/// delete or move of anything but its own hidden temp file, and no API of a camera that deletes (a test pins that).
enum TetherIngest {
    enum Outcome: Equatable, Sendable {
        /// The photo now at this URL (its final name).
        case saved(URL)
        /// Not a photo this app imports (a movie, a sidecar): left alone.
        case skipped(String)
        case failed(String)
    }

    /// Disk reads, injectable so tests can fake a short download or a camera date.
    struct Environment: Sendable {
        var fileSize: @Sendable (URL) -> Int64?
        /// The capture wall clock (UTC digits) of a downloaded file: its own EXIF date first, then the date the source reported (a real
        /// instant, re-expressed as wall clock), then the file's own date.
        var captureDate: @Sendable (_ file: URL, _ reported: Date?) -> Date
        static let live = Environment(
            fileSize: { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? Int64 },
            captureDate: { file, reported in
                if let exif = CaptureDate.exifDate(from: file) { return exif }
                if let reported { return CaptureDate.wallClockDate(fromInstant: reported) }
                return CaptureDate.read(from: file, fallback: Date())
            }
        )
    }

    /// Whether a file name is a photo the Library imports (movies and sidecars a camera also writes are ignored, never downloaded).
    static func isPhotoName(_ name: String) -> Bool {
        WatchedFileFilter.isCandidate(URL(fileURLWithPath: "/" + name))
    }

    /// Step 1 (blocking disk I/O: call off the main actor). Downloads to a fresh hidden temp file in `destination` and checks its size.
    /// Returns the staged file, or a failure with the temp already removed.
    static func stage(_ file: TetherRemoteFile, in destination: URL, environment: Environment = .live) async -> Result<URL, FailureReason> {
        let temp = destination.appendingPathComponent(".\(UUID().uuidString).tether.tmp")
        do {
            try await file.download(temp)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return .failure(FailureReason("Download failed: \(error.localizedDescription)"))
        }
        let size = environment.fileSize(temp) ?? 0
        if size == 0 || (file.size > 0 && size != file.size) {
            try? FileManager.default.removeItem(at: temp)
            let expected = file.size > 0 ? " (expected \(file.size) bytes, got \(size))" : " (the file is empty)"
            return .failure(FailureReason("The download was incomplete and was discarded" + expected))
        }
        return .success(temp)
    }

    struct FailureReason: Error, Equatable, Sendable {
        let text: String
        init(_ text: String) { self.text = text }
    }

    /// Step 2 (small disk I/O). Names the staged file, creates the date folder and publishes it without ever overwriting. The staged temp
    /// file is removed in every case. `namer` advances only when a name was rendered.
    static func commit(
        staged: URL, file: TetherRemoteFile, destination: URL, options: TetherOptions, namer: inout TetherNamer, environment: Environment = .live
    ) -> Outcome {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: staged) }
        let template: CompiledNamingTemplate
        switch NamingTemplate.compile(options.renameTemplate) {
        case .success(let compiled): template = compiled
        case .failure(let error): return .failed(error.errorDescription ?? "The name template is not valid.")
        }
        let captured = environment.captureDate(staged, file.captureDate)
        let base: String
        switch namer.baseName(for: file.name, template: template, captureDate: captured) {
        case .success(let rendered): base = rendered
        case .failure(let error): return .failed(error.errorDescription ?? "The name could not be built.")
        }
        let folder = ImportCopyPlan.destinationFolder(root: destination, date: captured, subfolders: options.subfolders)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return .failed("Could not create the folder: \(error.localizedDescription)")
        }
        let ext = URL(fileURLWithPath: file.name).pathExtension
        func url(_ attempt: Int) -> URL {
            let text = attempt == 0 ? base : PhotoExporter.baseNameFitting(base, suffix: " (\(attempt + 1))", fileExtension: ext)
            return ext.isEmpty ? folder.appendingPathComponent(text) : folder.appendingPathComponent(text).appendingPathExtension(ext)
        }
        var attempt = 0
        func nextFree() -> URL {
            while attempt < 1000 {
                let candidate = url(attempt)
                attempt += 1
                if isFree(candidate) { return candidate }
            }
            // No free name in 1000 tries: hand the commit a name that cannot be created (the temp file itself), so it fails cleanly.
            return staged
        }
        do {
            let final = try PhotoEnhancer.commitExclusively(staged, nextCandidate: nextFree)
            return .saved(final)
        } catch {
            return .failed("Could not save the photo: \(error.localizedDescription)")
        }
    }

    /// A name is usable when nothing is there and the new photo would not silently adopt an existing edit file, `<file>.xmp`, or a shared
    /// `<base>.xmp` (the Library reads all three beside a photo).
    static func isFree(_ candidate: URL) -> Bool {
        !RenameEngine.itemExists(candidate)
            && !RenameEngine.itemExists(SidecarStore.sidecarURL(for: candidate))
            && !RenameEngine.itemExists(XMPSidecarStore.alternateSidecarURL(for: candidate))
            && !RenameEngine.itemExists(XMPSidecarStore.sidecarURL(for: candidate))
    }

    /// The destination may not be the watched folder or inside it (new files would be reported again), and a destination that contains the
    /// watched folder is refused too, so a session never writes into the folder it reads.
    static func destinationProblem(_ destination: URL, source: URL?) -> String? {
        guard let source else { return nil }
        func key(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased() }
        let d = key(destination), s = key(source)
        if d == s || d.hasPrefix(s + "/") { return "Choose a destination outside the folder the camera software saves into." }
        return nil
    }
}

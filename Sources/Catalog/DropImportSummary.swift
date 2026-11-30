import Foundation

/// The one result of importing several dropped photos, as a `Feedback`. Pure. Anything that was NOT added is an alert (`.incomplete`),
/// never a toast (`FeedbackClassifier.batch`).
enum DropImportSummary {
    private static func photos(_ n: Int) -> String { "\(n) photo\(n == 1 ? "" : "s")" }

    /// - Parameters:
    ///   - added: photos newly put in the Library.
    ///   - alreadyIn: photos that were in the Library already (counted, not an error).
    ///   - notAdded: photos that were not added (folder not granted, a refused state, a failed write).
    ///   - folderNames: the folders the added / already-present photos sit in, for the wording.
    ///   - problems: why photos were not added, one short phrase each (shown after the counts).
    ///   - warnings: things that went wrong WITHOUT leaving a photo out (a folder's access could not be saved): never dropped. With
    ///     nothing left out the result is a `.warning` toast that names them; with something left out they are appended to the alert.
    static func feedback(added: Int, alreadyIn: Int, notAdded: Int, folderNames: [String], problems: [String], warnings: [String] = []) -> Feedback {
        var feedback = base(added: added, alreadyIn: alreadyIn, notAdded: notAdded, folderNames: folderNames, problems: problems)
        guard !warnings.isEmpty else { return feedback }
        feedback.message += " " + warnings.joined(separator: " ")
        if feedback.kind == .done || feedback.kind == .nothingToDo { feedback.kind = .warning }
        return feedback
    }

    private static func base(added: Int, alreadyIn: Int, notAdded: Int, folderNames: [String], problems: [String]) -> Feedback {
        let kind = FeedbackClassifier.batch(written: added, unchanged: alreadyIn, notWritten: notAdded)
        switch kind {
        case .incomplete:
            var message = "\(photos(notAdded)) \(notAdded == 1 ? "was" : "were") not added to the Library"
            message += problems.isEmpty ? "." : ": \(problems.joined(separator: "; "))."
            if added > 0 { message += " \(photos(added)) \(added == 1 ? "was" : "were") added." }
            return Feedback(kind: .incomplete, title: CatalogModel.feedbackTitle, message: message)
        case .nothingToDo:
            let total = alreadyIn
            return Feedback(kind: .nothingToDo, title: CatalogModel.feedbackTitle,
                            message: total == 1 ? "This photo is already in the Library." : "These \(total) photos are already in the Library.")
        default:
            var message = "Added \(photos(added)) to the Library"
            if folderNames.count == 1, let name = folderNames.first { message += " from \u{201C}\(name)\u{201D}" }
            else if folderNames.count > 1 { message += " from \(folderNames.count) folders" }
            message += "."
            if alreadyIn > 0 { message += " (\(alreadyIn) \(alreadyIn == 1 ? "was" : "were") already in it)" }
            return Feedback(kind: .done, title: CatalogModel.feedbackTitle, message: message)
        }
    }

    /// Every folder prompt was declined (or refused): nothing was added, the first photo opens in the Editor instead (the old behaviour).
    static func fallbackFeedback(otherPhotos: Int) -> Feedback {
        let message = "Opened one photo. \(photos(otherPhotos)) \(otherPhotos == 1 ? "was" : "were") not added to the Library because Lightbench was not given access to "
            + "their folder. Drop the photos again and choose the folder when asked, or drop the folder itself."
        return Feedback(kind: .incomplete, title: CatalogModel.feedbackTitle, message: message)
    }
}

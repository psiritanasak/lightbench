import Foundation

/// Runs a batch rename (and its Undo) across BOTH halves — the files on disk
/// (`RenameEngine`) and the catalog rows + rename log (`CatalogDatabase`) —
/// so that a failure in either half leaves neither changed.
///
/// Order matters: FILES first, then the catalog. If the catalog transaction
/// then fails, the files are moved back (a second engine pass); if THAT also
/// fails the error says so, because the catalog still holds the old paths
/// while some files sit under new names. The reverse order would leave rows
/// pointing at files that don't exist yet.
///
/// Blocking file I/O: call from a detached task, never the main actor.
enum RenameApplier {
    struct Failure: Error, LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// Applies `moves`, returning how many photos were renamed. All-or-nothing.
    ///
    /// Crash safety (D40): the batch is written to the catalog's `pending_rename` journal BEFORE the first file moves; the same
    /// transaction that updates the catalog paths deletes it. A crash in between is resolved at the next launch by
    /// `PendingRenameReconciler`. The journal is dropped here only when the files are known to be back where they started.
    static func apply(
        _ moves: [RenameMove],
        database: CatalogDatabase,
        move: RenameEngine.MoveFunction = RenameEngine.exclusiveMove,
        afterFilesMoved: () async throws -> Void = {}
    ) async throws -> Int {
        guard !moves.isEmpty else { return 0 }
        let prepared = try RenameEngine.prepare(moves)
        try await journal(prepared, direction: .apply, undoOfBatchID: nil, database: database)
        do {
            try RenameEngine.execute(prepared, move: move)
        } catch let failure as RenameEngine.Failure {
            if !failure.leftFilesBehind { try? await database.discardPendingRename(token: prepared.token) }
            throw failure
        }
        do {
            // `afterFilesMoved` is a test seam (see `undoLast`).
            try await afterFilesMoved()
            _ = try await database.renamePhotos(moves, pendingToken: prepared.token)
            return moves.count
        } catch {
            try await rollBackFiles(moves, original: error, move: move, catalogListsNewNames: false, database: database, replacing: prepared.token)
            throw Failure(message: "The catalog couldn't be updated (\(describe(error))). The files were put back — nothing was renamed.")
        }
    }

    /// Undoes the most recent batch: refuses up front if the catalog no longer
    /// matches the log; otherwise moves the files back, then reverts the rows
    /// and deletes the log. Returns how many photos were restored.
    static func undoLast(
        database: CatalogDatabase,
        move: RenameEngine.MoveFunction = RenameEngine.exclusiveMove,
        afterFilesMoved: () async throws -> Void = {},
        expectedBatchID: Int64? = nil
    ) async throws -> Int {
        guard let log = try await database.lastRenameLog() else { throw RenameCatalogError.noLoggedRename }
        // The caller checked (Editor, folder access) against ONE batch; never undo a different, newer one.
        if let expectedBatchID, log.batchID != expectedBatchID {
            throw Failure(message: "The rename history changed — nothing was undone. Try Undo Rename again.")
        }
        try await database.validateUndo(of: log)
        let inverse = log.moves.map(\.inverse)
        let prepared: RenameEngine.Prepared
        do {
            prepared = try RenameEngine.prepare(inverse)
        } catch {
            throw Failure(message: "Couldn't undo the rename: \(describe(error))")
        }
        try await journal(prepared, direction: .undo, undoOfBatchID: log.batchID, database: database)
        do {
            try RenameEngine.execute(prepared, move: move)
        } catch let failure as RenameEngine.Failure {
            if !failure.leftFilesBehind { try? await database.discardPendingRename(token: prepared.token) }
            throw Failure(message: "Couldn't undo the rename: \(describe(failure))")
        }
        do {
            // `afterFilesMoved` is a test seam: it runs between the two halves so a test can make the
            // catalog step fail AFTER the files have really moved back.
            try await afterFilesMoved()
            try await database.revertRenameBatch(log, pendingToken: prepared.token)
            return log.moves.count
        } catch {
            try await rollBackFiles(inverse, original: error, move: move, catalogListsNewNames: true, database: database, replacing: prepared.token)
            throw Failure(message: "The catalog couldn't be updated (\(describe(error))). The files were put back under their new names, so the rename is still applied and can be undone again.")
        }
    }

    /// Writes the write-ahead journal. If that fails nothing has moved, so the whole rename is refused.
    private static func journal(
        _ prepared: RenameEngine.Prepared, direction: PendingRenameDirection, undoOfBatchID: Int64?, database: CatalogDatabase
    ) async throws {
        do {
            try await database.beginPendingRename(
                token: prepared.token, direction: direction, undoOfBatchID: undoOfBatchID, moves: prepared.moves, files: prepared.files)
        } catch {
            throw Failure(message: "Couldn't record the rename in the catalog (\(describe(error))). Nothing was renamed.")
        }
    }

    /// Re-applies the inverse of `moves` to put every file back; if that too
    /// fails, throws a message that says exactly what state things are in.
    /// `catalogListsNewNames` says which way round the catalog is: after a failed
    /// APPLY it still lists the OLD names (files are stuck under the new ones); after
    /// a failed UNDO it still lists the NEW names (files are stuck under the old ones).
    private static func rollBackFiles(
        _ moves: [RenameMove], original: Error, move: RenameEngine.MoveFunction, catalogListsNewNames: Bool,
        database: CatalogDatabase, replacing token: String
    ) async throws {
        let state = catalogListsNewNames
            ? "The catalog still lists the NEW names, but the files are back under their OLD names"
            : "The catalog still lists the OLD names, but the files are under their NEW names"
        var unjournaledTemps: [URL] = []
        do {
            // The rollback is itself journalled (replacing the batch it undoes, atomically): a crash during it is reconciled at launch.
            // If it cannot be journalled the original batch's row stays and describes the files' state just as well.
            let inverse = moves.map(\.inverse)
            let prepared = try RenameEngine.prepare(inverse)
            let journalled = (try? await database.beginPendingRename(
                token: prepared.token, direction: .rollback, moves: inverse, files: prepared.files, replacingToken: token)) != nil
            let leftover = journalled ? prepared.token : token
            // Not journalled: the original batch's row does not know this rollback's hidden names, so keep them for the message.
            if !journalled { unjournaledTemps = prepared.files.map { URL(fileURLWithPath: $0.temp) } }
            do {
                try RenameEngine.execute(prepared, move: move)
            } catch let failure as RenameEngine.Failure {
                // A rollback whose own undo succeeded left every file where it stood (nothing is half-moved): drop its row at once, or the
                // next launch would move files again under a user who has already re-linked the photos by hand.
                if !failure.leftFilesBehind { try? await database.discardPendingRename(token: leftover) }
                throw failure
            }
            try? await database.discardPendingRename(token: leftover)
        } catch {
            let hiddenLeft = unjournaledTemps.filter { RenameEngine.itemExists($0) }.map(\.path)
            let hiddenNote = hiddenLeft.isEmpty ? "" : " Files left under hidden names: \(hiddenLeft.prefix(10).joined(separator: ", "))\(hiddenLeft.count > 10 ? " and \(hiddenLeft.count - 10) more" : "")."
            throw Failure(message: "The catalog couldn't be updated (\(describe(original))) AND the files couldn't be put back (\(describe(error))). \(state), so use Locate… to re-link any photo shown as missing. If files carry hidden names starting with \".photoapp-rename-\", restarting the app will try to sort them out.\(hiddenNote)")
        }
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}

import SwiftUI

/// "Repair Catalog": what the check found, then the ways out in order of safety (restore a backup, quick repair, recover what is readable,
/// start over by hand). The model (`CatalogRepairModel`) does every operation off the main actor on scratch copies; nothing replaces the
/// catalog until the next launch.
struct CatalogRepairSheetView: View {
    @ObservedObject var model: CatalogRepairModel
    @State private var listHeight = SheetFitting.scrollHeight(preferred: 380, windowHeight: SheetFitting.parentWindowHeight, minimum: 120, chrome: 260)

    var body: some View {
        SheetScaffold(title: "Repair Catalog", size: .medium, status: model.status, actions: actions,
                      onDismiss: { model.cancelOrBack() }, onPrimary: primary) {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    stepBody
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: listHeight)
        }
        .interactiveDismissDisabled(model.isWorking)
    }

    // MARK: Footer

    private var actions: SheetActions {
        switch model.step {
        case .choosing: return .done(returnKey: false)
        case .working: return .commit(verb: "Working\u{2026}", enabled: false, primaryIsDefault: false, cancelEnabled: true)
        case .confirmingRestore: return .commit(verb: "Restore on Next Launch", primaryIsDefault: false)
        case .reviewingSalvage: return .commit(verb: "Use Recovered Catalog", primaryIsDefault: false)
        case .pendingConflict: return .commit(verb: "Discard Earlier Restore and Continue", primaryIsDefault: false)
        case .staged: return .doneAndApply(verb: "Quit Now")
        }
    }

    private func primary() {
        switch model.step {
        case .confirmingRestore: model.confirmRestore()
        case .reviewingSalvage: model.confirmSalvage()
        case .pendingConflict: model.discardEarlierRestoreAndContinue()
        case .staged: model.quitNow()
        case .choosing, .working: break
        }
    }

    // MARK: Body by step

    @ViewBuilder
    private var stepBody: some View {
        switch model.step {
        case .choosing: choosingBody
        case .working(let operation): workingBody(operation)
        case .confirmingRestore(let entry): restoreConfirmBody(entry)
        case .reviewingSalvage(let review): salvageReviewBody(review)
        case .pendingConflict: conflictBody
        case .staged(let text): stagedBody(text)
        }
    }

    private var choosingBody: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            findingBlock
            Text("Your photos and the edits stored next to them are never changed by anything here. A repair is built in a copy and only takes "
                 + "effect the next time you open \(AppInfo.name); your current catalog file is kept.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            ForEach(model.options, id: \.self) { option in optionBlock(option) }
        }
    }

    @ViewBuilder
    private var findingBlock: some View {
        switch model.finding {
        case nil:
            Text("Checking the catalog\u{2026}").foregroundStyle(Theme.textSecondary)
        case .healthy?:
            Text(CatalogHealthMessages.healthyFinding).foregroundStyle(Theme.textSecondary)
        case .couldNotCheck(let reason)?:
            Text(CatalogHealthMessages.couldNotCheck(reason: reason)).foregroundStyle(Theme.warning)
        case .damaged(let messages, let kind)?:
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(CatalogHealthMessages.finding(kind: kind)).fixedSize(horizontal: false, vertical: true)
                Text("What the check said:").font(.caption).foregroundStyle(Theme.textSecondary)
                ForEach(Array(messages.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                }
            }
        }
    }

    private func optionBlock(_ option: CatalogRepairOption) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(option.title).font(.headline)
            switch option {
            case .restoreBackup:
                Text(CatalogRepairRules.consequence(of: .restoreBackup)).font(.caption).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(model.backups) { entry in backupRow(entry) }
            case .quickRepair:
                Text(CatalogRepairRules.consequence(of: .quickRepair)).font(.caption).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Quick Repair") { model.startQuickRepair() }.buttonStyle(.flat)
            case .salvage:
                Text(CatalogRepairRules.consequence(of: .salvage)).font(.caption).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Recover What Is Readable\u{2026}") { model.startSalvage() }.buttonStyle(.flat)
            case .freshStart:
                Text(CatalogRepairRules.consequence(of: .freshStart)).font(.caption).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Show Damaged Catalog in Finder") { model.showDamagedCatalogInFinder() }.buttonStyle(.flat)
            }
        }
    }

    private func backupRow(_ entry: CatalogRepairModel.BackupEntry) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: Theme.Space.px1) {
                Text(entry.date.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? entry.url.lastPathComponent)
                Text("\(CatalogRepairRules.kindName(entry.kind)) \u{00B7} \(CatalogBackupModel.photos(entry.photoCount))")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button("Restore\u{2026}") { model.chooseBackup(entry) }.buttonStyle(.flat)
        }
    }

    private func workingBody(_ operation: CatalogRepairModel.Operation) -> some View {
        HStack(spacing: Theme.Space.s) {
            ProgressView().controlSize(.small)
            Text(Self.workingText(operation)).foregroundStyle(Theme.textSecondary)
        }
    }

    static func workingText(_ operation: CatalogRepairModel.Operation) -> String {
        switch operation {
        case .checking: return "Checking the catalog\u{2026}"
        case .quickRepair: return "Repairing a copy of the catalog\u{2026}"
        case .salvage: return "Recovering what can be read\u{2026}"
        case .staging: return "Preparing it for the next launch\u{2026}"
        }
    }

    private func restoreConfirmBody(_ entry: CatalogRepairModel.BackupEntry) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text("Restore the catalog from this backup?").font(.headline)
            Text("\(CatalogBackupModel.photos(entry.photoCount)), \(CatalogRepairRules.kindName(entry.kind).lowercased()) backup"
                 + (entry.date.map { " from \(DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short))" } ?? "") + ".")
            Text(CatalogRepairRules.consequence(of: .restoreBackup, backupDate: entry.date))
                .font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if entry.needsMigration {
                Text("This backup is from an older version; it is updated when it opens.").font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Text("The restore finishes the next time \(AppInfo.name) starts.").font(.caption).foregroundStyle(Theme.textSecondary)
        }
    }

    private func salvageReviewBody(_ review: CatalogRepairModel.SalvageReview) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text("Recovered \(CatalogBackupModel.photos(review.report.photoCount))").font(.headline)
            Text(review.report.summaryText).fixedSize(horizontal: false, vertical: true)
            Text(CatalogRepairRules.salvageCompareNote).font(.caption).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            if !review.report.userAuthoredSummary.isEmpty {
                Text("Your own data").font(.subheadline)
                ForEach(review.report.userAuthoredSummary, id: \.self) { line in
                    Text(line).font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            Text("Tables").font(.subheadline)
            ForEach(review.report.perTable.filter { $0.status != .notInSource }, id: \.name) { table in
                HStack(alignment: .firstTextBaseline) {
                    Text(SalvageReport.displayName(of: table.name))
                    Spacer()
                    Text(Self.tableText(table)).foregroundStyle(Theme.textSecondary).monospacedDigit()
                }
                .font(.caption)
            }
            if !review.report.notes.isEmpty {
                Text("Notes").font(.subheadline)
                ForEach(review.report.notes, id: \.self) { note in
                    Text(note).font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Nothing has been changed yet. Choose Use Recovered Catalog to stage it for the next launch, or Cancel to throw it away.")
                .font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    static func tableText(_ table: SalvageTableReport) -> String {
        switch table.status {
        case .full: return "\(table.kept) recovered"
        case .partial: return table.lost.map { "\(table.kept) recovered, \($0) lost" } ?? "\(table.kept) recovered, rest unknown"
        case .unreadable: return "unreadable"
        case .notInSource: return "not in the damaged file"
        }
    }

    private var conflictBody: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text("A restore is already waiting").font(.headline)
            Text("An earlier catalog restore is staged and will be applied the next time \(AppInfo.name) starts. Staging this one would replace it. "
                 + "Choose Cancel to keep the earlier restore, or discard it and use this one instead.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func stagedBody(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Label("Ready for the next launch", systemImage: "checkmark.circle").font(.headline)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Presents the Repair Catalog sheet for a request (`catalog.repairRequested`: the File menu, the health alert's Repair… button, the
/// open-failed view) and relays its result. Bundled inside `LibraryToolSheetsModifier`, which is applied whether or not the catalog opened,
/// so the sheet is reachable with `catalog.database == nil`.
struct CatalogRepairDialogModifier: ViewModifier {
    @ObservedObject var catalog: CatalogModel
    @ObservedObject var model: CatalogRepairModel
    let blocked: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: catalog.repairRequested, initial: true) { _, requested in
                guard requested else { return }
                catalog.repairRequested = false
                if blocked {
                    catalog.post(.error(CatalogRepairModel.feedbackTitle, "Close the open sheet first, then try again."))
                } else {
                    model.begin(initial: catalog.knownDamagedResult, thorough: catalog.catalogHealth == .suspected, catalog: catalog)
                }
            }
            .sheet(isPresented: Binding(get: { model.isPresented }, set: { if !$0 { model.close() } })) {
                CatalogRepairSheetView(model: model)
            }
            .relayFeedback($model.feedback, to: catalog.post)
    }
}

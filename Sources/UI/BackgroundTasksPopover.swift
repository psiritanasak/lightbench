import SwiftUI

/// The small button in the Library's bottom bar that opens the Background Tasks popover. Shown only while something runs or is held (or the
/// popover was asked for from the Library menu, so it has something to anchor to). It observes the `BackgroundWorkCenter` and the two sheet-scan
/// models, never `ContentView`.
struct BackgroundTasksButton: View {
    @ObservedObject var center: BackgroundWorkCenter
    @ObservedObject var faces: FacesModel
    @ObservedObject var duplicates: DuplicatesModel
    let catalog: CatalogModel

    private var rows: [BackgroundJobSnapshot] {
        center.jobs + BackgroundWorkCenter.sheetScanRows(faces: faces, duplicates: duplicates)
    }

    private var isHeld: Bool {
        center.jobs.contains { if case .running = $0.state { return false } else { return true } } || center.userPausedAll
    }

    var body: some View {
        if !rows.isEmpty || center.popoverPresented || center.userPausedAll {
            Button { center.popoverPresented.toggle() } label: {
                Image(systemName: isHeld ? "pause.circle" : "arrow.triangle.2.circlepath")
            }
            .buttonStyle(FlatButtonStyle(isOn: center.popoverPresented))
            .help(isHeld ? "Background tasks (some are paused)" : "Background tasks")
            .accessibilityLabel(isHeld ? "Background tasks, some paused" : "Background tasks running")
            .popover(isPresented: $center.popoverPresented, arrowEdge: .top) {
                BackgroundTasksPopover(center: center, faces: faces, duplicates: duplicates, catalog: catalog)
            }
        }
    }
}

/// The popover: one row per running or held job (state, progress, Pause / Resume / Stop where the job supports it), a "Pause all background
/// work" switch, and a note when the policy is holding work.
struct BackgroundTasksPopover: View {
    @ObservedObject var center: BackgroundWorkCenter
    @ObservedObject var faces: FacesModel
    @ObservedObject var duplicates: DuplicatesModel
    let catalog: CatalogModel

    private var rows: [BackgroundJobSnapshot] {
        center.jobs + BackgroundWorkCenter.sheetScanRows(faces: faces, duplicates: duplicates)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text("Background Tasks").font(.headline)
            if rows.isEmpty {
                Text("Nothing is running in the background.")
                    .font(.callout)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                ForEach(rows) { row in
                    jobRow(row)
                }
            }
            Divider()
            Toggle("Pause all background work", isOn: Binding(get: { center.userPausedAll }, set: { center.setUserPausedAll($0) }))
                .help("Holds Smart Previews built after an import and the camera-data scan until you turn this off or quit the app.")
            if let note = holdNote {
                Text(note)
                    .font(Theme.Font.body())
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Theme.Space.l)
        .frame(width: Theme.Metrics.backgroundPopoverWidth)
        .onAppear { center.refresh() }
    }

    /// Why automatic work is held, in a sentence (nil when nothing is held).
    private var holdNote: String? {
        switch center.holdReason(for: .smartPreviews) {
        case .userPausedAll: return "Automatic work is paused until you turn this off or quit the app. Work you started yourself keeps running."
        case .lowPowerMode: return "Automatic work is held while Low Power Mode is on. It continues by itself afterwards."
        case .hot: return "Automatic work is held while the Mac is hot. It continues by itself when it cools down."
        case nil: return nil
        }
    }

    private func jobRow(_ row: BackgroundJobSnapshot) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.s) {
                VStack(alignment: .leading, spacing: Theme.Space.px2) {
                    Text(row.kind.title).font(.callout)
                    Text(row.stateText)
                        .font(Theme.Font.body())
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: Theme.Space.s)
                if row.canPause {
                    Button("Pause") { catalog.pauseSmartPreviews() }
                        .buttonStyle(FlatButtonStyle(compact: true))
                }
                if row.canResume {
                    Button("Resume") { catalog.resumeSmartPreviews() }
                        .buttonStyle(FlatButtonStyle(compact: true))
                }
                if row.canStop {
                    Button("Stop") { stop(row.kind) }
                        .buttonStyle(FlatButtonStyle(compact: true))
                }
            }
            if let fraction = row.progressFraction {
                ProgressView(value: fraction).progressViewStyle(.linear)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(row.kind.title), \(row.stateText)")
    }

    private func stop(_ kind: BackgroundJobKind) {
        switch kind {
        case .smartPreviews: catalog.cancelSmartPreviews()
        case .faceScan: faces.cancel()
        case .duplicateScan: duplicates.cancel()
        case .metadataScan: break
        }
    }
}

import SwiftUI

/// The Tether… sheet, the activity-strip row of a running session and its results (relayed to the window's feedback). Bundled inside
/// `LibraryToolSheetsModifier`. The Library menu only REQUESTS through `catalog.tetherRequested`; a request made while another sheet is up is
/// dropped (`blocked`). Closing the sheet does not stop a session: it keeps running (the activity strip has Stop) until it is stopped.
struct TetherDialogModifier: ViewModifier {
    @ObservedObject var catalog: CatalogModel
    @ObservedObject var model: TetherModel
    let providers: RenameProviders
    let openPhoto: (URL) -> Bool
    let blocked: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: catalog.tetherRequested) { _, requested in
                guard requested else { return }
                catalog.tetherRequested = false
                guard !blocked else { return }
                model.present(catalog: catalog)
            }
            .sheet(isPresented: Binding(get: { model.isPresenting }, set: { if !$0 { model.dismiss() } })) {
                TetherSheetView(model: model, providers: providers, catalog: catalog)
            }
            .relayFeedback($model.feedback, to: catalog.post)
            .onChange(of: model.activityItem, initial: true) { _, item in catalog.activity.set(.tether, item) }
            .onAppear { model.openPhoto = openPhoto }
            .onDisappear { catalog.activity.set(.tether, nil) }
    }
}

/// Where photos come from, where they go, how they are named, and what happens to the newest one. A running session shows its status and a Stop
/// button; the options are locked while it runs.
struct TetherSheetView: View {
    @ObservedObject var model: TetherModel
    let providers: RenameProviders
    @ObservedObject var catalog: CatalogModel

    var body: some View {
        SheetScaffold(
            title: "Tether",
            size: .medium,
            status: model.sheetError.map { SheetStatus(text: $0, tone: .error) } ?? SheetStatus(text: model.statusLine, tone: .info),
            // Running: [Done] closes the sheet and the session keeps going; [Stop Tethering] ends it. Not running: [Cancel] [Start Tethering].
            actions: model.isRunning ? .doneAndApply(verb: "Stop Tethering") : .commit(verb: "Start Tethering", enabled: model.canStart),
            onDismiss: { model.dismiss() },
            onPrimary: { model.isRunning ? model.stop() : model.start(providers: providers, catalog: catalog) },
            content: { bodyContent }
        )
    }

    private var bodyContent: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text("New photos are copied into the destination folder, checked, added to the Library and shown here as they arrive. The camera and the watched folder are only read: nothing is ever deleted from them.")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text("From").frame(width: 70, alignment: .leading)
                Picker("", selection: $model.options.source) {
                    ForEach(TetherOptions.SourceKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .disabled(model.isRunning)
            }

            if model.options.source == .folder {
                folderRow(label: "Watch", path: model.sourceFolder?.path, placeholder: "No folder chosen") { model.chooseSourceFolder() }
            } else {
                Text("Connect the camera by USB in its PC / PTP mode and quit other apps that use it (Photos, Image Capture). Camera tethering has not been tested with a real camera.")
                    .font(.caption2)
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            folderRow(label: "Save to", path: model.destination?.path, placeholder: "No folder chosen") { model.chooseDestination() }

            HStack {
                Text("Folders").frame(width: 70, alignment: .leading)
                Picker("", selection: $model.options.subfolders) {
                    ForEach(ImportCopyOptions.Subfolders.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .disabled(model.isRunning)
            }

            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                HStack {
                    Text("Name").frame(width: 70, alignment: .leading)
                    TextField("{name}", text: $model.options.renameTemplate)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .disabled(model.isRunning)
                }
                if let error = model.templateError {
                    Text(error.errorDescription ?? "Invalid template").font(.caption).foregroundStyle(Theme.error)
                } else {
                    Text("Tokens: {name} {seq} {seq:4} {date} {datetime} — the file extension is kept. A RAW and its JPEG share one {seq}.")
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                }
            }

            HStack {
                Text("Newest").frame(width: 70, alignment: .leading)
                Picker("", selection: $model.options.newest) {
                    ForEach(TetherOptions.Newest.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: Theme.Space.px2) {
                ForEach(Array(model.previewLines().enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private func folderRow(label: String, path: String?, placeholder: String, choose: @escaping () -> Void) -> some View {
        HStack {
            Text(label).frame(width: 70, alignment: .leading)
            Text(path ?? placeholder)
                .foregroundStyle(path == nil ? Theme.textTertiary : Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("Choose…", action: choose).buttonStyle(.flat).disabled(model.isRunning)
        }
    }
}

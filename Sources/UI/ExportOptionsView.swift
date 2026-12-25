import SwiftUI
import UniformTypeIdentifiers

/// The format/quality/resize options sheet for batch export — the first
/// `.sheet` in this app (a standard SwiftUI pattern, not the same class
/// of risk as `ContentView`'s earlier chained-`.alert` type-checker
/// issue, which was about one long expression, not sheets). Confirming
/// here hands control back to `ExportModel.runExport(photos:)` via
/// `onExport`, which is what actually prompts for a destination folder.
struct ExportOptionsView: View {
    @ObservedObject var exportModel: ExportModel
    @Environment(\.dismiss) private var dismiss
    let photoCount: Int
    /// The first photo of the batch, used only for the file-name preview.
    var previewPhoto: Photo?
    let onExport: () -> Void

    @State private var useCustomResize = false
    @State private var maxLongEdgeText = "2048"
    /// Read once (off the main thread) when the sheet appears — never per keystroke.
    @State private var previewCaptureDate: Date?
    @State private var logoImporterShown = false
    /// The chosen logo's picture for the thumbnail, nil when none/unreadable. Refreshed when the sheet appears and when the choice changes.
    @State private var logoThumbnail: CGImage?
    /// Why the enabled watermark would draw nothing (nil when it will be drawn), refreshed with the thumbnail.
    @State private var watermarkProblem: String?
    @State private var logoImportError: String?
    @State private var logoImportBusy = false
    /// The typed maximum size in KB (seeded from the stored limit; the setting is only written for a valid number).
    @State private var sizeLimitText = "500"
    @FocusState private var sizeLimitFocused: Bool
    /// The inline preset-name row (not a nested sheet or alert): nil when closed.
    private enum PresetNaming: Equatable { case saving, renaming(UUID) }
    @State private var presetNaming: PresetNaming?
    @State private var presetNameText = ""
    @State private var presetMessage: String?
    /// The existing preset a refused duplicate name points at, offered for replacing.
    @State private var presetReplaceID: UUID?
    @FocusState private var presetNameFocused: Bool
    /// The preset an "Update Preset" choice is waiting to replace with the current settings (asks first; nil when no question is open).
    @State private var presetUpdateID: UUID?

    /// What the keyword toggle does and does NOT control. The toggle only adds the keywords typed in the Library; keywords
    /// the original file already carries (e.g. written by another app) follow the Metadata setting, not this toggle.
    private var keywordCaption: String {
        switch exportModel.settings.metadata {
        case .none:
            return "Not available with No metadata — no keywords are written."
        case .all:
            return "Adds the keywords you gave this photo in the Library. Keywords already inside the original file are kept either way."
        case .withoutLocation:
            return "Adds the keywords you gave this photo in the Library. Keywords already inside the original file are kept either way, and neither kind is filtered by \"All except location\" — a keyword that names a place is included."
        }
    }

    /// What the info toggle controls. Off by default: a caption can be private, so it is only written when asked for.
    private var infoCaption: String {
        switch exportModel.settings.metadata {
        case .none:
            return "Not available with No metadata — nothing is written."
        case .all, .withoutLocation:
            return "Writes the title, caption, creator and copyright you entered in the Library over the same fields in the file. Fields you left empty keep whatever the original file had. Off unless you switch it on."
        }
    }

    private var preview: ExportNamePreview? {
        ExportNamePreview.evaluate(
            template: exportModel.settings.namingTemplate, photo: previewPhoto,
            format: exportModel.settings.format, captureDate: previewCaptureDate, kind: exportModel.settings.kind
        )
    }

    /// False in Original mode: the rendering controls do nothing there and are shown disabled.
    private var renderControlsEnabled: Bool { ExportSheetRules.renderControlsEnabled(kind: exportModel.settings.kind) }

    /// Thumbnail + Choose/Remove. Picking uses `.fileImporter` (attached to the watermark section in `form`, which is
    /// always present), never an `NSOpenPanel` opened from here (see the note at the Export button about panels and
    /// sheet dismissal).
    private var logoRow: some View {
        HStack(spacing: Theme.Space.px10) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.s).fill(Theme.raised)
                if let logoThumbnail {
                    Image(decorative: logoThumbnail, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .padding(Theme.Space.px3)
                }
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
            Button(exportModel.settings.watermark.logoID == nil ? "Choose Logo…" : "Change Logo…") { logoImporterShown = true }
                .buttonStyle(.flat)
                .disabled(logoImportBusy)
            if exportModel.settings.watermark.logoID != nil {
                Button("Remove") {
                    exportModel.settings.watermark.logoID = nil
                    logoImportError = nil
                    refreshLogoState()
                }
                .buttonStyle(.flat)
                .disabled(logoImportBusy)
            }
            if logoImportBusy { ProgressView().controlSize(.small) }
        }
    }

    /// One decode of the stored logo feeds both the thumbnail and the "why is nothing drawn" message.
    private func refreshLogoState() {
        let watermark = exportModel.settings.watermark
        // The logo file is only opened in Image mode with the watermark on, so typing in Text mode never touches the disk.
        let image = (watermark.isEnabled && watermark.kind == .image)
            ? watermark.logoID.flatMap { WatermarkLogoStore.shared.loadImage(id: $0) } : nil
        logoThumbnail = image
        watermarkProblem = watermark.inactiveReason(logoLoads: { _ in image != nil })
    }

    /// Decoding and re-encoding the picture runs off the main thread; a second pick is blocked meanwhile.
    private func importLogo(_ result: Result<URL, Error>) {
        guard !logoImportBusy else { return }
        switch result {
        case .failure:
            logoImportError = "The logo could not be opened."
            refreshLogoState()
        case .success(let url):
            logoImportBusy = true
            Task {
                let outcome: Result<String, Error> = await Task.detached {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return Result { try WatermarkLogoStore.shared.importLogo(from: url) }
                }.value
                switch outcome {
                case .success(let id):
                    exportModel.settings.watermark.logoID = id
                    logoImportError = nil
                case .failure(let error):
                    logoImportError = (error as? LocalizedError)?.errorDescription ?? "The logo could not be used."
                }
                logoImportBusy = false
                refreshLogoState()
            }
        }
    }

    /// A small section label: the options are grouped File / Image / Metadata / Watermark.
    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(.caption).textCase(.uppercase).foregroundStyle(Theme.textSecondary).padding(.top, Theme.Space.xs)
    }

    /// The options only (title and footer belong to `SheetScaffold`).
    private var options: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            sectionHeader("File")
            presetRow
            Picker("Output", selection: $exportModel.settings.kind) {
                ForEach(ExportKind.allCases) { kind in
                    Text(kind.label).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Export rendered photos or original files")
            if !renderControlsEnabled {
                Text(ExportSheetRules.originalNotice)
                    .font(.caption)
                    .foregroundStyle(Theme.warning)
            }

            Picker("Format", selection: $exportModel.settings.format) {
                ForEach(ExportFormat.availableCases) { format in
                    Text(format.label).tag(format)
                }
            }
            .disabled(!renderControlsEnabled)

            let dynamicRangeOptions = ExportSheetRules.dynamicRangeOptions(exportModel.settings, hdrWritable: HDRExportSupport.isWritable, gainMapWritable: { GainMapSupport.knownAnswer(for: $0) ?? false }, gainMapProbeAnswered: exportModel.gainMapProbeApplied)
            if dynamicRangeOptions.count > 1 {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Picker("Dynamic range", selection: Binding(
                        get: { dynamicRangeOptions.contains(exportModel.settings.dynamicRange) ? exportModel.settings.dynamicRange : .sdr },
                        set: { exportModel.settings.dynamicRange = $0 }
                    )) {
                        ForEach(dynamicRangeOptions) { range in
                            Text(range.label).tag(range)
                        }
                    }
                    .accessibilityLabel("Dynamic range")
                    .accessibilityHint(exportModel.settings.usesGainMap ? ExportSheetRules.gainMapNotice : exportModel.settings.usesHDR ? ExportSheetRules.hdrNotice : "")
                    if exportModel.settings.usesGainMap {
                        Text(ExportSheetRules.gainMapNotice)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if exportModel.settings.usesHDR {
                        Text(ExportSheetRules.hdrNotice)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    let ceilingOptions = ExportSheetRules.hdrCeilingOptions(exportModel.settings)
                    if !ceilingOptions.isEmpty {
                        Picker("HDR ceiling", selection: Binding(
                            get: { ExportDynamicRange.snappedCeilingStops(exportModel.settings.hdrCeilingStops, for: exportModel.settings.dynamicRange) },
                            set: { exportModel.settings.hdrCeilingStops = $0 }
                        )) {
                            ForEach(ceilingOptions, id: \.self) { stops in
                                Text(ExportDynamicRange.ceilingLabel(stops)).tag(stops)
                            }
                        }
                        .accessibilityLabel("HDR ceiling")
                        .accessibilityHint(ExportSheetRules.hdrCeilingNote)
                        Text(ExportSheetRules.hdrCeilingNote)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .disabled(!renderControlsEnabled)
            }

            if exportModel.settings.format.isLossy {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text("Quality: \(Int(exportModel.settings.quality * 100))%")
                    ThinSlider(
                        value: Binding(get: { Double(exportModel.settings.quality) }, set: { exportModel.settings.quality = CGFloat(($0 * 100).rounded() / 100) }),
                        range: 0.1...1.0,
                        valueDescription: { "\(Int($0 * 100))%" }
                    )
                    .accessibilityLabel("\(exportModel.settings.format.label) quality")
                    .accessibilityHint(ExportSheetRules.qualityNotice(for: exportModel.settings.format) ?? "")
                    if let notice = ExportSheetRules.qualityNotice(for: exportModel.settings.format) {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .disabled(!renderControlsEnabled)
            }

            if ExportSheetRules.sizeLimitAvailable(exportModel.settings) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Toggle("Limit file size", isOn: Binding(
                        get: { exportModel.settings.maxFileSizeKB != nil },
                        set: { on in
                            exportModel.settings.maxFileSizeKB = on
                                ? ExportSettings.sanitizedFileSizeKB(Int(sizeLimitText)) ?? 500
                                : nil
                        }
                    ))
                    if exportModel.settings.maxFileSizeKB != nil {
                        HStack {
                            Text("Maximum:")
                            TextField("KB", text: $sizeLimitText)
                                .frame(width: 80)
                                .focused($sizeLimitFocused)
                                .onChange(of: sizeLimitFocused) { _, focused in
                                    // Show the value that is really used (10 is stored as 50; 0 keeps the old limit).
                                    if !focused {
                                        sizeLimitText = ExportSheetRules.effectiveSizeLimitText(typed: sizeLimitText, current: exportModel.settings.maxFileSizeKB)
                                    }
                                }
                                .accessibilityLabel("Maximum file size in kilobytes")
                                .onChange(of: sizeLimitText) { _, text in
                                    if let kb = Int(text.trimmingCharacters(in: .whitespaces)), kb > 0 {
                                        exportModel.settings.maxFileSizeKB = ExportSettings.sanitizedFileSizeKB(kb)
                                    }
                                }
                            Text("KB")
                        }
                        Text("The quality above is the highest used; it is lowered only as far as needed (smallest limit \(ExportSettings.minimumFileSizeKB) KB). A photo that cannot get small enough is written at the lowest quality and counted in the summary.")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }

            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text("File name")
                TextField("{name}", text: $exportModel.settings.namingTemplate)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                switch preview {
                case .templateError(let error):
                    Text(error.errorDescription ?? "Invalid template")
                        .font(.caption)
                        .foregroundStyle(Theme.error)
                case .photoError(let error):
                    Text("The first photo would fail: \(error.errorDescription ?? "invalid name"). Other photos may still export.")
                        .font(.caption)
                        .foregroundStyle(Theme.warning)
                case .example(let name):
                    Text("Example: \(name)")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                case .waitingForDate, nil:
                    EmptyView()
                }
                Text("Tokens: {name} {seq} {seq:4} {date} {datetime} {rating} {label} {flag}")
                    .font(.caption2)
                    .foregroundStyle(Theme.textTertiary)
            }

            sectionHeader("Image")
            if ExportSheetRules.colorSpacePickerVisible(exportModel.settings) {
                Picker("Color space", selection: $exportModel.settings.colorSpace) {
                    ForEach(ExportColorSpace.allCases) { space in
                        Text(space.label).tag(space)
                    }
                }
                .disabled(!renderControlsEnabled)
            } else {
                Text(ExportSheetRules.hdrColorSpaceNote)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }

            Picker("Sharpening", selection: $exportModel.settings.sharpening) {
                ForEach(ExportSharpening.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .disabled(!renderControlsEnabled)

            Group {
                Toggle("Resize", isOn: $useCustomResize)
                if useCustomResize {
                    HStack {
                        Text("Long edge:")
                        TextField("pixels", text: $maxLongEdgeText)
                            .frame(width: 80)
                        Text("px")
                    }
                }
            }
            .disabled(!renderControlsEnabled)

            sectionHeader("Metadata")
            if !renderControlsEnabled {
                Text(ExportSheetRules.originalMetadataLabel)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            } else {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Picker("Metadata", selection: $exportModel.settings.metadata) {
                    ForEach(ExportMetadataPolicy.allCases) { policy in
                        Text(policy.label).tag(policy)
                    }
                }
                if exportModel.settings.metadata == .all {
                    Text("Includes the location (GPS) if the photo has one.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                Toggle("Add Library keywords", isOn: $exportModel.settings.includeKeywords)
                    .disabled(exportModel.settings.metadata == .none)
                Text(keywordCaption)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                Toggle("Add Library title, caption, creator and copyright", isOn: $exportModel.settings.includeInfo)
                    .disabled(exportModel.settings.metadata == .none)
                Text(infoCaption)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            .disabled(!renderControlsEnabled)
            }

            sectionHeader("Watermark")
            VStack(alignment: .leading, spacing: Theme.Space.px6) {
                Toggle("Watermark", isOn: $exportModel.settings.watermark.isEnabled)
                if exportModel.settings.watermark.isEnabled {
                    Picker("Mark", selection: $exportModel.settings.watermark.kind) {
                        ForEach(WatermarkKind.allCases) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("Watermark type")
                    if exportModel.settings.watermark.kind == .text {
                        TextField("Text (e.g. © Your Name)", text: $exportModel.settings.watermark.text)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Watermark text")
                    } else {
                        logoRow
                    }
                    Picker("Position", selection: $exportModel.settings.watermark.position) {
                        ForEach(WatermarkPosition.allCases) { position in
                            Text(position.label).tag(position)
                        }
                    }
                    HStack {
                        Text("Size")
                        ThinSlider(value: $exportModel.settings.watermark.sizeFraction, range: ExportWatermark.sizeRange)
                            .accessibilityLabel("Watermark size")
                    }
                    HStack {
                        Text("Opacity")
                        ThinSlider(value: $exportModel.settings.watermark.opacity, range: ExportWatermark.opacityRange)
                            .accessibilityLabel("Watermark opacity")
                    }
                    if let problem = watermarkProblem {
                        Text(problem)
                            .font(.caption)
                            .foregroundStyle(Theme.warning)
                    }
                    if let error = logoImportError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(Theme.warning)
                    }
                }
            }
            .disabled(!renderControlsEnabled)
            // On the always-present watermark section (not on `logoRow`, which only exists in Image mode).
            .fileImporter(isPresented: $logoImporterShown, allowedContentTypes: [.png, .jpeg, .heic]) { result in
                importLogo(result)
            }

        }
    }

    // MARK: - Presets

    /// The Preset pop-up and, while a name is being typed, its inline row. Disabled in Original mode (a preset is a rendering recipe).
    private var presetRow: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack {
                Text("Preset")
                    .accessibilityHidden(true) // the pop-up is labelled "Export preset" itself; reading both said it twice
                Menu {
                    ForEach(exportModel.presets) { preset in
                        Button {
                            applyPreset(preset)
                        } label: {
                            if shownPreset?.id == preset.id { Label(preset.name, systemImage: "checkmark") } else { Text(preset.name) }
                        }
                    }
                    if !exportModel.presets.isEmpty { Divider() }
                    Button("Save Current Settings as Preset…") { beginPresetNaming(.saving) }
                    if shownPreset == nil, !exportModel.presets.isEmpty {
                        // Only while the sheet is Custom (when it matches a preset there is nothing to update). It asks before replacing.
                        Menu("Update Preset") {
                            ForEach(exportModel.presets) { preset in
                                Button(preset.name) { beginPresetUpdate(preset) }
                            }
                        }
                    }
                    if let matched = shownPreset {
                        Button("Rename “\(matched.name)”…") { beginPresetNaming(.renaming(matched.id), text: matched.name) }
                        Button("Delete “\(matched.name)”", role: .destructive) { exportModel.deletePreset(id: matched.id) }
                    }
                } label: {
                    Text(shownPreset?.name ?? "Custom")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Export preset")
                // The chosen name is the VALUE: without it VoiceOver announced only the name (the visible title leaked into the label).
                .accessibilityValue(shownPreset?.name ?? "Custom")
            }
            if presetNaming != nil {
                HStack {
                    TextField("Preset name", text: $presetNameText)
                        .focused($presetNameFocused)
                        .onSubmit { commitPresetName() }
                        .onExitCommand { endPresetNaming() }
                        .onChange(of: presetNameText) { _, _ in
                            // A refusal (and the replace offer it carried) belongs to the name that was refused, not to what is typed now.
                            presetMessage = nil
                            presetReplaceID = nil
                        }
                        .accessibilityLabel("Preset name")
                    Button("Save") { commitPresetName() }.buttonStyle(.flat)
                    Button("Cancel") { endPresetNaming() }.buttonStyle(.flat)
                }
                if let message = presetMessage {
                    Text(message).font(.caption).foregroundStyle(Theme.error)
                }
                if let id = presetReplaceID {
                    Button("Replace it with the current settings") {
                        commitShownSettings()
                        exportModel.overwritePreset(id: id)
                        endPresetNaming()
                    }
                    .buttonStyle(.flat)
                }
            }
            if let target = presetUpdateTarget {
                HStack {
                    Text("Replace “\(target.name)” with the current settings?")
                    Button("Replace") {
                        commitShownSettings()
                        exportModel.overwritePreset(id: target.id)
                        presetUpdateID = nil
                    }
                    .buttonStyle(.flat)
                    Button("Cancel") { presetUpdateID = nil }.buttonStyle(.flat)
                }
            }
        }
        .disabled(!renderControlsEnabled)
        // Once the sheet matches a preset the pending question is over for good (it must not pop back up when a later edit makes it Custom again).
        .onChange(of: shownPreset?.id) { _, now in if now != nil { presetUpdateID = nil } }
    }

    /// The preset the open "Replace X?" question is about, or nil when that question is NOT showing: none open, the target was deleted, or the
    /// sheet now matches a preset (nothing left to update; replacing could make two presets identical). The row AND the Return gate both use
    /// this, so "Return does nothing" always means a row is visible.
    private var presetUpdateTarget: ExportPreset? {
        guard let id = presetUpdateID, shownPreset == nil else { return nil }
        return exportModel.presets.first { $0.id == id }
    }

    private func beginPresetUpdate(_ preset: ExportPreset) {
        endPresetNaming()
        presetUpdateID = preset.id
    }

    private func beginPresetNaming(_ mode: PresetNaming, text: String = "") {
        presetUpdateID = nil
        presetNaming = mode
        presetNameText = text
        presetMessage = nil
        presetReplaceID = nil
        presetNameFocused = true
    }

    private func endPresetNaming() {
        presetNaming = nil
        presetNameText = ""
        presetMessage = nil
        presetReplaceID = nil
    }

    private func applyPreset(_ preset: ExportPreset) {
        endPresetNaming()
        presetUpdateID = nil
        exportModel.applyPreset(preset)
        seedLocalControls()
    }

    private func commitPresetName() {
        guard let mode = presetNaming else { return }
        let verdict: ExportPresetNaming.Verdict
        switch mode {
        case .saving:
            commitShownSettings() // a saved preset holds what is on screen, including the sheet-local resize
            verdict = exportModel.savePreset(named: presetNameText)
        case .renaming(let id):
            verdict = exportModel.renamePreset(id: id, to: presetNameText)
        }
        if case .ok = verdict { endPresetNaming(); return }
        presetMessage = ExportPresetNaming.message(for: verdict)
        presetReplaceID = (verdict == .duplicate && mode == .saving) ? exportModel.preset(named: presetNameText)?.id : nil
    }

    /// Seeds the sheet-local controls (Resize toggle, long-edge text, size-limit text) from the settings — otherwise the Export button would
    /// overwrite a stored long edge with "original" from this sheet's own unseeded defaults. The ONLY place that does it: it runs when the
    /// sheet appears and after a preset is applied (a source pin keeps it that way).
    private func seedLocalControls() {
        let controls = ExportSheetRules.localControls(for: exportModel.settings)
        useCustomResize = controls.useCustomResize
        if let text = controls.longEdgeText { maxLongEdgeText = text }
        if let text = controls.sizeLimitText { sizeLimitText = text }
    }

    /// The settings as the sheet currently shows them: the model's, with the sheet-local resize applied (the toggle and the field only reach
    /// the model on Export). Presets are compared with and saved from this.
    private var shownSettings: ExportSettings {
        var shown = exportModel.settings
        shown.resize = ExportSheetRules.resize(useCustom: useCustomResize, longEdgeText: maxLongEdgeText)
        return shown
    }

    private var shownPreset: ExportPreset? { exportModel.matchingPreset(for: shownSettings) }

    /// Writes the sheet-local resize into the model, so a preset saved now holds what is on screen.
    private func commitShownSettings() { exportModel.settings = shownSettings }

    /// Writes the dialog's choices into the settings and hands over to the export. Runs from the sheet's Export button.
    private func startExport() {
        sizeLimitText = ExportSheetRules.effectiveSizeLimitText(typed: sizeLimitText, current: exportModel.settings.maxFileSizeKB)
        if exportModel.settings.maxFileSizeKB != nil {
            exportModel.settings.maxFileSizeKB = ExportSettings.sanitizedFileSizeKB(Int(sizeLimitText))
        }
        // `resized(_:option:)` also guards against a non-positive value, but clamping here too means an invalid/empty field falls back to a
        // sane default rather than a silent no-op-sized export.
        exportModel.settings.resize = ExportSheetRules.resize(useCustom: useCustomResize, longEdgeText: maxLongEdgeText)
        dismiss()
        // Deferred to the next run loop turn, AFTER the sheet has actually finished dismissing — live-tested and confirmed: calling
        // `onExport()` (which opens an `NSOpenPanel.runModal()`) synchronously right after `dismiss()` races the sheet's own
        // still-in-progress dismissal, and the resulting panel appears but doesn't respond to clicks.
        DispatchQueue.main.async { onExport() }
    }

    /// The scroll area's height when the options do not fit: 480 pt, shrunk to what the window leaves (`SheetFitting`). Read once, when the
    /// sheet is built (the window is not re-measured if it is resized while the sheet is up).
    @State private var scrollHeight = SheetFitting.scrollHeight(preferred: 480, windowHeight: SheetFitting.parentWindowHeight)

    /// The options when they fit; otherwise the same options in a scroll view, so the footer (Cancel / Export) is pinned and can never end
    /// up below the bottom of a small window (the watermark section made the sheet taller).
    var body: some View {
        SheetScaffold(
            title: ExportSheetRules.title(count: photoCount, kind: exportModel.settings.kind), size: .medium,
            // While the preset-name row is open Return belongs to its field (it saves the preset); while the "Replace X?" question is open Return must not
            // start an export behind it either. Export gets Return back when the row closes.
            actions: .commit(verb: "Export", enabled: !(photoCount == 0 || (preview?.blocksExport ?? false)), primaryIsDefault: presetNaming == nil && presetUpdateTarget == nil),
            onDismiss: { dismiss() }, onPrimary: startExport
        ) {
            ViewThatFits(in: .vertical) {
                options
                ScrollView { options }.frame(height: scrollHeight)
            }
        }
        .onChange(of: exportModel.settings.watermark.isEnabled) { _, _ in refreshLogoState() }
        .onChange(of: exportModel.settings.watermark.kind) { _, _ in refreshLogoState() }
        .onChange(of: exportModel.settings.watermark.text) { _, _ in refreshLogoState() }
        .onAppear {
            refreshLogoState()
            seedLocalControls()
        }
        .task {
            guard let photo = previewPhoto else { return }
            let url = URL(fileURLWithPath: photo.path)
            let imported = photo.importedAt
            previewCaptureDate = await Task.detached { CaptureDate.read(from: url, fallback: imported) }.value
        }
    }
}

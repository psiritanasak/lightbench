import SwiftUI
import UniformTypeIdentifiers

/// The Adjust panel's presentation-only state, grouped so `ContentView` can
/// own it as ONE `@State` and pass it down.
///
/// It must stay owned by `ContentView`, NOT by `AdjustTabView`: `editControls`
/// picks the tab body with a `switch`, so the Adjust subtree is torn down when
/// the user switches to Crop. Child-owned `@State` would therefore re-collapse
/// every section, reset the histogram mode to Luminance and the selective-
/// color band to Red on every tab round-trip. Hoisting it here keeps the
/// previous (correct) behavior, where these lived on `ContentView` directly.
///
/// The Edit tab's ten sections are ONE value, `editSections`: Light and Color are open on first run, and after that
/// the set stored in `AppPreferences.editPanelOpenSections` (written by `AdjustTabView.setSections`). The struct also
/// carries the Looks tab's section flags (`isLooksSectionExpanded`, `isStyleSectionExpanded`, `isPresetsSectionExpanded`),
/// read by `LooksTabView` (the struct keeps its Adjust-era name); Looks and Style default OPEN, Presets closed.
struct AdjustPanelState {
    /// Which Masks-detail / Crop-tab groups are open (UI only, not an `EditState` field and not an `AdjustSection`).
    /// Everything starts open: the Masks detail's Combine group only appears when another mask exists.
    var toolSections: Set<ToolSection> = ToolSection.stored()

    /// Which Edit-tab sections are open (see the type comment for the defaults and persistence).
    var editSections = AdjustSectionExpansion()

    /// Applies a new Edit-tab expansion in this ONE value; returns true when Point Color went from open to closed
    /// (the caller must then disarm the Point Color eyedropper). Clears `selectedPointColorID` only on that transition.
    mutating func applyExpansion(_ next: AdjustSectionExpansion) -> Bool {
        let closedPointColor = editSections.isOpen(.pointColor) && !next.isOpen(.pointColor)
        editSections = next
        if closedPointColor { selectedPointColorID = nil }
        return closedPointColor
    }

    /// Which Selective Color property the Targeted tool changes (presentation state, like the band selection).
    var targetedSelectiveProperty: SelectiveColorProperty = .saturation

    var selectedRetouchSpotID: UUID?

    /// The radius a plain click gives a spot placed with the Place Spots tool: the last size the user dragged out (or resized
    /// with the handle). `RetouchOverlayGeometry.newSpotRadius` clamps it.
    var retouchNewSpotRadius = RetouchOverlayGeometry.defaultNewRadius

    /// Whether the pinned header's histogram (`EditorHistogramHeader`, the only histogram) shows luminance only or luminance +
    /// per-channel RGB overlays. Presentation-only — `HistogramData` always
    /// carries all four; this just controls what `HistogramView` draws.
    /// Defaults to `.luminance` to match this histogram's original look.
    var histogramDisplayMode: HistogramDisplayMode = .luminance

    /// Which Selective Color band's Hue/Saturation/Luminance sliders are
    /// currently shown. Presentation-only, same reasoning as `selectedTab`/
    /// `selectedAspect` — `EditState` holds all 8 bands' values at once
    /// (24 flat fields), this just tracks which band's trio the panel
    /// displays right now.
    var selectedSelectiveColorBand: SelectiveColorBand = .red

    /// Phase 5 slice 2: whether the Presets section is expanded. Same
    /// reasoning as `editSections` — must survive a Crop tab
    /// round-trip.
    var isPresetsSectionExpanded = false

    /// Whether the Looks (LUT profile) grid is expanded. OPEN by default, unlike the Adjust sections: the Looks tab exists to
    /// browse these, and a collapsed grid would open to an empty-looking tab (the previews are only rendered while open).
    var isLooksSectionExpanded = true

    /// Whether the Style (preset grid + Tone/Color pad + strength) section is expanded. Open by default, same reasoning as Looks.
    var isStyleSectionExpanded = true


    /// Which mask's sliders + on-image overlay are shown.
    /// Presentation-only, exactly like `selectedSelectiveColorBand` —
    /// `EditState.masks` holds every mask at once, this only tracks which
    /// one the panel is currently editing. Stored as the mask's own
    /// `UUID`, NOT an array index: deleting an earlier mask shifts every
    /// later index, so a stored index would silently retarget a different
    /// mask. `ContentView` also reads this directly (for overlay gating
    /// and `canZoom`), so unlike the purely-internal fields above, this
    /// one is not "the panel's private business."
    var selectedMaskID: UUID?

    /// Which Depth Range mask (if any) has "Show Selection" switched on: a tint of what it selects (window and Invert, not a combine mode), drawn over the photo by `ContentView`.
    /// Presentation-only; it only draws while that mask is also the selected one.
    var depthSelectionMaskID: UUID?

    /// Which point color instance's sliders + eyedropper are shown.
    /// Presentation-only, exactly like `selectedMaskID` above — stored as
    /// the instance's own `UUID`, NOT an array index, same reasoning
    /// (deleting an earlier instance shifts every later index).
    var selectedPointColorID: UUID?

    /// Curves v2 slice 2B: which point curve control point (if any) is
    /// currently selected, driving `ToneCurveEditorView`'s detail readout
    /// and the "Delete Point" button. A plain `Int`, NOT an id — points
    /// carry no id at all (see `EditState.toneCurvePoints`'s own doc
    /// comment for why), so every read of this must go through
    /// `ToneCurveEditing.validated(_:in:)` rather than trust it directly:
    /// Undo/Redo/Revert/a preset apply can all shrink the array underneath
    /// a stale index. Curves v2 slice 3 adds one more such reason: this
    /// index is only meaningful relative to `selectedToneCurveChannel`'s
    /// OWN array — an index valid on Red is not meaningful applied to
    /// Blue — so `curveSection`'s channel picker explicitly resets this to
    /// `nil` on every channel change rather than leaving it to
    /// coincidentally still validate against the new array.
    var selectedToneCurvePointIndex: Int?

    /// Curves v2 slice 3: which of the four tone curves the Curve section
    /// currently shows/edits. Presentation-only, exactly like
    /// `selectedSelectiveColorBand` above — `EditState` holds all four
    /// point arrays (`toneCurvePoints`/`toneCurvePointsRed/Green/Blue`) at
    /// once; this only tracks which one the panel is currently editing.
    var selectedToneCurveChannel: ToneCurveChannel = .composite

    /// Which editor the Curve section shows: the point curve (with its channel picker) or the Parametric region curve.
    /// Presentation-only; both edits stay in `EditState` whichever is shown.
    var curveMode: CurveMode = .point

    /// Color Grading Slice B: which of the 4 wheels (3 tonal ranges + Global) the section's
    /// single shared `ColorGradingWheelView` currently shows/edits.
    /// Presentation-only, exactly like `selectedSelectiveColorBand`/
    /// `selectedToneCurveChannel` above — `EditState` holds all 3 ranges'
    /// Hue/Saturation/Luminance at once; this only tracks which one the
    /// panel is currently editing.
    var selectedColorGradingRange: ColorGradingRange = .shadow
}

/// The Editor's Adjust tab: the collapsible Light/Curve/Color/Selective Color/Point Color/Black & White/Color Grading/
/// Effects/RAW sections (Red-Eye, Retouch and Masks are their own rail tabs, served by this same view with a `scope`) and "Reset Adjustments" (sliders only — Look, Style and Presets live in
/// `LooksTabView`, with their own "Reset Look & Style"; the edit History lives in the toolbar's History popover).
struct AdjustTabView: View {
    @ObservedObject var document: ImageDocumentModel
    @Binding var panel: AdjustPanelState
    /// The Editor's single armed-interaction-mode value — owned by
    /// `ContentView` because the image pane reads it too (it gates
    /// `canZoom`, drives every tap-capture overlay, and is cleared when a
    /// different photo is loaded). Replaces 5 separate bindings (a bool
    /// each for WB/Red-Eye, a `UUID?` each for brush-painting/Color-Range-
    /// picking/Point-Color-picking) that this file's own arm/disarm sites
    /// used to keep mutually exclusive by hand — see `EditorInteractionMode`'s
    /// own doc comment for the full history (IMPROVEMENTS.md D14).
    @Binding var interactionMode: EditorInteractionMode
    /// Called when the Retouch tab's Place Spots tool is armed (`nil`) or a spot is selected from the sidebar (its id): leaves
    /// Compare and takes image-pane focus but KEEPS the current zoom/pan (unlike `onEnterPointPickingMode`, which resets both); a
    /// sidebar-picked spot that is off screen is panned into view.
    let onEnterRetouchEditing: (UUID?) -> Void
    /// Called when EITHER point-picking mode is entered. `ContentView` exits
    /// Compare and resets zoom/pan in response — passed as a callback so this
    /// view doesn't take bindings to three unrelated viewport states.
    let onEnterPointPickingMode: () -> Void

    /// Routes to the currently-selected Selective Color band's Hue field —
    /// `EditState` has 24 flat named fields (no array/dictionary, matching
    /// this codebase's established per-slider convention), so the panel
    /// needs this small dispatch to show just one band's trio at a time
    /// rather than 24 simultaneous rows.
    private func selectiveColorHueBinding(for band: SelectiveColorBand) -> Binding<Double> {
        switch band {
        case .red: return $document.editState.redHue
        case .orange: return $document.editState.orangeHue
        case .yellow: return $document.editState.yellowHue
        case .green: return $document.editState.greenHue
        case .aqua: return $document.editState.aquaHue
        case .blue: return $document.editState.blueHue
        case .purple: return $document.editState.purpleHue
        case .magenta: return $document.editState.magentaHue
        }
    }

    private func selectiveColorSaturationBinding(for band: SelectiveColorBand) -> Binding<Double> {
        switch band {
        case .red: return $document.editState.redSaturation
        case .orange: return $document.editState.orangeSaturation
        case .yellow: return $document.editState.yellowSaturation
        case .green: return $document.editState.greenSaturation
        case .aqua: return $document.editState.aquaSaturation
        case .blue: return $document.editState.blueSaturation
        case .purple: return $document.editState.purpleSaturation
        case .magenta: return $document.editState.magentaSaturation
        }
    }

    private func selectiveColorLuminanceBinding(for band: SelectiveColorBand) -> Binding<Double> {
        switch band {
        case .red: return $document.editState.redLuminance
        case .orange: return $document.editState.orangeLuminance
        case .yellow: return $document.editState.yellowLuminance
        case .green: return $document.editState.greenLuminance
        case .aqua: return $document.editState.aquaLuminance
        case .blue: return $document.editState.blueLuminance
        case .purple: return $document.editState.purpleLuminance
        case .magenta: return $document.editState.magentaLuminance
        }
    }

    /// Curves v2 slice 3: routes to whichever of the four tone-curve point
    /// arrays `channel` names — structurally identical to
    /// `selectiveColorHueBinding(for:)` above and for the same reason:
    /// `EditState` has four flat named array fields (matching this
    /// codebase's established per-field convention, not one array-of-
    /// arrays), so the panel needs this small dispatch to edit one curve
    /// at a time.
    private func toneCurvePointsBinding(for channel: ToneCurveChannel) -> Binding<[ToneCurvePoint]> {
        switch channel {
        case .composite: return $document.editState.toneCurvePoints
        case .red: return $document.editState.toneCurvePointsRed
        case .green: return $document.editState.toneCurvePointsGreen
        case .blue: return $document.editState.toneCurvePointsBlue
        }
    }

    /// Color Grading Slice B: routes to whichever of the 3 tonal ranges
    /// `range` names — structurally identical to
    /// `selectiveColorHueBinding(for:)` above and for the same reason:
    /// `EditState` has 9 flat named fields (matching this codebase's
    /// established per-field convention), so the panel needs this small
    /// dispatch to edit one range's trio at a time.
    private func colorGradingHueBinding(for range: ColorGradingRange) -> Binding<Double> {
        switch range {
        case .shadow: return $document.editState.shadowHue
        case .midtone: return $document.editState.midtoneHue
        case .highlight: return $document.editState.highlightHue
        case .global: return $document.editState.globalHue
        }
    }

    private func colorGradingSaturationBinding(for range: ColorGradingRange) -> Binding<Double> {
        switch range {
        case .shadow: return $document.editState.shadowSaturation
        case .midtone: return $document.editState.midtoneSaturation
        case .highlight: return $document.editState.highlightSaturation
        case .global: return $document.editState.globalSaturation
        }
    }

    private func colorGradingLuminanceBinding(for range: ColorGradingRange) -> Binding<Double> {
        switch range {
        case .shadow: return $document.editState.shadowLuminance
        case .midtone: return $document.editState.midtoneLuminance
        case .highlight: return $document.editState.highlightLuminance
        case .global: return $document.editState.globalLuminance
        }
    }

    /// IMPROVEMENTS.md D20: `ColorGradingWheelView` is `.accessibilityHidden`
    /// and shows Hue/Saturation only via the puck's own visual position — no
    /// numeric value anywhere, sighted or not, unlike Luminance's own
    /// `EditSliderRow` right below. This plain, always-visible `Text` is the
    /// cheapest fix that entry names: it doubles as a sighted numeric
    /// readout AND, simply by being real (non-hidden) text, a VoiceOver-
    /// readable one too — no `.accessibilityValue` plumbing needed. The
    /// wheel's own drag interaction stays pointer-only (unchanged, still
    /// deferred per that entry) — this does not add keyboard control of the
    /// puck itself.
    ///
    /// Hue: degrees, -180...180 (`EditState.shadowHue`'s own doc comment) —
    /// same convention and format (`"%+.0f°"`) the global HSL Hue slider
    /// already uses. Saturation: 0...1, a magnitude with no negative
    /// direction (unlike `hslSaturation`'s bipolar -1...1) — formatted as an
    /// UNSIGNED percentage, deliberately not the `"%+.0f%%"` this file uses
    /// for bipolar fields like Luminance right below, since a "+" on a value
    /// that can't go negative would be misleading.
    private func colorGradingWheelReadout(for range: ColorGradingRange) -> some View {
        let hue = colorGradingHueBinding(for: range).wrappedValue
        let saturation = colorGradingSaturationBinding(for: range).wrappedValue
        return Text(String(format: "H %+.0f° / S %.0f%%", hue, saturation * 100))
            .font(.caption2)
            .foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    /// Which tab this view is serving. `.adjust` is the slider sections; the other three each show ONE point tool (they were sections of
    /// the Adjust scroll before they became their own rail entries) under a plain header — no collapsing, the tab is the section.
    enum Scope { case adjust, retouch, redEye, masks }
    var scope: Scope = .adjust
    /// Whether this view's tab is still the selected one. Asynchronous results (the Vision subject mask) check it before they select
    /// anything, since the user may have switched tabs while Vision ran.
    var isTabCurrent: () -> Bool = { true }

    var body: some View {
        switch scope {
        case .adjust: adjustBody
        case .retouch: toolBody("Retouch") { retouchSection }
        case .redEye: toolBody("Red-Eye") { redEyeSection }
        case .masks: toolBody("Masks") { masksSection }
        }
    }

    private func toolBody<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .textCase(.uppercase)
            content()
        }
    }

    /// An Edit-tab section with its header's edited dot and per-section reset (one labelled undo step).
    private func section<Content: View>(
        _ section: AdjustSection, isResetEnabled: Bool = true,
        @ViewBuilder _ content: @escaping () -> Content
    ) -> some View {
        AdjustSectionContainer(
            title: section.title, isExpanded: expandedBinding(section),
            isEdited: section.isEdited(document.editState),
            onReset: { resetSection(section) },
            isResetEnabled: isResetEnabled,
            onSolo: { setSections { $0.solo(section) } },
            content: content
        )
    }

    /// The ONE path that changes which Edit-tab sections are open: one write of `panel`, then persist, then disarm.
    private func setSections(_ change: (inout AdjustSectionExpansion) -> Void) {
        var next = panel
        var sections = next.editSections
        change(&sections)
        guard sections != next.editSections else { return }
        let closedPointColor = next.applyExpansion(sections)
        panel = next
        AppPreferences.shared.editPanelOpenSections = sections.stored
        if closedPointColor { interactionMode.disarmPointColorPick() }
    }

    private func expandedBinding(_ section: AdjustSection) -> Binding<Bool> {
        Binding(
            get: { panel.editSections.isOpen(section) },
            set: { open in setSections { $0.set(section, open: open) } }
        )
    }

    /// Resets one section as one undo step, then drops UI state that pointed into what was just cleared.
    private func resetSection(_ section: AdjustSection) {
        document.resetSection(section)
        switch section {
        case .curve:
            panel.selectedToneCurvePointIndex = nil
        case .pointColor:
            panel.selectedPointColorID = nil
            interactionMode.disarmPointColorPick()
        default:
            break
        }
    }

    private var adjustBody: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text("Adjust")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .textCase(.uppercase)
            section(.light) { lightSection }
            Divider()
            section(.curve) { curveSection }
            Divider()
            section(.color) { colorSection }
            Divider()
            section(.selectiveColor) { selectiveColorSection }
            Divider()
            section(.pointColor) { pointColorSection }
            Divider()
            section(.blackAndWhite) { blackAndWhiteSection }
            Divider()
            section(.colorGrading) { colorGradingSection }
            Divider()
            section(.effects) { effectsSection }
            Divider()
            section(.calibration) { calibrationSection }
            rawSectionContainer
            Divider()
            resetAdjustmentsButton
        }
    }

    /// Tone/exposure-family controls, matching Apple Photos' own "Light"
    /// group — everything here operates on brightness/contrast/tonal
    /// range, not color. Just the rows — `AdjustSectionContainer` (see
    /// this view's `body`) supplies the section's own header
    /// (chevron, title, edited dot, reset) and disclosure chrome and its own `VStack(spacing: 14)` wrapper.
    private var lightSection: some View {
        Group {
            Button {
                document.autoTone()
            } label: {
                Label("Auto", systemImage: "wand.and.stars")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.flat)
            .disabled(document.currentImage == nil)
            .help("Automatically set Exposure, Contrast, Highlights, Shadows, Black Point and Vibrance")
            EditSliderRow(
                label: "Exposure", value: $document.editState.exposureEV,
                range: -5...5, identity: 0
            ) { String(format: "%+.2f EV", $0) }
            EditSliderRow(
                label: "Brightness", value: $document.editState.brightness,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Brilliance", value: $document.editState.brilliance,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Contrast", value: $document.editState.contrast,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Highlights", value: $document.editState.curvesHighlights,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Shadows", value: $document.editState.curvesShadows,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Whites", value: $document.editState.whites,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Black Point", value: $document.editState.blackPoint,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            Text("Levels").font(.caption).foregroundStyle(Theme.textSecondary)
                .help("The histogram at the top of the panel shows the photo before Levels")
            EditSliderRow(
                label: "Levels Black", value: $document.editState.levelsBlackPoint,
                range: 0...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Levels White", value: $document.editState.levelsWhitePoint,
                range: 0...1, identity: 1, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Levels Gamma", value: $document.editState.levelsGamma,
                range: 0.3...3.0, identity: 1.0
            ) { String(format: "%.2f", $0) }
        }
    }

    /// The shared Targeted button for `tool`.
    private func targetedButton(_ tool: TargetedTool) -> some View {
        TargetedAdjustmentButton(
            tool: tool, hasImage: document.currentImage != nil, geometryAtIdentity: document.editState.isGeometryAtIdentity,
            interactionMode: $interactionMode, onEnter: onEnterPointPickingMode)
    }

    /// Calibration: Shadows Tint plus Hue/Saturation of the red, green and blue primaries. Relative shifts of the working space's
    /// primaries (no per-camera data), neutral-preserving; see `CalibrationMath`.
    private var calibrationSection: some View {
        Group {
            Text("Shifts the red, green and blue primaries; greys stay grey.")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
            EditSliderRow(label: "Shadows Tint", value: $document.editState.calibrationShadowTint, range: -1...1, identity: 0, displayMultiplier: 100, track: SliderTrackPalette.tint) { String(format: "%+.0f", $0 * 100) }
            EditSliderRow(label: "Red Hue", value: $document.editState.calibrationRedHue, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f", $0 * 100) }
            EditSliderRow(label: "Red Saturation", value: $document.editState.calibrationRedSaturation, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f", $0 * 100) }
            EditSliderRow(label: "Green Hue", value: $document.editState.calibrationGreenHue, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f", $0 * 100) }
            EditSliderRow(label: "Green Saturation", value: $document.editState.calibrationGreenSaturation, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f", $0 * 100) }
            EditSliderRow(label: "Blue Hue", value: $document.editState.calibrationBlueHue, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f", $0 * 100) }
            EditSliderRow(label: "Blue Saturation", value: $document.editState.calibrationBlueSaturation, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f", $0 * 100) }
        }
    }

    /// Curves v2 slice 2B: the interactive point-curve editor. Its own
    /// section, separate from `lightSection`'s Shadows/Highlights/Black
    /// Point sliders — those are the PARAMETRIC layer; this is the
    /// user's free-form ADDITIVE curve on top (`EditState.toneCurvePoints`'
    /// own doc comment). A 10-slider-plus-histogram Light section is
    /// already this sidebar's longest; a ~220pt canvas alongside it would
    /// make Light unmanageably long, and every other tool here already
    /// gets its own section.
    private var curveSection: some View {
        Group {
            Text("Applies on top of the Light sliders.")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
            Picker("", selection: $panel.curveMode) {
                ForEach(CurveMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .labelsHidden()
            .accessibilityLabel("Curve mode")
            if panel.curveMode == .parametric {
                parametricCurveBody
            } else {
                pointCurveBody
            }
        }
        .onAppear {
            // Open on Parametric when that is the only kind of curve edit the photo has.
            if document.editState.hasRegionCurveEdit && !hasPointCurveEdit { panel.curveMode = .parametric }
        }
    }

    private var hasPointCurveEdit: Bool {
        let s = document.editState
        return !s.toneCurvePoints.isEmpty || !s.toneCurvePointsRed.isEmpty || !s.toneCurvePointsGreen.isEmpty || !s.toneCurvePointsBlue.isEmpty
    }

    /// Parametric mode: the region canvas with its split thumbs, then the four region amounts (Lightroom's order, top of the tone range first).
    private var parametricCurveBody: some View {
        Group {
            RegionCurveView(
                state: document.editState,
                splitLow: $document.editState.regionSplitLow,
                splitMid: $document.editState.regionSplitMid,
                splitHigh: $document.editState.regionSplitHigh,
                histogramData: document.histogramData
            )
            EditSliderRow(label: "Highlights", value: $document.editState.regionHighlights, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(label: "Lights", value: $document.editState.regionLights, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(label: "Darks", value: $document.editState.regionDarks, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(label: "Shadows", value: $document.editState.regionShadows, range: -1...1, identity: 0, displayMultiplier: 100) { String(format: "%+.0f%%", $0 * 100) }
            if hasPointCurveEdit {
                Text("A point curve is also applied (Point mode).")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
            Button("Reset Parametric") { document.resetRegionCurve() }
                .buttonStyle(FlatButtonStyle(fullWidth: true))
                .disabled(!document.editState.hasRegionCurveEdit)
        }
    }

    private var pointCurveBody: some View {
        Group {
            targetedButton(.curve)
            // Curves v2 slice 3: which of the four curves the canvas below
            // shows/edits. A segmented `Picker` (the house pattern for a
            // small fixed choice) — NOT
            // `SelectiveColorBand`'s row-of-tappable-swatch-circles pattern,
            // whose selection ring is drawn in `Color.white` (see that
            // section below): a selected white RGB swatch ringed in white
            // would be invisible, and this picker gets keyboard/VoiceOver
            // handling for free where the swatch row needed hand-written
            // accessibility traits.
            Picker("", selection: $panel.selectedToneCurveChannel) {
                ForEach(ToneCurveChannel.allCases) { channel in
                    Text(ToneCurveChannelLabels.segmentLabel(for: channel)).tag(channel)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small) // 2026-11-05: the narrower Adjust panel (300pt) must fit these pickers
            .labelsHidden()
            // An index into one channel's array is meaningless applied to
            // another's (see `selectedToneCurvePointIndex`'s own doc
            // comment) — cleared explicitly here rather than left to
            // coincidentally still validate against the new array.
            .onChange(of: panel.selectedToneCurveChannel) { _, _ in
                panel.selectedToneCurvePointIndex = nil
            }
            // Always present (blank when nothing is edited): the row appearing would move the canvas mid-drag.
            Text(ToneCurveChannelLabels.captionRowText(editedChannels: editedToneCurveChannels))
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(editedToneCurveChannels.isEmpty)
            // `.id(channel)` is LOAD-BEARING, not decoration — the same
            // reasoning as `maskDetail`'s `.id(id)` below. `ToneCurveEditorView`
            // owns view-identity-scoped `@State`
            // (`draggedPointIndex`/`dragStartLocation`/
            // `didConsumeGestureAsDiscreteAction`) and `@FocusState`, two of
            // them array indices. That file's own `dragStartLocation` doc
            // comment already acknowledges its self-heal is "not an
            // unconditional guarantee" — a dropped `onEnded` (the enclosing
            // `ScrollView` can cancel a gesture) followed by a same-pixel
            // restart keeps stale state. Today that can only misfire within
            // ONE array; without a distinct identity per channel here, it
            // could misapply an index from one channel's array to a
            // completely different one after a channel switch. Cost is
            // zero: clicking this picker already moves key focus off the
            // canvas, so nothing is lost that the switch didn't already
            // destroy. Note this resets only the view's OWN internal
            // state — `selectedToneCurvePointIndex` lives in
            // `AdjustPanelState` outside this identity and still needs the
            // explicit `.onChange` reset above; neither mechanism
            // substitutes for the other.
            ToneCurveEditorView(
                points: toneCurvePointsBinding(for: panel.selectedToneCurveChannel),
                selectedIndex: $panel.selectedToneCurvePointIndex,
                histogramData: document.histogramData,
                channel: panel.selectedToneCurveChannel
            )
            .id(panel.selectedToneCurveChannel)
            Text(curvePointReadoutText)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
            HStack(spacing: Theme.Space.s) {
                Button("Add Point") {
                    let binding = toneCurvePointsBinding(for: panel.selectedToneCurveChannel)
                    binding.wrappedValue = ToneCurveEditing.addingAtWidestGap(of: binding.wrappedValue)
                }
                .buttonStyle(FlatButtonStyle(fullWidth: true))
                .disabled(!ToneCurveEditing.canAddAtWidestGap(to: activeToneCurvePoints))
                Button("Delete Point") {
                    let binding = toneCurvePointsBinding(for: panel.selectedToneCurveChannel)
                    guard let index = ToneCurveEditing.validated(panel.selectedToneCurvePointIndex, in: binding.wrappedValue)
                    else { return }
                    binding.wrappedValue = ToneCurveEditing.removing(pointAt: index, in: binding.wrappedValue)
                    panel.selectedToneCurvePointIndex = nil
                }
                .buttonStyle(FlatButtonStyle(fullWidth: true))
                .disabled(!canDeleteSelectedCurvePoint)
            }
            .frame(maxWidth: .infinity)
            Button("Reset \(panel.selectedToneCurveChannel == .composite ? "Curve" : "\(panel.selectedToneCurveChannel.rawValue) Curve")") {
                document.resetToneCurve(panel.selectedToneCurveChannel)
                panel.selectedToneCurvePointIndex = nil
            }
            .buttonStyle(FlatButtonStyle(fullWidth: true))
            .disabled(activeToneCurvePoints.isEmpty)
        }
    }

    /// The channels whose curve is non-empty, named in the "Edited: …" caption under the picker (plain segment
    /// labels, D21: a dot in the label resized the segments). Without some indicator an edited channel other
    /// than the one shown is invisible state.
    private var editedToneCurveChannels: Set<ToneCurveChannel> {
        Set(ToneCurveChannel.allCases.filter { !toneCurvePointsBinding(for: $0).wrappedValue.isEmpty })
    }

    /// The currently-shown channel's own point array — a read-only
    /// convenience so `canDeleteSelectedCurvePoint`/`curvePointReadoutText`/
    /// the button `.disabled` checks above don't each re-derive
    /// `toneCurvePointsBinding(for:).wrappedValue` separately.
    private var activeToneCurvePoints: [ToneCurvePoint] {
        toneCurvePointsBinding(for: panel.selectedToneCurveChannel).wrappedValue
    }

    /// "Delete Point" is disabled with no selection AND for a selected
    /// endpoint (index 0 or the last index) — `ToneCurveEditing.removing`
    /// itself already refuses an endpoint, but disabling the button too
    /// means it doesn't sit there enabled and silently do nothing when
    /// pressed, the same UI-honesty reasoning `resetAdjustmentsButton`'s
    /// own disabled-state follows.
    private var canDeleteSelectedCurvePoint: Bool {
        let points = activeToneCurvePoints
        guard let index = ToneCurveEditing.validated(panel.selectedToneCurvePointIndex, in: points) else { return false }
        return index != 0 && index != points.count - 1
    }

    /// `String(format: "%.0f", ...)` doesn't trap on a non-finite value the
    /// way `Int(round(...))` does (it prints "nan"/"inf") — but a guard is
    /// added anyway, for the same reason `ToneCurveEditorView`'s own
    /// `accessibilityValueText` needs one: a hand-edited sidecar's `NaN`
    /// shouldn't read as legitimate-looking readout text either.
    private var curvePointReadoutText: String {
        let points = activeToneCurvePoints
        guard let index = ToneCurveEditing.validated(panel.selectedToneCurvePointIndex, in: points) else {
            return points.isEmpty ? "No curve" : "No point selected"
        }
        let point = points[index]
        guard point.x.isFinite, point.y.isFinite else { return "Value unavailable" }
        return String(format: "In %.0f  Out %.0f", point.x * 100, point.y * 100)
    }

    /// Color/white-balance-family controls, matching Apple Photos' own
    /// "Color" group. Just the rows — see `lightSection`'s comment.
    private var colorSection: some View {
        Group {
            EditSliderRow(
                label: "Temperature", value: $document.editState.whiteBalanceTemperature,
                range: 3500...9500, identity: 6500, track: SliderTrackPalette.temperature
            ) { String(format: "%.0fK", $0) }
            EditSliderRow(
                label: "Tint", value: $document.editState.whiteBalanceTint,
                range: -100...100, identity: 0, track: SliderTrackPalette.tint
            ) { String(format: "%+.0f", $0) }
            Button {
                // `toggle` alone already replaces whatever else was armed
                // (brush/Color-Range/Point-Color) with `.pickingWhiteBalance`
                // or `.none` — only the two SELECTIONS (a separate concern
                // from armed-mode) still need clearing by hand here.
                interactionMode.toggle(.pickingWhiteBalance)
                if interactionMode.isPickingWhiteBalance {
                    panel.selectedMaskID = nil
                    panel.selectedPointColorID = nil
                    onEnterPointPickingMode()
                }
            } label: {
                Label("Pick White Balance", systemImage: "eyedropper")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(FlatButtonStyle(isOn: interactionMode.isPickingWhiteBalance))
            .accessibilityAddTraits(interactionMode.isPickingWhiteBalance ? [.isSelected] : [])
            // A RAW photo on its Smart Preview: the picker writes decoder white balance, which needs the original.
            .disabled(document.featureReason(.rawWhiteBalanceEyedropper) != nil && !interactionMode.isPickingWhiteBalance)
            .help(document.featureReason(.rawWhiteBalanceEyedropper) ?? "")
            Button {
                document.fixColorCast()
            } label: {
                Label("Fix Color Cast", systemImage: "wand.and.rays")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.flat)
            .disabled(document.currentImage == nil)
            EditSliderRow(
                label: "Hue", value: $document.editState.hslHue,
                range: -180...180, identity: 0, track: SliderTrackPalette.hue
            ) { String(format: "%+.0f°", $0) }
            EditSliderRow(
                label: "Vibrance", value: $document.editState.vibrance,
                range: -1...1, identity: 0, displayMultiplier: 100, track: SliderTrackPalette.vibrance
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Saturation", value: $document.editState.hslSaturation,
                range: -1...1, identity: 0, displayMultiplier: 100, track: SliderTrackPalette.saturation
            ) { String(format: "%+.0f%%", $0 * 100) }
        }
    }

    private func grayMixBinding(for band: SelectiveColorBand) -> Binding<Double> {
        Binding(
            get: { document.editState[keyPath: band.grayMixKeyPath] },
            set: { document.editState[keyPath: band.grayMixKeyPath] = $0 }
        )
    }

    /// The monochrome-mode toggle plus, while it is on, the B&W Mix sliders (one per Selective Color hue band) — its own
    /// small section, matching Apple Photos giving Black & White its own panel entry. Just the rows — see `lightSection`'s comment.
    private var blackAndWhiteSection: some View {
        Group {
            EditToggleRow(label: "Black & White", value: $document.editState.blackAndWhite)
            // B&W Mix: how bright each colour becomes in the grey. Only meaningful (and only rendered) while B&W is on.
            if document.editState.blackAndWhite {
                targetedButton(.grayMix)
                ForEach(SelectiveColorBand.allCases, id: \.self) { band in
                    EditSliderRow(
                        label: band.label, value: grayMixBinding(for: band),
                        range: -1...1, identity: 0, displayMultiplier: 100
                    ) { String(format: "%+.0f%%", $0 * 100) }
                }
                // Extras: Intensity scales the colour Mix above (it does nothing while every Mix slider is 0).
                EditSliderRow(label: "Intensity", value: $document.editState.bwIntensity, range: -1...1, identity: 0, displayMultiplier: 100) {
                    String(format: "%+.0f%%", $0 * 100)
                }
                EditSliderRow(label: "Neutrals", value: $document.editState.bwNeutrals, range: -1...1, identity: 0, displayMultiplier: 100) {
                    String(format: "%+.0f%%", $0 * 100)
                }
                EditSliderRow(label: "Tone", value: $document.editState.bwTone, range: -1...1, identity: 0, displayMultiplier: 100) {
                    String(format: "%+.0f%%", $0 * 100)
                }
                EditSliderRow(label: "Grain", value: $document.editState.bwGrain, range: 0...1, identity: 0, displayMultiplier: 100) {
                    String(format: "%.0f%%", $0 * 100)
                }
            }
        }
    }

    /// Color Grading Slice B — Shadows/Midtones/Highlights/Global color
    /// wheels. Mirrors `curveSection`'s exact structure (segmented picker
    /// -> single shared editor -> per-target Reset button), the same
    /// "one control, several bindable targets" shape, for the same reason:
    /// `EditState` has 12 flat named fields (4 wheels x Hue/Saturation/
    /// Luminance), so the panel needs this dispatch to show one range's
    /// trio at a time rather than 4 simultaneous wheels (a layout that
    /// would need its own, unproven compact-wheel sizing — see the Slice B
    /// plan's own layout decision).
    private var colorGradingSection: some View {
        Group {
            Text("Applies after Black & White — a colored tint here survives forced desaturation.")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
            Picker("", selection: $panel.selectedColorGradingRange) {
                ForEach(ColorGradingRange.allCases) { range in
                    // Plain, CONSTANT text — see `colorGradingEditedRangesSummary`'s
                    // own doc comment for why the edited-indicator moved
                    // OUT of this label entirely (a live-verified failure
                    // of the previous approach, not a style preference).
                    Text(range.rawValue).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small) // 2026-11-05: the narrower Adjust panel (300pt) must fit these pickers
            .labelsHidden()
            colorGradingEditedRangesSummary
            // `.id(range)` is PRECAUTIONARY, not load-bearing today —
            // unlike `curveSection`'s own `.id(channel)`, which closes a
            // real stale-per-gesture-index hazard in `ToneCurveEditorView`.
            // `ColorGradingWheelView` holds no `@State`/`@FocusState` at
            // all (see that view's own doc comment: every `onChanged`
            // callback writes `hue`/`saturation` directly, with no
            // per-gesture index to go stale), so this `.id` is currently a
            // no-op. Kept anyway, matching `curveSection`'s established
            // "one control, several bindable targets" shape, so that if
            // this view ever grows its own view-identity-scoped state it
            // already has the safe default rather than needing this call
            // site revisited.
            ColorGradingWheelView(
                hue: colorGradingHueBinding(for: panel.selectedColorGradingRange),
                saturation: colorGradingSaturationBinding(for: panel.selectedColorGradingRange)
            )
            .id(panel.selectedColorGradingRange)
            colorGradingWheelReadout(for: panel.selectedColorGradingRange)
            EditSliderRow(
                label: "Luminance",
                value: colorGradingLuminanceBinding(for: panel.selectedColorGradingRange),
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            Button("Reset \(panel.selectedColorGradingRange.rawValue)") {
                colorGradingHueBinding(for: panel.selectedColorGradingRange).wrappedValue = 0
                colorGradingSaturationBinding(for: panel.selectedColorGradingRange).wrappedValue = 0
                colorGradingLuminanceBinding(for: panel.selectedColorGradingRange).wrappedValue = 0
            }
            .buttonStyle(FlatButtonStyle(fullWidth: true))
            .disabled(isSelectedColorGradingRangeAtIdentity)
            // Global, not per range: how much the three ranges overlap, and which end the split favours. They change nothing
            // until a Shadows/Midtones/Highlights wheel is set (the Global wheel ignores them), so they neither light the per-range "edited" caption nor belong to the per-range Reset.
            EditSliderRow(
                label: "Blending", value: $document.editState.colorGradingBlending,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Balance", value: $document.editState.colorGradingBalance,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
        }
    }

    /// Single source of truth for "is `range` at identity" — shared by the
    /// edited-ranges summary caption and the per-range Reset button's
    /// disabled state, so the two can't disagree (an earlier draft checked
    /// Saturation/Luminance for the edited indicator (then a per-segment
    /// dot) but Hue+Saturation+Luminance for Reset, which — combined with
    /// a puck that could land at a non-zero Hue with near-zero Saturation
    /// — could show Reset enabled with that range absent from the
    /// indicator, the same "invisible edited state" failure class
    /// the Curve channel picker documents being reviewer-caught for the
    /// Curve section once already). `ColorWheelGeometry.polarValue`'s
    /// center snap keeps a puck dragged back to dead-center at exactly
    /// Hue 0/Saturation 0, so this trio reads as identity exactly when the
    /// wheel visually looks centered.
    private func isColorGradingRangeAtIdentity(_ range: ColorGradingRange) -> Bool {
        colorGradingHueBinding(for: range).wrappedValue == 0
            && colorGradingSaturationBinding(for: range).wrappedValue == 0
            && colorGradingLuminanceBinding(for: range).wrappedValue == 0
    }

    /// A plain caption summarizing which Shadows/Midtones/Highlights
    /// ranges are edited, so an edited range other than the one currently
    /// shown isn't invisible state (the same failure class
    /// the Curve channel picker already documents being
    /// reviewer-caught for the Curve section once). The row is ALWAYS
    /// present (a blank line while no range is edited, hidden from
    /// accessibility then): a row that appears only after the first edit
    /// moves the wheel mid-drag and makes the puck jump.
    ///
    /// Lives OUTSIDE the `Picker`'s own segment labels — attempt 4 (see
    /// IMPROVEMENTS.md's D21 for the numbering), and this time
    /// live-verified, design for this indicator. TWO PRIOR approaches
    /// were tried and DISPROVED live, both worth recording so neither
    /// gets rediscovered:
    /// 1. A trailing `" •"` appended to a segment's own label STRING when
    ///    that range left identity. `.pickerStyle(.segmented)` is backed
    ///    by a real `NSSegmentedControl`, which auto-sizes each segment to
    ///    its own label content — the string-length change visibly
    ///    shifted every segment after the one that grew. This is the bug
    ///    that started this whole fix.
    /// 2. Keeping that dot glyph always present and varying only its
    ///    color (`.clear` vs. inherited), reasoning a constant-length
    ///    string would keep widths fixed. A user screenshot disproved
    ///    this too: `NSSegmentedControl` takes each segment's PLAIN STRING
    ///    title and ignores `Text` styling entirely when drawing it, so
    ///    the dot rendered solid on every segment regardless of color,
    ///    silently making the indicator meaningless.
    ///
    /// A per-segment dot ALIGNED under each variably-sized native segment
    /// (a third design, also considered) has no reliable way to know each
    /// segment's actual rendered width from SwiftUI (`NSSegmentedControl`
    /// auto-sizes them to their own text, so "Highlights" is wider than
    /// "Shadows") — a plain summary sentence sidesteps needing that
    /// measurement at all, at the cost of being slightly less compact.
    /// This is ordinary SwiftUI `Text`, with no AppKit control bridging
    /// segment-by-segment, so VoiceOver reads it (only the blank placeholder
    /// is hidden from accessibility) — VoiceOver reads it
    /// exactly as it reads any other `Text` in this file. Live-verified
    /// with 3 progressive user screenshots — editing Shadows, then also
    /// Midtones, then also Highlights — confirming the caption read
    /// exactly "Edited: Shadows", then "Edited: Shadows, Midtones", then
    /// "Edited: Shadows, Midtones, Highlights" at each step, in that
    /// order.
    /// The Curve channel picker had the same dot and now uses the same
    /// caption design (`ToneCurveChannelLabels`, D21).
    private var colorGradingEditedRangesSummary: some View {
        let edited = ColorGradingRange.allCases.filter { !isColorGradingRangeAtIdentity($0) }
        // Always present (blank when nothing is edited) so the wheel below never shifts when a range first changes.
        return Text(edited.isEmpty ? " " : "Edited: \(edited.map(\.rawValue).joined(separator: ", "))")
            .font(.caption2)
            .foregroundStyle(Theme.textSecondary)
            .accessibilityHidden(edited.isEmpty)
    }

    private var isSelectedColorGradingRangeAtIdentity: Bool {
        isColorGradingRangeAtIdentity(panel.selectedColorGradingRange)
    }

    /// Vignette/Texture/Clarity/Dehaze/Sharpen/Noise Reduction/Defringe
    /// Purple/Defringe Green/Grain — the "finishing" controls, matching
    /// Apple Photos' own Effects/Detail grouping. Defringe sits right after
    /// Noise Reduction, matching its own pipeline position (after Sharpen,
    /// before Grain — see `EditState.defringePurple`'s own doc comment).
    /// Grain is last, matching its pipeline position (the true final
    /// stage). Just the rows — see `lightSection`'s comment.
    private var effectsSection: some View {
        Group {
            EditSliderRow(
                label: "Vignette", value: $document.editState.vignetteStrength,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Vignette Radius", value: $document.editState.vignetteRadius,
                range: 0...1, identity: 0.5, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Vignette Softness", value: $document.editState.vignetteSoftness,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Texture", value: $document.editState.texture,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Clarity", value: $document.editState.clarity,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Dehaze", value: $document.editState.dehaze,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Sharpen", value: $document.editState.sharpness,
                range: 0...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Noise Reduction", value: $document.editState.noiseReduction,
                range: 0...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Defringe Purple", value: $document.editState.defringePurple,
                range: 0...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Defringe Green", value: $document.editState.defringeGreen,
                range: 0...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Grain", value: $document.editState.grain,
                range: 0...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
        }
    }

    /// Red-Eye: a "Fix Red-Eye" toggle button (arms the tap-to-place/tap-
    /// to-remove overlay), shared Size/Strength sliders (apply to every
    /// placed point at once — this app has no per-point sliders, matching
    /// its established scope-cut pattern), and a "Clear All" button. Just
    /// the rows — see `lightSection`'s comment.
    private var redEyeSection: some View {
        Group {
            Button {
                // Mirrors the WB button above exactly — `toggle` alone
                // already replaces whatever else was armed.
                interactionMode.toggle(.placingRedEye)
                if interactionMode.isPlacingRedEyeCorrections {
                    panel.selectedMaskID = nil
                    panel.selectedPointColorID = nil
                    onEnterPointPickingMode()
                }
            } label: {
                Label("Fix Red-Eye", systemImage: "eye.trianglebadge.exclamationmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(FlatButtonStyle(isOn: interactionMode.isPlacingRedEyeCorrections))
            .accessibilityAddTraits(interactionMode.isPlacingRedEyeCorrections ? [.isSelected] : [])
            EditSliderRow(
                label: "Red-Eye Size", value: $document.editState.redEyeSize,
                range: 0...1, identity: 0.5, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Red-Eye Strength", value: $document.editState.redEyeStrength,
                range: 0...1, identity: 0.7, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            Button("Clear All Red-Eye Corrections") {
                document.editState.redEyePoints.removeAll()
            }
            .buttonStyle(.flat)
            .disabled(document.editState.redEyePoints.isEmpty)
        }
    }

    /// Phase 7 slices 2-3: local (radial/ellipse and linear/graduated)
    /// adjustments. Add/select/delete chrome only — mirrors
    /// `LooksTabView.presetsSection`'s shape (the only other existing dynamic
    /// add/delete list in this codebase): the row list itself
    /// (`maskListRows`) is a plain value `ForEach` over
    /// `document.editState.masks`, identical in spirit to
    /// `LooksTabView.presetsSection`'s own `ForEach(catalog.presets)` — a row only
    /// reads `mask.id`/its position, it never writes. The write-back
    /// path lives one level down, in `maskDetail`: only the SELECTED
    /// mask's `EditSliderRow`s need a live `Binding<Mask>`, obtained via
    /// `$document.editState.mask(id:)` (`MaskBinding.swift`) rather than
    /// a plain value. The slider detail view for that mask is
    /// `MaskDetailView`, a separate top-level file — see that file's own
    /// doc comment for why it isn't inlined here.

    private var masksSection: some View {
        Group {
            // Seven icon + caption tiles in rows of four (4 + 3). Plain `HStack` rows, not `LazyVGrid`: this file has a
            // documented Swift type-checker blow-up history with over-packed `@ViewBuilder` closures. Each tile keeps the
            // long "Add <Kind> Mask" accessibility label (the caption drops the shared "Add"/"Mask" words to fit).
            VStack(spacing: Theme.Space.s) {
                HStack(spacing: Theme.Space.s) {
                    maskAddTile(.radial, caption: "Radial", label: "Add Radial Mask") { addMask(kind: .radial) }
                    maskAddTile(.linear, caption: "Linear", label: "Add Linear Mask") { addMask(kind: .linear) }
                    maskAddTile(.brush, caption: "Brush", label: "Add Brush Mask") { addMask(kind: .brush) }
                    maskAddTile(.luminanceRange, caption: "Luminance", label: "Add Luminance Range Mask") {
                        addMask(kind: .luminanceRange)
                    }
                }
                HStack(spacing: Theme.Space.s) {
                    maskAddTile(.colorRange, caption: "Color", label: "Add Color Range Mask") { addMask(kind: .colorRange) }
                    maskAddTile(
                        .subject, caption: document.isSelectingSubject ? "Finding…" : "Subject",
                        label: "Add Subject Mask", value: document.isSelectingSubject ? "Finding subject" : "",
                        isDisabled: document.isSelectingSubject || document.featureReason(.subjectMask) != nil,
                        help: document.featureReason(.subjectMask)
                    ) { addSubjectMask() }
                    maskAddTile(
                        .depthRange, caption: document.isGeneratingDepth ? "Reading…" : "Depth",
                        label: "Add Depth Range Mask", value: document.isGeneratingDepth ? "Reading depth" : "",
                        isDisabled: document.isGeneratingDepth || document.featureReason(.depthMask) != nil,
                        help: document.featureReason(.depthMask)
                    ) { addDepthMask() }
                    Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                }
            }
            .disabled(document.currentImage == nil)
            if document.editState.masks.isEmpty {
                Text("No masks yet").font(.caption).foregroundStyle(Theme.textSecondary)
            } else {
                maskListRows
            }
            maskDetail
        }
    }

    /// Re-checked per `Mask.deterministicFallbackID`'s own doc comment,
    /// which asked this UI slice to confirm its collision reasoning still
    /// holds: it does — this section NEVER creates an id-less mask
    /// (`addMask()` below always goes through `Mask()`'s fresh `UUID()`
    /// default), so the only way two masks could ever share an id here is
    /// a hand-edited/corrupted sidecar with two id-less, field-identical
    /// masks in it — already the documented, accepted edge case, not
    /// something this `ForEach`/`delete(_:)` need to additionally guard
    /// against.
    private var maskListRows: some View {
        ForEach(Array(document.editState.masks.enumerated()), id: \.element.id) { index, mask in
            maskRow(number: index + 1, mask: mask)
        }
    }

    /// One "add a mask" tile: the kind's icon over a one-word caption.
    private func maskAddTile(
        _ kind: MaskKind, caption: String, label: String, value: String = "", isDisabled: Bool = false, help: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: Theme.Space.xs) {
                Image(systemName: maskKindIcon(kind)).font(Theme.Font.glyph14())
                Text(caption).lineLimit(1).minimumScaleFactor(0.75)
            }
            // One height for every tile: a caption that scales down (Luminance) must not make its tile shorter than its neighbours.
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(FlatButtonStyle(fullWidth: true, compact: true))
        .disabled(isDisabled)
        .help(help ?? "")
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    /// Label "Mask N" comes from ARRAY POSITION, not a persisted name field
    /// — v1 simplification matching CLAUDE.md's own "Mask 1, Mask 2…"
    /// wording; deleting an earlier mask renumbers later ones, an accepted
    /// tradeoff, not a bug. Numbering stays GLOBAL across both kinds
    /// (Phase 7 slice 3) rather than per-kind — masks composite
    /// SEQUENTIALLY in array order (`EditPipeline.applyMasks`), so a
    /// per-kind counter would visibly disagree with compositing order the
    /// moment a Radial and a Linear mask overlap.
    /// Exhaustive `switch`, not a ternary (Phase 7 slice 4 fix): the
    /// pre-slice-4 `mask.kind == .radial ? X : Y` ternaries compiled fine
    /// against a third case and would have silently mislabeled every Brush
    /// mask as Linear — closing that hazard is part of this feature, not
    /// an afterthought.
    private func maskKindIcon(_ kind: MaskKind) -> String {
        switch kind {
        case .radial: return "circle.dashed"
        case .linear: return "line.diagonal"
        case .brush: return "paintbrush.pointed"
        case .luminanceRange: return "circle.lefthalf.filled"
        case .colorRange: return "eyedropper"
        case .subject: return "person.crop.rectangle"
        case .depthRange: return "square.3.layers.3d.down.right"
        }
    }

    /// `static`, not `private` (Phase 7 slice 6, Session B): also called
    /// from `MaskCombineTarget.targets(excluding:in:)` in
    /// `MaskDetailView.swift`, so the combine-target picker's labels can
    /// never drift from `maskRow`'s own `Mask \(number)` text below —
    /// same purpose the doc comment above already states for this
    /// function's exhaustive-switch shape.
    static func maskKindLabel(_ kind: MaskKind) -> String {
        switch kind {
        case .radial: return "Radial"
        case .linear: return "Linear"
        case .brush: return "Brush"
        case .luminanceRange: return "Luminance Range"
        case .colorRange: return "Color Range"
        case .subject: return "Subject"
        case .depthRange: return "Depth Range"
        }
    }

    /// `.subject` is NOT added through `addMask(kind:)`: the mask only exists once Vision has produced
    /// a raster (async), so there is no useful empty mask to create and select up front. Selecting it
    /// afterwards happens only if the user hasn't changed mode/selection or collapsed the section in
    /// the meantime — `select(_:)` would otherwise cancel e.g. a brush or eyedropper they armed while
    /// Vision ran.
    private func addSubjectMask() {
        let modeAtClick = interactionMode
        let selectionAtClick = panel.selectedMaskID
        document.selectSubject { id in
            guard let id, let mask = document.editState.masks.first(where: { $0.id == id }),
                  isTabCurrent(), interactionMode == modeAtClick,
                  panel.selectedMaskID == selectionAtClick else { return }
            select(mask)
        }
    }

    /// `.depthRange` is added like `.subject`: the mask only exists once a depth map has been read or computed, so there is no useful empty mask
    /// to create and select up front, and selecting it afterwards happens only if nothing else changed in the meantime.
    private func addDepthMask() {
        let modeAtClick = interactionMode
        let selectionAtClick = panel.selectedMaskID
        document.generateDepth { id in
            guard let id, let mask = document.editState.masks.first(where: { $0.id == id }),
                  isTabCurrent(), interactionMode == modeAtClick,
                  panel.selectedMaskID == selectionAtClick else { return }
            select(mask)
        }
    }

    /// Whether `kind` draws an on-image overlay positioned against
    /// `currentFitRect`. Exhaustive on purpose — a future kind must fail
    /// to COMPILE here rather than silently inherit either answer (the
    /// same hazard `maskKindIcon`/`maskKindLabel`'s own history already
    /// records for a pre-slice-4 ternary). UI knowledge, not `EditEngine`
    /// knowledge — deliberately duplicated in `ContentView.swift` rather
    /// than shared, since `EditEngine` stays UI/rendering-API-free.
    private func hasOnImageOverlay(_ kind: MaskKind) -> Bool {
        switch kind {
        case .radial, .linear, .brush: return true
        case .luminanceRange, .colorRange, .subject, .depthRange: return false
        }
    }

    private func maskRow(number: Int, mask: Mask) -> some View {
        let isSelected = panel.selectedMaskID == mask.id
        return HStack {
            Button {
                select(mask)
            } label: {
                Label("Mask \(number)", systemImage: maskKindIcon(mask.kind))
            }
            .buttonStyle(.plain)
            .fontWeight(isSelected ? .semibold : .regular)
            .accessibilityLabel("Mask \(number), \(Self.maskKindLabel(mask.kind))")
            Spacer()
            Button {
                delete(mask)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            .accessibilityLabel("Delete Mask \(number)")
        }
    }

    @ViewBuilder private var maskDetail: some View {
        if let id = panel.selectedMaskID, let binding = $document.editState.mask(id: id) {
            // `.id(id)` is LOAD-BEARING, not decoration: `EditSliderRow`
            // holds click-to-type `@State` (`isEditingText`/`editingText`/
            // `seedText`). Without a per-mask view identity here, switching
            // from Mask 1 to Mask 2 while a click-to-type field is open
            // would reuse the same view identity and could commit the
            // typed value into Mask 2's field instead of Mask 1's.
            MaskDetailView(
                mask: binding,
                toolSections: $panel.toolSections,
                onBeginBrushStroke: binding.wrappedValue.kind == .brush ? { beginBrushStroke(for: id) } : nil,
                onBeginColorPick: binding.wrappedValue.kind == .colorRange ? { beginColorPick(for: id) } : nil,
                onRecomputeSubject: binding.wrappedValue.kind == .subject ? { document.selectSubject(replacing: id) } : nil,
                onTogglePickSubjects: binding.wrappedValue.kind == .subject ? { togglePickSubjects(for: id) } : nil,
                isPickingSubjects: interactionMode.subjectPickingMaskID == id,
                isRecomputingSubject: document.isSelectingSubject,
                onGenerateDepth: binding.wrappedValue.kind == .depthRange ? { preference in document.generateDepth(replacing: id, preference: preference) } : nil,
                isGeneratingDepth: document.isGeneratingDepth,
                depthAvailability: document.depthAvailability,
                showsDepthSelection: panel.depthSelectionMaskID == id,
                onToggleDepthSelection: binding.wrappedValue.kind == .depthRange ? { panel.depthSelectionMaskID = panel.depthSelectionMaskID == id ? nil : id } : nil,
                // Recomputed on every body evaluation from the live
                // masks array (Phase 7 slice 6, Session B) — adding or
                // deleting a mask refreshes the combine-target picker for
                // free, no new observation machinery needed.
                combineTargets: MaskCombineTarget.targets(excluding: id, in: document.editState.masks)
            ).id(id)
        }
    }

    /// No armed "placement mode" needed, unlike Red-Eye/WB — a mask (either
    /// kind) has AREA, so a sensible default center/geometry is immediately
    /// visible and adjustable via `MaskDetailView`'s sliders (and, for
    /// `.radial`, the on-image overlay too) without a separate placement
    /// step. Holds for `.linear` just as much as `.radial`: a graduated
    /// band covering roughly half the frame at its default width is
    /// exactly as immediately visible as a default-sized ellipse.
    /// `.brush` arms paint mode immediately after creating + selecting the
    /// mask (WB's "arm then auto-disarm after one interaction" shape, NOT
    /// Red-Eye's "stays armed" shape — see `beginBrushStroke`'s own doc
    /// comment) — a brush stroke has no useful default shape the way a
    /// radial/linear mask's default geometry does, so there's nothing to
    /// show until the user paints. `.luminanceRange` (slice 5) ALSO needs
    /// no armed mode: its default `luminanceTarget 0.5`/`luminanceRange
    /// 0.3`/`feather 0.5` selects a soft midtone band that exists on
    /// essentially any photograph, immediately visible/adjustable the
    /// moment an adjustment slider moves — the same "has a sensible
    /// default" reasoning `.radial`/`.linear` already rely on, and
    /// structurally the closest thing in this section to the existing
    /// "Fix Color Cast" button: a plain click, zero overlay, zero armed
    /// mode, immediately usable.
    private func addMask(kind: MaskKind) {
        var mask = Mask()
        mask.kind = kind
        document.editState.masks.append(mask)
        select(mask)
        switch kind {
        case .brush:
            beginBrushStroke(for: mask.id)
        case .colorRange:
            beginColorPick(for: mask.id)
        case .radial, .linear, .luminanceRange, .subject, .depthRange:
            break
        }
    }

    /// Resets `interactionMode` to `.none` — selecting a mask (or another
    /// mask) disarms whatever else was armed, matching the WB/Red-Eye
    /// buttons' own disarm-on-arm shape.
    ///
    /// Reviewer-caught during slice 5's own design (not a live bug, a
    /// design correction before it could become one): `onEnterPointPickingMode()`
    /// resets `compareMode`/`zoomScale`/`panOffset` and grabs keyboard
    /// focus — all of which exist ONLY because an on-image overlay is
    /// positioned against an UN-ZOOMED `currentFitRect`. Calling it
    /// unconditionally would silently reset a user's zoom the moment they
    /// select a `.luminanceRange` mask, defeating `ContentView`'s own
    /// kind-aware `canZoom` fix (`isEditingOverlayMask`) for that exact
    /// kind. A mask kind with no overlay has nothing to protect.
    private func select(_ mask: Mask) {
        panel.selectedMaskID = mask.id
        panel.selectedRetouchSpotID = nil // two overlays' drag handles must never be live at once
        interactionMode = .none
        if hasOnImageOverlay(mask.kind) {
            onEnterPointPickingMode()
        }
    }

    private func delete(_ mask: Mask) {
        document.editState.masks.removeAll { $0.id == mask.id }
        if panel.selectedMaskID == mask.id {
            panel.selectedMaskID = nil
        }
        interactionMode.disarm(.paintingBrush(maskID: mask.id))
        interactionMode.disarm(.pickingColorRange(maskID: mask.id))
        interactionMode.disarm(.pickingSubject(maskID: mask.id))
    }

    /// Arms/disarms click-on-image subject picking for `id`. Arming resets zoom/pan (`onEnterPointPickingMode`): the
    /// tap layer and the red overlay are positioned against an un-zoomed `currentFitRect`, like every other picker.
    private func togglePickSubjects(for id: UUID) {
        interactionMode.toggle(.pickingSubject(maskID: id))
        if interactionMode.subjectPickingMaskID == id { onEnterPointPickingMode() }
    }

    /// Arms live brush-paint mode for `id` — called both by `addMask` (a
    /// freshly-created, unpainted mask) and by `MaskDetailView`'s "Paint
    /// Stroke"/"Redraw Stroke" button (a previously-painted mask, re-armed
    /// to replace its stroke). Deliberately does NOT clear `brushPoints`
    /// (F5): `BrushMaskOverlayView`'s own `onChanged` replaces the array
    /// wholesale on the new gesture's FIRST point, so pressing Escape
    /// right after arming (before drawing) leaves an existing stroke
    /// intact rather than discarding it early.
    private func beginBrushStroke(for id: UUID) {
        interactionMode = .paintingBrush(maskID: id)
        onEnterPointPickingMode()
    }

    /// Arms the Color Range eyedropper for `id` — assigning `interactionMode`
    /// directly already disarms WB/Red-Eye/brush, but this ALSO calls
    /// `onEnterPointPickingMode()` UNCONDITIONALLY, independent of
    /// `hasOnImageOverlay(.colorRange)` (which is `false` — see that
    /// function's own doc comment): that gate answers "does merely
    /// SELECTING this mask need an overlay reset," but ARMING a tap
    /// genuinely needs the zoom/pan reset regardless of overlay ownership —
    /// the eyedropper's own tap-capture layer is positioned against an
    /// un-zoomed `currentFitRect`, same as WB's.
    private func beginColorPick(for id: UUID) {
        interactionMode = .pickingColorRange(maskID: id)
        onEnterPointPickingMode()
    }

    // MARK: - Point Color

    /// No add-then-pick-a-kind step, unlike `masksSection` — there is only
    /// one kind, so "Add Point Color" immediately selects the new instance
    /// AND arms its eyedropper in one action (mirroring `addMask(kind:
    /// .colorRange)`'s own shape exactly).
    private var pointColorSection: some View {
        Group {
            Button("Add Point Color") {
                addPointColor()
            }
            .buttonStyle(FlatButtonStyle(fullWidth: true))
            .disabled(document.currentImage == nil)
            if document.editState.pointColors.isEmpty {
                Text("No point colors yet").font(.caption).foregroundStyle(Theme.textSecondary)
            } else {
                pointColorListRows
            }
            pointColorDetail
        }
    }

    /// Label "Point Color N" comes from ARRAY POSITION, same tradeoff
    /// `maskRow`'s own doc comment already accepts for masks — deleting an
    /// earlier instance renumbers later ones.
    private var pointColorListRows: some View {
        ForEach(Array(document.editState.pointColors.enumerated()), id: \.element.id) { index, pointColor in
            pointColorRow(number: index + 1, pointColor: pointColor)
        }
    }

    private func pointColorRow(number: Int, pointColor: PointColor) -> some View {
        let isSelected = panel.selectedPointColorID == pointColor.id
        return HStack {
            Button {
                selectPointColor(pointColor)
            } label: {
                Label("Point Color \(number)", systemImage: "eyedropper")
            }
            .buttonStyle(.plain)
            .fontWeight(isSelected ? .semibold : .regular)
            .accessibilityLabel("Point Color \(number)")
            Spacer()
            Button {
                deletePointColor(pointColor)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            .accessibilityLabel("Delete Point Color \(number)")
        }
    }

    @ViewBuilder private var pointColorDetail: some View {
        if let id = panel.selectedPointColorID, let binding = $document.editState.pointColor(id: id) {
            // `.id(id)` is LOAD-BEARING, same reasoning as `maskDetail`'s
            // own comment: `EditSliderRow` holds click-to-type `@State`,
            // and without per-instance view identity a typed value could
            // commit into the wrong instance after switching selection.
            PointColorDetailView(
                pointColor: binding,
                onBeginColorPick: { beginPointColorPick(for: id) }
            ).id(id)
        }
    }

    private func addPointColor() {
        let pointColor = PointColor()
        document.editState.pointColors.append(pointColor)
        selectPointColor(pointColor)
        beginPointColorPick(for: pointColor.id)
    }

    /// No on-image overlay to protect (this kind has none, matching
    /// `.colorRange`'s own `hasOnImageOverlay` == false) — selecting an
    /// ALREADY-picked instance should not reset the viewport the way
    /// arming a NEW pick does; only `beginPointColorPick` below calls
    /// `onEnterPointPickingMode()`.
    private func selectPointColor(_ pointColor: PointColor) {
        panel.selectedPointColorID = pointColor.id
        // Reviewer-caught: without this, arming instance 1's eyedropper
        // then clicking instance 2's row left the eyedropper armed on 1
        // while the detail panel showed 2 — the next tap wrote into the
        // WRONG instance, and the orphaned unpicked instance 1 never got
        // discarded (`isPointColorSelected` stays true, since instance 2
        // still exists).
        interactionMode = .none
    }

    private func deletePointColor(_ pointColor: PointColor) {
        document.editState.pointColors.removeAll { $0.id == pointColor.id }
        if panel.selectedPointColorID == pointColor.id {
            panel.selectedPointColorID = nil
        }
        interactionMode.disarm(.pickingPointColor(pointColorID: pointColor.id))
    }

    /// Arms this instance's eyedropper — assigning `interactionMode` directly
    /// already disarms WB/Red-Eye/brush/Color-Range, but this ALSO calls
    /// `onEnterPointPickingMode()` UNCONDITIONALLY, independent of any
    /// on-image overlay, since the tap-capture layer itself needs the
    /// un-zoomed `currentFitRect` regardless.
    private func beginPointColorPick(for id: UUID) {
        interactionMode = .pickingPointColor(pointColorID: id)
        onEnterPointPickingMode()
    }

    /// Phase 6 slice 2: true if the currently-open photo is a RAW file.
    /// `document.currentURL` is `@Published`, so this tracks Library-grid/
    /// filmstrip/⌘←⌘→ navigation on its own without any extra wiring.
    /// `RawDecoder.isRaw` is a cheap synchronous UTType check, safe to call
    /// from a view body.
    private var isCurrentPhotoRaw: Bool {
        guard let url = document.currentURL else { return false }
        return RawDecoder.isRaw(url)
    }

    /// The Adjust panel's first RAW-conditional section — hidden entirely
    /// for non-RAW photos rather than shown-and-disabled, because
    /// `CIRAWFilter`'s RAW-native controls structurally cannot apply to a
    /// JPEG and a greyed-out row would imply otherwise. Bundled with its
    /// own leading `Divider` (the only divider before it; `adjustBody` adds none) into ONE `@ViewBuilder` property so `body`'s `VStack`
    /// gains exactly one child either way — this file has a documented
    /// type-checker blow-up from over-packed `@ViewBuilder` closures (see
    /// `LooksTabView.presetsSection`'s own comment); don't repeat that.
    @ViewBuilder private var rawSectionContainer: some View {
        if isCurrentPhotoRaw {
            Divider()
            // Reset RAW triggers a full re-decode, so it waits out a load/decode like the RAW sliders (`rawSection`'s `.disabled`).
            section(.raw, isResetEnabled: !document.isLoadingImage && document.featureReason(.rawNativeControls) == nil) { rawSectionGated }
        }
    }

    /// The RAW section while a Smart Preview is open: the same controls, switched off, with the reason above them. Their values stay
    /// in the edit state and apply when the original is back.
    @ViewBuilder private var rawSectionGated: some View {
        if let reason = document.featureReason(.rawNativeControls) {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                Text(reason).font(.caption).foregroundStyle(Theme.warning)
                rawSection.disabled(true)
            }
        } else {
            rawSection
        }
    }

    /// Nine controls now (slice 2 shipped `boostAmount`; slice 3 added RAW
    /// Exposure/Shadow Boost; slice 5 added the RAW NR/Sharpness rows;
    /// slice 6 added RAW Contrast/Detail/Moiré Reduction below — the WB
    /// eyedropper's own `rawWhiteBalanceNeutralPoints`, added in slice 4,
    /// deliberately has NO row here at all, see below).
    /// `lensCorrectionEnabled` (the original slice-2 candidate) was
    /// measured unsupported on this app's own test camera before any code
    /// was written, and the rest of `CIRAWFilter`'s controls are deferred
    /// to a future slice — see CLAUDE.md/PROGRESS.md. RAW Exposure is an
    /// ABSOLUTE decoder-level EV (`0` is the SDK's own fixed default,
    /// independent of camera profile). Shadow Boost, RAW Color NR, and
    /// RAW Sharpness are RELATIVE (multiplicative) to the file's own
    /// native decoder value, not absolute — see
    /// `EditState.shadowBoostScale`'s doc comment for why (measured
    /// per-file camera-profile default, not the API's declared default)
    /// — so `100%` genuinely means "untouched." RAW Luminance NR, RAW
    /// Contrast, RAW Detail, and RAW Moiré Reduction are DIFFERENT — all
    /// ADDITIVE offsets (`+0%` is untouched, not `100%`) — reviewer-caught
    /// in slice 5, then applied proactively in slice 6: this camera's own
    /// native value for ALL FOUR underlying properties measures `0.0`, so
    /// a multiplicative scale would have been a provably dead control
    /// across its entire range (`0 * anything == 0`) for every one of
    /// them; see each field's own `EditState` doc comment. RAW Moiré
    /// Reduction's range is additionally capped narrower (`-1...1`) than
    /// what `CIRAWFilter` itself accepts, since the measured effect
    /// saturates hard above that — see
    /// `EditState.rawMoireReductionAdjust`'s own doc comment. Shadow
    /// Boost is additionally disabled whenever Boost Amount is `0` — the
    /// SDK header states it "has no effect if the boostAmount is 0," so
    /// it would otherwise be a dead control with no visible feedback, the
    /// exact trap `lensCorrectionEnabled` was deferred to avoid. All six
    /// NR/Sharpness/Contrast/Detail/Moiré rows are EACH disabled
    /// individually via `document.currentRawAdjustmentSupport` — every
    /// one of the underlying `isXSupported` flags is the same class of
    /// per-camera-profile capability flag as `isLensCorrectionSupported`
    /// (measured `true` on this app's test camera for all six, but not
    /// guaranteed on every camera). Disabled while a decode is in flight:
    /// unlike every other row in this panel, releasing any of these
    /// sliders costs a full RAW re-decode (see
    /// `ImageDocumentModel.redecodeForRawNativeChange`), so none may be
    /// draggable again mid-decode.
    ///
    /// `rawWhiteBalanceNeutralPoints` (slice 4) has no row in this
    /// section — it's written only by the WB eyedropper tool, not
    /// dragged like the others. It has no row of its own, but since B1 it
    /// still counts as a RAW edit: the RAW header's edited dot shows it and
    /// the RAW header's reset (Reset RAW) clears it (`AdjustSection.raw`).
    private var rawSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            EditSliderRow(
                label: "Boost Amount", value: $document.editState.boostAmount,
                range: 0...1, identity: 1.0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "RAW Exposure", value: $document.editState.rawExposureEV,
                range: -2...2, identity: 0
            ) { String(format: "%+.2f EV", $0) }
            EditSliderRow(
                label: "Shadow Boost", value: $document.editState.shadowBoostScale,
                range: 0...1, identity: 1.0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
                .disabled(document.editState.boostAmount == 0)
            EditSliderRow(
                label: "RAW Luminance NR", value: $document.editState.rawLuminanceNoiseReductionAdjust,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
                .disabled(!document.currentRawAdjustmentSupport.luminanceNoiseReduction)
            EditSliderRow(
                label: "RAW Color NR", value: $document.editState.rawColorNoiseReductionScale,
                range: 0...1, identity: 1.0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
                .disabled(!document.currentRawAdjustmentSupport.colorNoiseReduction)
            EditSliderRow(
                label: "RAW Sharpness", value: $document.editState.rawSharpnessScale,
                range: 0...1, identity: 1.0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
                .disabled(!document.currentRawAdjustmentSupport.sharpness)
            EditSliderRow(
                label: "RAW Contrast", value: $document.editState.rawContrastAdjust,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
                .disabled(!document.currentRawAdjustmentSupport.contrast)
            EditSliderRow(
                label: "RAW Detail", value: $document.editState.rawDetailAdjust,
                range: -3...3, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
                .disabled(!document.currentRawAdjustmentSupport.detail)
            EditSliderRow(
                label: "RAW Moiré Reduction", value: $document.editState.rawMoireReductionAdjust,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
                .disabled(!document.currentRawAdjustmentSupport.moireReduction)
        }
        .disabled(document.isLoadingImage)
    }

    /// Phase 5 slice 2: save the current photo's color/tone adjustments as
    /// a named, reusable preset, or apply/delete an already-saved one.
    /// Deliberately no nested `Menu` here (unlike the Library grid's
    /// collections picker) — this session already hit a real Swift
    /// type-checker failure from packing too much into one `@ViewBuilder`
    /// closure (the toolbar's `.toolbar {}`), so this stays a flat list of
    /// plain rows.
    // MARK: - Remove (spot removal)

    /// Why spot placement is off while a Smart Preview is open (spots already in the edit still render); nil otherwise.
    private var retouchReason: String? { document.featureReason(.retouchPlacement) }

    private var retouchSection: some View {
        let spots = document.editState.retouchSpots
        let identity = document.editState.isGeometryAtIdentity
        return Group {
            if !identity {
                Text("Reset crop, straighten, rotation, perspective, scale and flip to add or move spots. Existing spots still apply.")
                    .font(.caption).foregroundStyle(Theme.warning)
            }
            Button {
                if interactionMode.isPlacingRetouchSpot {
                    interactionMode = .none
                } else {
                    panel.selectedMaskID = nil
                    panel.selectedPointColorID = nil
                    interactionMode = .placingRetouchSpot
                    onEnterRetouchEditing(nil)
                }
            } label: {
                Label(interactionMode.isPlacingRetouchSpot ? "Stop Placing Spots" : "Place Spots", systemImage: "scope")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(FlatButtonStyle(isOn: interactionMode.isPlacingRetouchSpot))
            .accessibilityAddTraits(interactionMode.isPlacingRetouchSpot ? [.isSelected] : [])
            // Never greyed out while ARMED: an Undo/Redo can bring back non-identity geometry (the layer hides but the mode stays armed),
            // and this button is then the way to stop.
            .disabled((document.currentImage == nil || !identity || retouchReason != nil) && !interactionMode.isPlacingRetouchSpot)
            .help(retouchReason ?? "")
            .accessibilityAddTraits(interactionMode.isPlacingRetouchSpot ? [.isSelected] : [])
            if interactionMode.isPlacingRetouchSpot {
                Text("Click the photo to add a spot; drag to size it. Click a spot to select it. Delete removes the selected spot; Esc stops.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Button {
                if let id = document.addRetouchSpot() { selectRetouchSpot(id) }
            } label: {
                Label("Add Spot", systemImage: "plus.circle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.flat)
            .disabled(document.currentImage == nil || !identity || spots.count >= EditState.maxRetouchSpots || retouchReason != nil)
            .help(retouchReason ?? "")
            .accessibilityLabel("Add Spot")
            dustSection
            if spots.isEmpty {
                HelpCaption(
                    short: "No spots yet.",
                    help: "Press Place Spots and click each blemish (drag to size it), or Add Spot and drag it into place. Drag the dashed circle to choose where to copy from.")
            } else {
                ForEach(Array(spots.enumerated()), id: \.element.id) { index, spot in
                    retouchSpotRow(number: index + 1, spot: spot)
                }
            }
            if let id = panel.selectedRetouchSpotID, let binding = $document.editState.retouchSpot(id: id) {
                retouchSpotDetail(binding: binding, id: id).id(id)
            }
        }
    }

    /// Detect Dust: a button that proposes small dark round marks as candidates (thin rings on the photo, NOT yet spots), then a
    /// sensitivity slider that re-filters them without re-detecting, a count, Accept All (one undo step) and Clear Detected.
    @ViewBuilder private var dustSection: some View {
        let identity = document.editState.isGeometryAtIdentity
        let busy = document.isDetectingDust || document.isAutoStraightening || document.isAutoUprighting || document.isAutoCropping
        let atCap = document.editState.retouchSpots.count >= EditState.maxRetouchSpots
        Button {
            document.detectDust()
        } label: {
            Label(document.isDetectingDust ? "Detecting…" : "Detect Dust", systemImage: "sparkles")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.flat)
        .disabled(document.currentImage == nil || !identity || atCap || busy || document.featureReason(.detectDust) != nil)
        .help(document.featureReason(.detectDust) ?? "")
        .accessibilityLabel(document.isDetectingDust ? "Detecting dust" : "Detect Dust")
        if document.dustDetectionActive {
            let count = document.detectedDust.count
            let fitting = min(count, document.dustRemainingSlots)
            EditSliderRow(
                label: "Sensitivity",
                value: Binding(get: { document.dustSensitivity }, set: { document.setDustSensitivity($0) }),
                range: 0...1, identity: DustDetector.defaultSensitivity, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            Text(DustCandidateSummary.text(candidates: count, willFit: fitting))
                .font(.caption).foregroundStyle(Theme.textSecondary)
                .accessibilityLabel("Dust candidates")
                .accessibilityValue(DustCandidateSummary.text(candidates: count, willFit: fitting))
            HStack {
                Button("Accept All") { document.acceptDetectedDust() }
                    .buttonStyle(FlatButtonStyle(prominent: true, fullWidth: true))
                    .disabled(count == 0 || fitting == 0)
                    .accessibilityLabel("Accept All Detected Dust")
                Button("Clear Detected") { document.clearDetectedDust() }
                    .buttonStyle(FlatButtonStyle(fullWidth: true))
                    .accessibilityLabel("Clear Detected Dust")
            }
        }
        Text(DustCandidateSummary.caption)
            .font(.caption).foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Selecting a spot shows its on-image circles, positioned against the DISPLAYED picture rect, so the current zoom/pan is
    /// kept (`onEnterRetouchEditing` only leaves Compare and takes focus). Like selecting a mask with an overlay, it clears the
    /// other overlay-owning selections and any armed point mode, so two sets of drag handles are never live at once.
    private func selectRetouchSpot(_ id: UUID) {
        panel.selectedMaskID = nil
        panel.selectedPointColorID = nil
        // Selecting a spot must not switch off the Place Spots tool the user is working with; any OTHER armed tool is disarmed.
        if !interactionMode.isPlacingRetouchSpot { interactionMode = .none }
        panel.selectedRetouchSpotID = id
        onEnterRetouchEditing(id)
    }

    private func retouchSpotRow(number: Int, spot: RetouchSpot) -> some View {
        let isSelected = panel.selectedRetouchSpotID == spot.id
        return HStack {
            Button {
                selectRetouchSpot(spot.id)
            } label: {
                Label("Spot \(number) — \(spot.mode == .heal ? "Heal" : "Clone")", systemImage: "circle.dotted")
            }
            .buttonStyle(.plain)
            .fontWeight(isSelected ? .semibold : .regular)
            .accessibilityLabel("Spot \(number), \(spot.mode == .heal ? "Heal" : "Clone")")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            Spacer()
            Button {
                document.deleteRetouchSpot(id: spot.id)   // its own labelled undo step
                if panel.selectedRetouchSpotID == spot.id { panel.selectedRetouchSpotID = nil }
            } label: { Image(systemName: "trash") }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
                .accessibilityLabel("Delete Spot \(number)")
        }
    }

    @ViewBuilder private func retouchSpotDetail(binding: Binding<RetouchSpot>, id: UUID) -> some View {
        Picker("Mode", selection: binding.mode) {
            Text("Heal").tag(RetouchMode.heal)
            Text("Clone").tag(RetouchMode.clone)
        }
        .pickerStyle(.segmented)
        .controlSize(.small) // 2026-11-05: the narrower Adjust panel (300pt) must fit these pickers
        .accessibilityLabel("Spot mode")
        EditSliderRow(
            label: "Size", value: binding.radius,
            range: RetouchSpot.radiusRange, identity: 0.015, displayMultiplier: 100
        ) { String(format: "%.1f%%", $0 * 100) }
        EditSliderRow(
            label: "Feather", value: binding.feather, range: 0...1, identity: 0.5, displayMultiplier: 100
        ) { String(format: "%.0f%%", $0 * 100) }
        EditSliderRow(
            label: "Opacity", value: binding.opacity, range: 0...1, identity: 1, displayMultiplier: 100
        ) { String(format: "%.0f%%", $0 * 100) }
        // The source circle is draggable on the image, but a mouse-only surface needs an AT-adjustable twin.
        EditSliderRow(
            label: "Source X", value: binding.sourceDX, range: -1...1, identity: 0.06, displayMultiplier: 100
        ) { String(format: "%+.1f%%", $0 * 100) }
        EditSliderRow(
            label: "Source Y", value: binding.sourceDY, range: -1...1, identity: 0, displayMultiplier: 100
        ) { String(format: "%+.1f%%", $0 * 100) }
        Button("Find Source") { document.findRetouchSource(for: id) }
            .buttonStyle(FlatButtonStyle(fullWidth: true))
            .accessibilityLabel("Find Source Automatically")
    }

    /// "Reset Adjustments": resets every field of the sections in `AdjustSection.resetAdjustmentsSections` (the single source,
    /// shared with the headers' edited dots and the per-section resets) to its own default, as one undo step. Those are the
    /// Edit-tab sections except RAW. Deliberately does NOT touch crop/straighten/perspective/transformScale/transformAspect/flip
    /// (Crop tab), the Red-eye tab's `redEyeSize`/`redEyeStrength`, placed Red-Eye correction points (own "Clear All Red-Eye
    /// Corrections" button), or `masks` (a list operation with its own per-row trash button). It does clear `pointColors`.
    ///
    /// RAW-native fields (`boostAmount`, `rawExposureEV`, `shadowBoostScale`, `rawWhiteBalanceNeutralPoints`,
    /// `rawLuminanceNoiseReductionAdjust`, `rawColorNoiseReductionScale`, `rawSharpnessScale`, `rawContrastAdjust`,
    /// `rawDetailAdjust`, `rawMoireReductionAdjust`) are deliberately NOT reset here: `EditPipeline` can't express them, so
    /// resetting them would trigger a full RAW re-decode from what should be an instant action. Consequence: a RAW photo whose
    /// only edit is a RAW slider shows this button disabled. They are reset by the RAW header's own Reset RAW (one undo step)
    /// or by `revertToOriginal()`.
    ///
    /// `rawWhiteBalanceNeutralPoints` has no slider; since B1 the RAW header's edited dot shows it and Reset RAW clears it
    /// (before B1 it was invisible state that only Undo or Revert to Original cleared).
    ///
    /// `rawDecoderVersionPin` (Phase 6 slice 7) has NO row here, and never will: it isn't a creative control, it exists purely
    /// so replaying a photo's saved edits decodes identically after a future macOS/Core Image update, and is set exactly once,
    /// automatically, the first time a RAW photo is opened (see `EditState.rawDecoderVersionPin`'s and
    /// `ImageDocumentModel.load(from:)`'s doc comments). It is not part of any `AdjustSection` and `revertToOriginal()`
    /// deliberately does NOT reset it: clearing the pin on revert would let a later re-decode use a different decoder algorithm
    /// than the rest of that photo's history did. Don't "fix" the missing UI row.
    private var isAdjustTabAtIdentity: Bool {
        !AdjustSection.resetAdjustmentsSections.contains { $0.isEdited(document.editState) }
    }

    private var resetAdjustmentsButton: some View {
        Button {
            document.resetAdjustments()
            panel.selectedToneCurvePointIndex = nil
            panel.selectedPointColorID = nil
            interactionMode.disarmPointColorPick()
        } label: {
            Text("Reset Adjustments")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.flat)
        .disabled(isAdjustTabAtIdentity)
    }

    /// Selective Color (HSL v2): a row of 8 tappable band swatches (the
    /// selected one ringed), one shared Range slider, then the 3 sliders
    /// for whichever band is currently selected — NOT a top-level
    /// `EditorTab` (the tab bar started as a mirror of Apple Photos', see
    /// `EditorTab`'s doc comment; Photos itself doesn't give this a
    /// separate top-level tab either), and NOT 24 simultaneous rows, which
    /// wouldn't fit this panel's scale. Just the rows — see
    /// `lightSection`'s comment (spacing is now 14, from
    /// `AdjustSectionContainer`, not this section's own former 8).
    private var selectiveColorSection: some View {
        Group {
            // Targeted adjustment: which property a drag on the photo changes, then the arming button.
            Picker("", selection: $panel.targetedSelectiveProperty) {
                ForEach(SelectiveColorProperty.allCases, id: \.self) { property in
                    Text(property.label).tag(property)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small) // 2026-11-05: the narrower Adjust panel (300pt) must fit these pickers
            .labelsHidden()
            .accessibilityLabel("Targeted property")
            .onChange(of: panel.targetedSelectiveProperty) { _, newProperty in
                // Switching property while the tool is armed re-arms it for the new property (never leaves it armed on the old one).
                if case .selectiveColor = interactionMode.targetedTool { interactionMode = .targeted(.selectiveColor(newProperty)) }
            }
            targetedButton(.selectiveColor(panel.targetedSelectiveProperty))
            // 22pt circles + 6pt spacing = 8*22 + 7*6 = 218pt — fits the
            // sidebar's own MINIMUM width (260pt, ~228pt usable after
            // horizontal padding) with ~10pt to spare. The original
            // regression was 22pt circles at 10pt spacing (246pt, didn't
            // fit); keeping the 22pt diameter the user asked for but at
            // the tighter 6pt spacing recovers that size without
            // reintroducing the overflow.
            HStack(spacing: Theme.Space.px6) {
                ForEach(SelectiveColorBand.allCases, id: \.self) { band in
                    Button {
                        panel.selectedSelectiveColorBand = band
                    } label: {
                        Circle()
                            .fill(band.swatchColor)
                            .frame(width: 22, height: 22)
                            .overlay(
                                Circle()
                                    .stroke(Color.white, lineWidth: panel.selectedSelectiveColorBand == band ? 2 : 0)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(band.label)
                    .accessibilityAddTraits(panel.selectedSelectiveColorBand == band ? [.isSelected] : [])
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            EditSliderRow(
                label: "Range", value: $document.editState.selectiveColorRange,
                range: 0...1, identity: 0.5, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "\(panel.selectedSelectiveColorBand.label) Hue",
                value: selectiveColorHueBinding(for: panel.selectedSelectiveColorBand),
                range: -1...1, identity: 0, displayMultiplier: 100,
                track: SliderTrackPalette.selectiveHue(panel.selectedSelectiveColorBand)
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "\(panel.selectedSelectiveColorBand.label) Saturation",
                value: selectiveColorSaturationBinding(for: panel.selectedSelectiveColorBand),
                range: -1...1, identity: 0, displayMultiplier: 100,
                track: SliderTrackPalette.selectiveSaturation(panel.selectedSelectiveColorBand)
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "\(panel.selectedSelectiveColorBand.label) Luminance",
                value: selectiveColorLuminanceBinding(for: panel.selectedSelectiveColorBand),
                range: -1...1, identity: 0, displayMultiplier: 100,
                track: SliderTrackPalette.selectiveLuminance(panel.selectedSelectiveColorBand)
            ) { String(format: "%+.0f%%", $0 * 100) }
        }
    }
}

/// The collapsible groups of the Masks detail and the Crop tab. Presentation only; the Edit tab's own sections are `AdjustSection`.
enum ToolSection: String, CaseIterable, Hashable {
    case maskAdjustments, maskShape, maskCombine
    case cropAuto, cropStraighten, cropRotate, cropAspect, cropInsets

    /// The groups that were open when the app last ran (every group on the first run; unknown names from another version are ignored).
    static func stored(_ preferences: AppPreferences = .shared) -> Set<ToolSection> {
        guard let names = preferences.toolPanelOpenSections else { return Set(allCases) }
        return Set(names.compactMap(ToolSection.init(rawValue:)))
    }

    static func store(_ open: Set<ToolSection>, _ preferences: AppPreferences = .shared) {
        preferences.toolPanelOpenSections = open.map(\.rawValue).sorted()
    }
}

extension Binding where Value == Set<ToolSection> {
    /// A Bool binding for one group's open state. Every change is written to `AppPreferences.shared`, so use it only on
    /// `AdjustPanelState.toolSections`, never on a scratch set.
    func isOpen(_ section: ToolSection) -> Binding<Bool> {
        Binding<Bool>(
            get: { wrappedValue.contains(section) },
            set: {
                if $0 { wrappedValue.insert(section) } else { wrappedValue.remove(section) }
                ToolSection.store(wrappedValue)
            }
        )
    }
}

/// A small "?" button that shows longer help text in a popover. Keeps a panel to one short line while the full explanation stays
/// one click away (VoiceOver reads "Help"; the popover text is the explanation).
struct HelpPopoverButton: View {
    let text: String
    /// What the help is about; VoiceOver reads "Help: <topic>" so several buttons in one panel are told apart.
    var topic: String?
    @State private var isShown = false

    var body: some View {
        Button { isShown.toggle() } label: {
            Image(systemName: "questionmark.circle")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(topic.map { "Help: \($0)" } ?? "Help")
        .accessibilityHint(text)
        .popover(isPresented: $isShown, arrowEdge: .bottom) {
            Text(text)
                .font(.caption)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 240, alignment: .leading)
                .padding(Theme.Space.m)
        }
    }
}

/// One short caption line with a trailing "?" that opens the long explanation.
struct HelpCaption: View {
    let short: String
    let help: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.px6) {
            Text(short).font(.caption).foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 0)
            HelpPopoverButton(text: help, topic: short)
        }
    }
}

/// A collapsible Adjust-tab section header + body. The header is one row: a chevron, the title, a quiet dot while the section
/// differs from its defaults, and (Edit tab only) a reset button that appears on hover over an edited header. The WHOLE row
/// toggles the section (the old `DisclosureGroup` only toggled from its chevron). Every section's own computed property supplies
/// just its rows; this supplies the header and a `VStack(spacing: 14)` around them. `isEdited` / `onReset` default to off so the
/// Looks tab's three sections keep the plain header. The reset slot is always reserved, so hovering never shifts the title.
struct AdjustSectionContainer<Content: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    var isEdited = false
    var onReset: (() -> Void)?
    /// False while the section's reset must not act (e.g. a RAW re-decode is in flight). Only matters when `onReset` is set.
    var isResetEnabled = true
    /// Option-click on the header: show only this section. Nil (the Looks tab) = no solo, no hint.
    var onSolo: (() -> Void)?
    @ViewBuilder let content: () -> Content

    @State private var isHovering = false

    init(
        title: String, isExpanded: Binding<Bool>, isEdited: Bool = false, onReset: (() -> Void)? = nil,
        isResetEnabled: Bool = true,
        onSolo: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self._isExpanded = isExpanded
        self.isEdited = isEdited
        self.onReset = onReset
        self.isResetEnabled = isResetEnabled
        self.onSolo = onSolo
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isExpanded {
                VStack(alignment: .leading, spacing: Theme.Space.px14) {
                    content()
                }
                .padding(.top, Theme.Space.s)
            }
        }
    }

    private var showsReset: Bool { onReset != nil && isEdited }

    /// What VoiceOver reads after the title: the expanded/collapsed state (the old `DisclosureGroup` announced it) plus
    /// ", Edited" while the section differs from its defaults, e.g. "Expanded, Edited".
    static func accessibilityValue(isExpanded: Bool, isEdited: Bool) -> String {
        (isExpanded ? "Expanded" : "Collapsed") + (isEdited ? ", Edited" : "")
    }

    enum HeaderClick: Equatable { case toggle, solo }

    /// Option-click solos, but only where a solo action exists.
    static func headerClick(optionHeld: Bool, canSolo: Bool) -> HeaderClick {
        optionHeld && canSolo ? .solo : .toggle
    }

    private var header: some View {
        HStack(spacing: Theme.Space.px6) {
            Button {
                switch Self.headerClick(optionHeld: NSEvent.modifierFlags.contains(.option), canSolo: onSolo != nil) {
                case .solo: onSolo?()
                case .toggle: isExpanded.toggle()
                }
            } label: {
                HStack(spacing: Theme.Space.px6) {
                    Image(systemName: "chevron.right")
                        .font(Theme.Font.micro(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if isEdited {
                        Circle().fill(Theme.markOn).frame(width: 6, height: 6)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(Self.accessibilityValue(isExpanded: isExpanded, isEdited: isEdited))
            .accessibilityAddTraits(.isHeader)
            .modifier(SoloAffordance(title: title, onSolo: onSolo))

            if onReset != nil {
                Button {
                    onReset?()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(Theme.Font.body())
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .opacity(showsReset && isHovering ? 1 : 0)
                .allowsHitTesting(showsReset && isHovering)
                // Not focusable/activatable unless it can act; while edited it stays reachable for keyboard and VoiceOver
                // even when not hovered. The reserved width is unchanged and nothing extra is drawn while hidden (opacity 0).
                .disabled(!showsReset || !isResetEnabled)
                .accessibilityLabel("Reset \(title)")
                .accessibilityHidden(!showsReset)
                .help("Reset \(title)")
            }
        }
        .onHover { isHovering = $0 }
    }
}

/// The hint and VoiceOver action for a header that can solo; applies nothing when `onSolo` is nil.
private struct SoloAffordance: ViewModifier {
    let title: String
    let onSolo: (() -> Void)?

    func body(content: Content) -> some View {
        if let onSolo {
            content
                .help("Option-click to show only \(title)")
                .accessibilityAction(named: "Show Only \(title)") { onSolo() }
        } else {
            content
        }
    }
}

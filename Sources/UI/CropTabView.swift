import SwiftUI

/// The Editor's Crop tab: geometry adjustments (straighten, perspective,
/// scale/stretch, flip), the Aspect preset list, and the four crop-inset
/// sliders.
///
/// The aspect LOGIC deliberately stays in `ContentView` and arrives here as
/// closures: `selectAspect(_:)`/`resetCropTab()` both need `currentFitRect`,
/// which depends on the editor's measured `containerSize`, and `ContentView`
/// itself also reads `effectiveAspectRatio` for the on-image crop overlay.
/// Splitting that math across two views would duplicate it.
struct CropTabView: View {
    @ObservedObject var document: ImageDocumentModel
    let selectedAspect: CropAspectPreset
    let onSelectAspect: (CropAspectPreset) -> Void
    let onReset: () -> Void
    /// The selected aspect preset's width / height (nil for Freeform): Auto Crop fits it centred inside the filled area.
    let autoCropAspectRatio: () -> Double?
    /// Same rule as the Photo-menu items (`RotateAvailability`).
    let rotateEnabled: Bool
    /// Which groups are open (`AdjustPanelState.toolSections`; UI only).
    @Binding var toolSections: Set<ToolSection>

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            autoGroup
            straightenGroup
            rotateFlipGroup
            aspectGroup
            insetsGroup
            Button("Reset") { onReset() }
                .buttonStyle(.flat)
                .disabled(document.currentImage == nil)
        }
    }

    /// Group headers are the shared `AdjustSectionContainer` (title + chevron, no dot or reset); the open state lives in
    /// `AdjustPanelState.toolSections` so it survives a tab round-trip.
    private var autoGroup: some View {
        AdjustSectionContainer(title: "Auto", isExpanded: $toolSections.isOpen(.cropAuto)) {
            Button {
                document.autoStraighten()
            } label: {
                Label(document.isAutoStraightening ? "Finding horizon…" : "Auto", systemImage: "wand.and.stars")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.flat)
            .disabled(document.currentImage == nil || document.isAutoStraightening || document.isAutoUprighting || document.isAutoCropping
                      || document.featureReason(.autoStraighten) != nil)
            .help(document.featureReason(.autoStraighten) ?? "Find the horizon and set Straighten to level it")
            HStack(spacing: Theme.Space.s) {
                uprightButton(.level, title: "Level", help: "Find the dominant lines and rotate the photo so they are level")
                uprightButton(.vertical, title: "Vertical", help: "Straighten vertical lines: rotate and correct keystone so they run parallel")
            }
            Button {
                document.autoCrop(aspectRatio: autoCropAspectRatio())
            } label: {
                Label(document.isAutoCropping ? "Measuring…" : "Auto Crop", systemImage: "crop")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.flat)
            .disabled(document.currentImage == nil || document.isAutoCropping || document.isAutoStraightening || document.isAutoUprighting
                      || document.featureReason(.autoCrop) != nil)
            .help(document.featureReason(.autoCrop) ?? "Crop to the largest rectangle with no empty corners (replaces the current crop; keeps the selected Aspect)")
        }
    }

    private var straightenGroup: some View {
        AdjustSectionContainer(title: "Straighten & Perspective", isExpanded: $toolSections.isOpen(.cropStraighten)) {
            EditSliderRow(
                label: "Straighten", value: $document.editState.straightenAngle,
                range: -45...45, identity: 0
            ) { String(format: "%+.1f°", $0) }
            EditSliderRow(
                label: "Vertical", value: $document.editState.verticalPerspective,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Horizontal", value: $document.editState.horizontalPerspective,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Scale", value: $document.editState.transformScale,
                range: 0.5...1.5, identity: 1.0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Stretch", value: $document.editState.transformAspect,
                range: -1...1, identity: 0, displayMultiplier: 100
            ) { String(format: "%+.0f%%", $0 * 100) }
        }
    }

    private var rotateFlipGroup: some View {
        AdjustSectionContainer(title: "Rotate & Flip", isExpanded: $toolSections.isOpen(.cropRotate)) {
            rotateRow
            EditToggleRow(label: "Flip Horizontal", value: $document.editState.flipHorizontal)
            EditToggleRow(label: "Flip Vertical", value: $document.editState.flipVertical)
        }
    }

    private var aspectGroup: some View {
        AdjustSectionContainer(title: "Aspect", isExpanded: $toolSections.isOpen(.cropAspect)) {
            aspectSection
        }
    }

    private var insetsGroup: some View {
        AdjustSectionContainer(title: "Insets", isExpanded: $toolSections.isOpen(.cropInsets)) {
            EditSliderRow(
                label: "Crop Top", value: $document.editState.cropInsetTop,
                range: 0...0.45, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Crop Bottom", value: $document.editState.cropInsetBottom,
                range: 0...0.45, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Crop Left", value: $document.editState.cropInsetLeft,
                range: 0...0.45, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
            EditSliderRow(
                label: "Crop Right", value: $document.editState.cropInsetRight,
                range: 0...0.45, identity: 0, displayMultiplier: 100
            ) { String(format: "%.0f%%", $0 * 100) }
        }
    }

    /// Rotate Left / Rotate Right (90°): each press is one undo step; the crop follows the picture.
    private var rotateRow: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.s) {
                rotateButton(.left, title: "Rotate Left", symbol: "rotate.left", help: "Turn the picture 90° counter-clockwise (⌘[)")
                rotateButton(.right, title: "Rotate Right", symbol: "rotate.right", help: "Turn the picture 90° clockwise (⌘])")
            }
            if let hint = document.rotationHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func rotateButton(_ direction: ImageDocumentModel.RotateDirection, title: String, symbol: String, help: String) -> some View {
        Button {
            document.rotate(direction)
        } label: {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.flat)
        .disabled(!rotateEnabled)
        .help(help)
        .accessibilityLabel(title)
    }

    private func uprightButton(_ mode: UprightMode, title: String, help: String) -> some View {
        Button {
            document.autoUpright(mode)
        } label: {
            Label(document.runningUprightMode == mode ? "Finding lines…" : title, systemImage: "wand.and.stars")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.flat)
        .disabled(document.currentImage == nil || document.isAutoUprighting || document.isAutoStraightening || document.isAutoCropping
                  || document.featureReason(.autoUpright) != nil)
        .help(document.featureReason(.autoUpright) ?? help)
    }

    /// The Aspect preset list — a full always-visible vertical list (not a
    /// compact dropdown), matching Apple Photos' own Crop-panel layout now
    /// that it has a dedicated tab to live in. Each row is tappable; the
    /// selected preset shows a checkmark.
    private var aspectSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.px2) {
            ForEach(CropAspectPreset.allCases, id: \.self) { preset in
                Button {
                    onSelectAspect(preset)
                } label: {
                    HStack {
                        Text(preset.label)
                        Spacer()
                        if preset == selectedAspect {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Theme.textSecondary)
                                // D6 (IMPROVEMENTS.md): the row's own
                                // `.isSelected` trait below already conveys
                                // this; without hiding it too, VoiceOver
                                // would announce the checkmark redundantly
                                // as a second, unlabeled glyph.
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, Theme.Space.xs)
                .accessibilityAddTraits(preset == selectedAspect ? [.isSelected] : [])
            }
        }
    }
}
